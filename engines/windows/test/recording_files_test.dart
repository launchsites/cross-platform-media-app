import 'dart:async';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:studio_windows/studio_windows.dart';
import 'package:test/test.dart';
import 'support/obs_peer.dart';

class TestCloseProbe implements ClosedFileProbe {
  bool closed = false;
  final Set<String> checked = {};
  @override
  Future<bool> isClosed(String path) async {
    checked.add(path);
    return closed;
  }
}

Future<void> waitUntil(bool Function() condition) async {
  for (var count = 0; count < 100; count++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
  fail('Condition did not become true.');
}

void main() {
  late Peer peer;
  late ObsClient client;
  late Directory temp;
  late Directory media;
  late Directory journals;
  late TestCloseProbe probe;
  final errors = <Object>[];
  setUp(() async {
    errors.clear();
    temp = await Directory.systemTemp.createTemp('obs-files-test-');
    media = await Directory(p.join(temp.path, 'footage')).create();
    journals = Directory(p.join(temp.path, 'journals'));
    probe = TestCloseProbe();
    peer = await Peer.start();
    client = ObsClient(
      endpoint: peer.endpoint,
      password: 'password',
      autoReconnect: false,
    );
    await client.connect();
  });
  tearDown(() async {
    await client.dispose();
    await peer.dispose();
    await temp.delete(recursive: true);
  });
  ObsRecordingFiles observer() => ObsRecordingFiles(
    client,
    recordingDirectory: media,
    journalDirectory: journals,
    closeProbe: probe,
    onError: errors.add,
  );
  Future<File> footage(String name) =>
      File(p.join(media.path, name)).writeAsString('closed-media-fixture');

  test(
    'rotated file waits for exclusive close probe; new active file stays private',
    () async {
      final first = await footage('first.mkv');
      final next = await footage('second.mkv');
      final firstPhysical = await first.resolveSymbolicLinks();
      final nextPhysical = await next.resolveSymbolicLinks();
      final files = observer();
      addTearDown(files.dispose);
      final closed = <ClosedObsFile>[];
      final subscription = files.closedFiles.listen(closed.add);
      addTearDown(subscription.cancel);
      await files.start();
      await files.begin('recording-1');
      peer.recording = true;
      peer.emit('RecordStateChanged', {
        'outputState': 'OBS_WEBSOCKET_OUTPUT_STARTED',
        'outputPath': first.path,
      });
      peer.emit('RecordFileChanged', {'newOutputPath': next.path});
      await waitUntil(() => probe.checked.contains(firstPhysical));
      expect(closed, isEmpty);
      expect(probe.checked, isNot(contains(nextPhysical)));
      probe.closed = true;
      await waitUntil(() => closed.isNotEmpty);
      expect(closed.single.path, first.path);
      expect(closed.single.sequence, 0);
      expect(closed.single.toJson()['timingConfidence'], 'estimated');
      await files.acknowledge(closed.single);
      peer.recording = false;
      peer.emit('RecordStateChanged', {
        'outputState': 'OBS_WEBSOCKET_OUTPUT_STOPPED',
        'outputPath': next.path,
      });
      await waitUntil(() => closed.length == 2);
      expect(closed.last.path, next.path);
      expect(closed.last.sequence, 1);
      expect(errors, isEmpty);
    },
  );

  test(
    'unacknowledged completed file is redelivered after observer restart',
    () async {
      final first = await footage('first.mkv');
      final next = await footage('second.mkv');
      probe.closed = true;
      final files = observer();
      final observed = files.closedFiles.first;
      await files.start();
      await files.begin('recording-2');
      peer.recording = true;
      peer.emit('RecordStateChanged', {
        'outputState': 'OBS_WEBSOCKET_OUTPUT_STARTED',
        'outputPath': first.path,
      });
      peer.emit('RecordFileChanged', {'newOutputPath': next.path});
      final original = await observed.timeout(const Duration(seconds: 3));
      await files.dispose();
      final recovered = observer();
      addTearDown(recovered.dispose);
      final redelivery = recovered.closedFiles.first;
      await recovered.start();
      final result = await redelivery.timeout(const Duration(seconds: 3));
      expect(result.id, original.id);
      expect(result.path, first.path);
      await recovered.acknowledge(result);
      await recovered.dispose();
      final third = observer();
      addTearDown(third.dispose);
      final extra = <ClosedObsFile>[];
      third.closedFiles.listen(extra.add);
      await third.start();
      expect(extra, isEmpty);
    },
  );

  test(
    'completed state reconciles a journaled active file when STOPPED event was missed',
    () async {
      final first = await footage('first.mkv');
      final next = await footage('second.mkv');
      probe.closed = true;
      final files = observer();
      final observed = files.closedFiles.first;
      await files.start();
      await files.begin('recording-3');
      peer.recording = true;
      peer.emit('RecordStateChanged', {
        'outputState': 'OBS_WEBSOCKET_OUTPUT_STARTED',
        'outputPath': first.path,
      });
      peer.emit('RecordFileChanged', {'newOutputPath': next.path});
      await observed.timeout(const Duration(seconds: 3));
      await files.dispose();
      peer.recording = false;
      final recovered = observer();
      addTearDown(recovered.dispose);
      final results = <ClosedObsFile>[];
      recovered.closedFiles.listen(results.add);
      await recovered.start();
      await waitUntil(() => results.length == 2);
      expect(results.last.path, next.path);
      expect(results.last.recovered, isTrue);
    },
  );

  test('outside-root output paths never become candidates', () async {
    final outside = await File(
      p.join(temp.path, 'private.mkv'),
    ).writeAsString('private');
    final files = observer();
    addTearDown(files.dispose);
    final closed = <ClosedObsFile>[];
    files.closedFiles.listen(closed.add);
    await files.start();
    await files.begin('recording-4');
    peer.recording = true;
    peer.emit('RecordStateChanged', {
      'outputState': 'OBS_WEBSOCKET_OUTPUT_STARTED',
      'outputPath': outside.path,
    });
    await waitUntil(() => errors.isNotEmpty);
    expect(closed, isEmpty);
    expect(probe.checked, isEmpty);
  });

  test('final count waits for all durable ingest acknowledgements', () async {
    final first = await footage('first.mkv'), next = await footage('last.mkv');
    probe.closed = true;
    final files = observer();
    addTearDown(files.dispose);
    final completed = <ClosedObsFile>[],
        finalizations = <ObsFinalizedRecording>[];
    files.closedFiles.listen(completed.add);
    files.finalizedRecordings.listen(finalizations.add);
    await files.start();
    await files.begin('recording-final');
    peer.recording = true;
    peer.emit('RecordStateChanged', {
      'outputState': 'OBS_WEBSOCKET_OUTPUT_STARTED',
      'outputPath': first.path,
    });
    peer.emit('RecordFileChanged', {'newOutputPath': next.path});
    await waitUntil(() => completed.length == 1);
    peer.recording = false;
    peer.emit('RecordStateChanged', {
      'outputState': 'OBS_WEBSOCKET_OUTPUT_STOPPED',
      'outputPath': next.path,
    });
    await waitUntil(() => completed.length == 2);
    expect(finalizations, isEmpty);
    await files.acknowledge(completed.first);
    expect(finalizations, isEmpty);
    await files.acknowledge(completed.last);
    await waitUntil(() => finalizations.isNotEmpty);
    expect(finalizations.single.expectedSegmentCount, 2);
    expect(finalizations.single.completeSequence, isTrue);
    await files.acknowledgeFinalized('recording-final');
  });

  test(
    'restart recovery never invents a complete remote segment count',
    () async {
      final first = await footage('first.mkv'),
          next = await footage('next.mkv');
      probe.closed = true;
      final files = observer();
      final seen = files.closedFiles.first;
      await files.start();
      await files.begin('recording-recovered');
      peer.recording = true;
      peer.emit('RecordStateChanged', {
        'outputState': 'OBS_WEBSOCKET_OUTPUT_STARTED',
        'outputPath': first.path,
      });
      peer.emit('RecordFileChanged', {'newOutputPath': next.path});
      await seen.timeout(const Duration(seconds: 3));
      await files.dispose();
      peer.recording = false;
      final restored = observer();
      addTearDown(restored.dispose);
      final completed = <ClosedObsFile>[];
      restored.closedFiles.listen(completed.add);
      final finalization = restored.finalizedRecordings.first;
      await restored.start();
      await waitUntil(() => completed.length == 2);
      for (final file in completed) {
        await restored.acknowledge(file);
      }
      final result = await finalization.timeout(const Duration(seconds: 3));
      expect(result.expectedSegmentCount, isNull);
      expect(result.knownSegmentCount, 2);
      expect(result.completeSequence, isFalse);
    },
  );

  test(
    'new recording folder retains old unacknowledged footage and active identity safely',
    () async {
      final first = await footage('old-first.mkv'),
          last = await footage('old-last.mkv');
      probe.closed = true;
      final files = observer();
      final seen = <ClosedObsFile>[];
      files.closedFiles.listen(seen.add);
      await files.start();
      await files.begin('recording-old-folder');
      expect(files.currentRecordingId, 'recording-old-folder');
      peer.recording = true;
      peer.emit('RecordStateChanged', {
        'outputState': 'OBS_WEBSOCKET_OUTPUT_STARTED',
        'outputPath': first.path,
      });
      peer.emit('RecordFileChanged', {'newOutputPath': last.path});
      await waitUntil(() => seen.length == 1);
      final next = Directory(p.join(temp.path, 'new-footage'));
      await expectLater(
        files.changeRecordingDirectory(next),
        throwsA(isA<ObsException>()),
      );
      peer.recording = false;
      peer.emit('RecordStateChanged', {
        'outputState': 'OBS_WEBSOCKET_OUTPUT_STOPPED',
        'outputPath': last.path,
      });
      await waitUntil(() => seen.length == 2);
      expect(files.currentRecordingId, isNull);
      await files.changeRecordingDirectory(next);
      await files.dispose();
      final recovered = ObsRecordingFiles(
        client,
        recordingDirectory: next,
        journalDirectory: journals,
        closeProbe: probe,
        onError: errors.add,
      );
      addTearDown(recovered.dispose);
      final redelivered = <ClosedObsFile>[];
      recovered.closedFiles.listen(redelivered.add);
      await recovered.start();
      await waitUntil(() => redelivered.length == 2);
      expect(
        redelivered.map((file) => file.path),
        containsAll([first.path, last.path]),
      );
      expect(await first.exists(), isTrue);
      expect(await last.exists(), isTrue);
    },
  );

  test(
    'failed start never adopts the last path from a previous recording',
    () async {
      final previous = await footage('previous-recording.mkv');
      final files = observer();
      addTearDown(files.dispose);
      final seen = <ClosedObsFile>[];
      files.closedFiles.listen(seen.add);
      await files.start();
      await files.begin('failed-new-recording');
      peer.emit('RecordStateChanged', {
        'outputState': 'OBS_WEBSOCKET_OUTPUT_STOPPED',
        'outputPath': previous.path,
      });
      await waitUntil(() => files.currentRecordingId == null);
      expect(seen, isEmpty);
      expect(errors, isNotEmpty);
      expect(await previous.exists(), isTrue);
    },
  );

  test('production close probe refuses non-Windows execution', () async {
    if (Platform.isWindows) return;
    await expectLater(
      WindowsClosedFileProbe().isClosed('recording.mkv'),
      throwsUnsupportedError,
    );
  });
}
