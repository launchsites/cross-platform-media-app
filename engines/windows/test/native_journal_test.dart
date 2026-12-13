import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:studio_windows/studio_windows.dart';
import 'package:test/test.dart';
import 'support/configuration_peer.dart';

class NativeTestCloseProbe implements ClosedFileProbe {
  final Set<String> checked = {};
  @override
  Future<bool> isClosed(String path) async {
    checked.add(path);
    return true;
  }
}

Future<void> settle(bool Function() ready) async {
  for (var index = 0; index < 100; index++) {
    if (ready()) return;
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  fail('Native recovery condition did not complete.');
}

void main() {
  late ConfigurationPeer peer;
  late ObsClient client;
  late Directory root, footage, journal;
  late File policy;
  late NativeTestCloseProbe probe;
  final warnings = <Object>[];
  setUp(() async {
    warnings.clear();
    peer = await ConfigurationPeer.start();
    client = ObsClient(
      endpoint: peer.endpoint,
      password: 'password',
      autoReconnect: false,
    );
    await client.connect();
    root = await Directory.systemTemp.createTemp('native-obs-journal-');
    footage = await Directory(p.join(root.path, 'footage')).create();
    journal = Directory(p.join(root.path, 'ui-journals'));
    policy = File(p.join(root.path, 'engine', 'segment-policy.json'));
    probe = NativeTestCloseProbe();
  });
  tearDown(() async {
    await client.dispose();
    await peer.dispose();
    await root.delete(recursive: true);
  });
  ObsRecordingFiles observer() => ObsRecordingFiles(
    client,
    recordingDirectory: footage,
    journalDirectory: journal,
    nativePolicyFile: policy,
    closeProbe: probe,
    onError: warnings.add,
  );
  Future<File> media(String name) => File(
    p.join(footage.path, name),
  ).writeAsString('test-only-media-candidate');
  Future<void> checkpoint(
    String id,
    List<File> closed, {
    required int revision,
    File? active,
    String? generation,
    bool complete = true,
  }) async {
    final arm = jsonDecode(await policy.readAsString()) as Map<String, dynamic>;
    await File(
      p.join(policy.parent.path, 'native-recordings', '$id.json'),
    ).writeAsString(
      jsonEncode({
        'schemaVersion': 1,
        'recordingId': id,
        'generation': generation ?? arm['generation'],
        'revision': revision,
        'startedObserved': true,
        'captureStopped': active == null,
        'completeSequence': complete,
        'activePath': active?.path ?? '',
        'activeObservedStartUtc': '2026-12-03T00:10:00Z',
        'observedEndUtc': '2026-12-03T00:20:00Z',
        'nextSequence': closed.length,
        'closedSegments': [
          for (var index = 0; index < closed.length; index++)
            {
              'sequence': index,
              'path': closed[index].path,
              'observedStartUtc': '2026-12-03T00:00:00Z',
              'observedEndUtc': '2026-12-03T00:05:00Z',
            },
        ],
      }),
      flush: true,
    );
  }

  test(
    'native journal recovers every UI-absent split and authoritative final count',
    () async {
      final first = await media('first.mkv'),
          second = await media('second.mkv'),
          third = await media('third.mkv');
      final before = observer();
      await before.start();
      await before.begin('recording-native');
      final arm = jsonDecode(await policy.readAsString()) as Map;
      expect(arm['recordingId'], 'recording-native');
      expect(arm['generation'], matches(r'^[a-f0-9]{32}$'));
      await before
          .dispose(); // Flutter disappears; only OBS writes metadata now.
      await checkpoint('recording-native', [first, second, third], revision: 4);
      final after = observer();
      final seen = <ClosedObsFile>[], finals = <ObsFinalizedRecording>[];
      after.closedFiles.listen(seen.add);
      after.finalizedRecordings.listen(finals.add);
      await after.start();
      await settle(() => seen.length == 3);
      expect(seen.map((file) => file.path), [
        first.path,
        second.path,
        third.path,
      ]);
      expect(finals, isEmpty);
      for (final file in seen) {
        await after.acknowledge(file);
      }
      await settle(() => finals.isNotEmpty);
      expect(finals.single.expectedSegmentCount, 3);
      expect(finals.single.completeSequence, isTrue);
      await after.acknowledgeFinalized('recording-native');
      await after.dispose();
      final again = observer();
      addTearDown(again.dispose);
      final duplicate = <ClosedObsFile>[];
      again.closedFiles.listen(duplicate.add);
      await again.start();
      await again.recoverNativeJournals();
      expect(duplicate, isEmpty);
    },
  );
  test(
    'native active path is retained and never emitted while recording continues',
    () async {
      final first = await media('first.mkv'),
          active = await media('active.mkv');
      final files = observer();
      addTearDown(files.dispose);
      final seen = <ClosedObsFile>[];
      files.closedFiles.listen(seen.add);
      await files.start();
      await files.begin('recording-active');
      peer.recording = true;
      await checkpoint(
        'recording-active',
        [first],
        revision: 2,
        active: active,
      );
      await files.recoverNativeJournals();
      await settle(() => seen.length == 1);
      expect(files.currentRecordingId, 'recording-active');
      expect(seen.single.path, first.path);
      expect(probe.checked, isNot(contains(active.path)));
    },
  );
  test(
    'wrong generation cannot import or finalise another recording',
    () async {
      final first = await media('first.mkv');
      final files = observer();
      addTearDown(files.dispose);
      final seen = <ClosedObsFile>[], finals = <ObsFinalizedRecording>[];
      files.closedFiles.listen(seen.add);
      files.finalizedRecordings.listen(finals.add);
      await files.start();
      await files.begin('recording-generation');
      await checkpoint(
        'recording-generation',
        [first],
        revision: 2,
        generation: '0' * 32,
      );
      await files.recoverNativeJournals();
      expect(seen, isEmpty);
      expect(finals, isEmpty);
    },
  );
  test(
    'unacknowledged local/native path conflict poisons completion',
    () async {
      final local = await media('local.mkv'),
          active = await media('active.mkv'),
          changed = await media('changed.mkv');
      final files = observer();
      addTearDown(files.dispose);
      final seen = <ClosedObsFile>[], finals = <ObsFinalizedRecording>[];
      files.closedFiles.listen(seen.add);
      files.finalizedRecordings.listen(finals.add);
      await files.start();
      await files.begin('recording-conflict');
      peer.recording = true;
      peer.emit('RecordStateChanged', {
        'outputState': 'OBS_WEBSOCKET_OUTPUT_STARTED',
        'outputPath': local.path,
      });
      peer.emit('RecordFileChanged', {'newOutputPath': active.path});
      await settle(() => seen.length == 1);
      await checkpoint('recording-conflict', [changed], revision: 3);
      peer.recording = false;
      await files.recoverNativeJournals();
      await settle(() => seen.length == 2);
      for (final file in seen) {
        await files.acknowledge(file);
      }
      await settle(() => finals.isNotEmpty);
      expect(finals.single.completeSequence, isFalse);
      expect(finals.single.expectedSegmentCount, isNull);
      expect(seen.map((file) => file.path), isNot(contains(changed.path)));
      expect(warnings, isNotEmpty);
    },
  );
  test(
    'acknowledged path identity survives restart and rejects a changed native prefix',
    () async {
      final first = await media('first.mkv'),
          active = await media('active.mkv'),
          changed = await media('changed.mkv');
      final files = observer();
      final seen = <ClosedObsFile>[];
      files.closedFiles.listen(seen.add);
      await files.start();
      await files.begin('recording-prefix');
      peer.recording = true;
      await checkpoint(
        'recording-prefix',
        [first],
        revision: 2,
        active: active,
      );
      await files.recoverNativeJournals();
      await settle(() => seen.length == 1);
      await files.acknowledge(seen.single);
      await files.dispose();
      await checkpoint('recording-prefix', [changed], revision: 3);
      peer.recording = false;
      final after = observer();
      addTearDown(after.dispose);
      final recovered = <ClosedObsFile>[], finals = <ObsFinalizedRecording>[];
      after.closedFiles.listen(recovered.add);
      after.finalizedRecordings.listen(finals.add);
      await after.start();
      await settle(() => recovered.isNotEmpty);
      for (final file in recovered) {
        await after.acknowledge(file);
      }
      await settle(() => finals.isNotEmpty);
      expect(finals.single.completeSequence, isFalse);
      expect(finals.single.expectedSegmentCount, isNull);
      expect(recovered.map((file) => file.path), isNot(contains(changed.path)));
      expect(warnings, isNotEmpty);
    },
  );
  test(
    'concurrent duration configuration preserves the recording generation arm',
    () async {
      final files = observer();
      addTearDown(files.dispose);
      await files.start();
      final segments = ObsSegmentController(
        client,
        onError: warnings.add,
        nativePolicyFile: policy,
      );
      addTearDown(segments.stop);
      await Future.wait([
        files.begin('recording-concurrent'),
        segments.configure(duration: const Duration(seconds: 120)),
      ]);
      final arm = jsonDecode(await policy.readAsString()) as Map;
      expect(arm['recordingId'], 'recording-concurrent');
      expect(arm['generation'], matches(r'^[a-f0-9]{32}$'));
      expect(arm['durationSeconds'], 120);
    },
  );
  test(
    'native readiness requires fresh journal and callback registration proof',
    () async {
      await policy.parent.create(recursive: true);
      final segments = ObsSegmentController(
        client,
        onError: warnings.add,
        nativePolicyFile: policy,
      );
      addTearDown(segments.stop);
      var sequence = 0;
      Future<void> heartbeat() =>
          File('${policy.path}.heartbeat').writeAsString(
            jsonEncode({
              'schemaVersion': 1,
              'heartbeatSequence': ++sequence,
              'journalSupportVersion': 1,
              'journalReady': true,
              'signalReady': true,
              'journalHealthy': true,
              'durationSeconds': 300,
              'policyPath': policy.path,
              'journalRoot': p.join(policy.parent.path, 'native-recordings'),
              'profileName': peer.profile,
            }),
          );
      await heartbeat();
      final ticker = Timer.periodic(const Duration(milliseconds: 200), (_) {
        unawaited(heartbeat());
      });
      addTearDown(ticker.cancel);
      await segments.ensureNativeReady();
      ticker.cancel();
      await File('${policy.path}.heartbeat').delete();
      await expectLater(
        segments.ensureNativeReady(),
        throwsA(isA<ObsException>()),
      );
    },
  );
}
