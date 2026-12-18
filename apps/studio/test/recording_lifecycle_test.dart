import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_core/studio_core.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_media/studio_media.dart';
import 'package:studio_storage/studio_storage.dart';

import 'fixture_media_tools.dart';

void main() {
  late Directory fixtureDirectory, root, shared;
  late File fixture;
  late Duration mediaDuration;
  late LifecycleTestEngine engine;
  late WorkspaceController model;
  final firstCaptureUtc = DateTime.utc(2026, 1, 2, 16);
  setUpAll(() async {
    fixtureDirectory = await Directory.systemTemp.createTemp(
      'studio-lifecycle-fixture-',
    );
    fixture = File(p.join(fixtureDirectory.path, 'known.mp4'));
    final generated = await Process.run('ffmpeg', [
      '-v',
      'error',
      '-nostdin',
      '-n',
      '-f',
      'lavfi',
      '-i',
      'testsrc2=size=64x64:rate=30:duration=0.2',
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=440:sample_rate=48000:duration=0.2',
      '-c:v',
      'libx264',
      '-threads',
      '1',
      '-preset',
      'ultrafast',
      '-pix_fmt',
      'yuv420p',
      '-c:a',
      'aac',
      '-shortest',
      fixture.path,
    ], runInShell: false);
    expect(generated.exitCode, 0, reason: generated.stderr.toString());
    mediaDuration = (await MediaProbe(
      MediaToolchain(ffmpegPath: 'ffmpeg', ffprobePath: 'ffprobe'),
    ).inspect(fixture.path, fullDecode: true)).duration;
  });
  tearDownAll(() async {
    await fixtureDirectory.delete(recursive: true);
  });
  setUp(() async {
    root = await Directory.systemTemp.createTemp('studio-lifecycle-');
    shared = await Directory(p.join(root.path, 'shared')).create();
    model = WorkspaceController(
      applicationDirectory: root,
      recordingEngineFactory: (support) => engine = LifecycleTestEngine(
        support,
        fixture,
        mediaDuration,
        firstCaptureUtc,
      ),
      ffmpegExecutable: fixtureMediaTool('ffmpeg'),
      ffprobeExecutable: fixtureMediaTool('ffprobe'),
    );
    await model.initialize();
    expect(model.error, isNull);
    final id = model.workspace!.id;
    await model.saveWorkspace(
      WorkspaceRecord(
        id: id,
        name: 'Friends',
        destinationPath: shared.path,
        autoShare: true,
      ),
    );
    await model.reconnect();
    expect(model.error, isNull);
    await model.selectSource(
      LifecycleTestEngine.source,
      selectedFormat: LifecycleTestEngine.source.formats.single,
      rate: 30,
    );
  });
  tearDown(() async {
    await model.shutdown();
    model.dispose();
    await root.delete(recursive: true);
  });

  Future<void> publishCurrentPart() async {
    await engine.publishPart();
    await waitUntil(
      () => model.database!.segments(model.activeRecordingId!).length == 1,
    );
  }

  Future<void> waitForManifest(String id) async {
    final jobId = 'manifest-$id';
    await waitUntil(() => model.jobs.any((job) => job.id == jobId));
    await model.transfers!.awaitCompleted([
      jobId,
    ], timeout: const Duration(seconds: 15));
  }

  test(
    'native final event inside stop precedes method return without a false finalization error',
    () async {
      await model.start();
      final id = model.activeRecordingId!;
      expect(model.database!.recording(id)!.startUtc, firstCaptureUtc);
      await publishCurrentPart();
      final segment = model.database!.segments(id).single;
      expect(
        segment.sequence,
        0,
        reason: 'Native one-based segment sequence must normalize to zero.',
      );
      expect(segment.startOffsetUs, 0);
      expect(segment.endOffsetUs, mediaDuration.inMicroseconds);
      var observedBeforeReturn = false;
      engine.beforeStopReturns = () {
        final current = model.database!.recording(id)!;
        observedBeforeReturn =
            current.captureComplete && current.status == 'completed';
        expect(current.endUtc, firstCaptureUtc.add(mediaDuration));
      };
      await model.stop();
      expect(observedBeforeReturn, isTrue);
      expect(model.error, isNull);
      final finalRecord = model.database!.recording(id)!;
      expect(finalRecord.captureComplete, isTrue);
      expect(finalRecord.expectedSegmentCount, 1);
      expect(finalRecord.endUtc, firstCaptureUtc.add(mediaDuration));
      expect(model.database!.recordingMediaComplete(id), isTrue);
      expect(await sha256File(File(segment.path)), segment.sha256);
      await waitForManifest(id);
      final remote = (await RemoteRecordingIndex(
        LocalFolderProvider(id: 'another-participant', root: shared),
      ).scan()).recordings.single;
      expect(remote.isComplete, isTrue);
      expect(remote.segments.single.sequence, 0);
      expect(remote.duration, mediaDuration);
    },
  );

  test(
    'failed native finalizer retains independently playable footage without declaring capture complete',
    () async {
      engine.successfulFinalization = false;
      await model.start();
      final id = model.activeRecordingId!;
      await publishCurrentPart();
      await model.stop();
      await Future<void>.delayed(const Duration(milliseconds: 10));
      final record = model.database!.recording(id)!;
      expect(record.captureComplete, isFalse);
      expect(record.status, 'interrupted');
      expect(model.database!.recordingMediaComplete(id), isFalse);
      expect(model.jobs.any((job) => job.id == 'manifest-$id'), isFalse);
      expect(
        model.database!.readSetting(
          'captureIncident.${sha256.convert(utf8.encode(id))}',
        ),
        isNotNull,
      );
      final segment = model.database!.segments(id).single;
      expect(await File(segment.path).exists(), isTrue);
      expect(await sha256File(File(segment.path)), segment.sha256);
      expect(
        (await RemoteRecordingIndex(
          LocalFolderProvider(id: 'peer', root: shared),
        ).scan()).recordings.every((r) => !r.isComplete),
        isTrue,
      );
    },
  );

  test(
    'stop publishes the chosen title without replacing the ready part',
    () async {
      await model.start();
      final id = model.activeRecordingId!;
      final defaultTitle = model.database!.recording(id)!.displayTitle;
      expect(defaultTitle, endsWith(' recording 1'));
      await publishCurrentPart();
      final part = model.database!.segments(id).single;
      await model.stopAndNameRecording((recording) async {
        expect(recording.id, id);
        expect(recording.displayTitle, defaultTitle);
        expect(model.jobs.any((job) => job.id == 'manifest-$id'), isFalse);
        return '  Final round  ';
      });
      expect(model.database!.recordings(query: 'final round').single.id, id);
      await waitForManifest(id);
      final remote = (await RemoteRecordingIndex(
        LocalFolderProvider(id: 'another-participant', root: shared),
      ).scan()).recordings.single;
      expect(remote.displayTitle, 'Final round');
      expect(remote.segments.single.sha256, part.sha256);
    },
  );

  test('cancelling the post-stop title keeps the saved default', () async {
    await model.start();
    final id = model.activeRecordingId!;
    final defaultTitle = model.database!.recording(id)!.displayTitle;
    await publishCurrentPart();
    await model.stopAndNameRecording((recording) async {
      expect(recording.displayTitle, defaultTitle);
      return null;
    });
    expect(model.database!.recording(id)!.displayTitle, defaultTitle);
    await waitForManifest(id);
  });

  test(
    'stale capture-start event cannot retimestamp a newer active recording',
    () async {
      await model.start();
      final oldId = model.activeRecordingId!;
      await publishCurrentPart();
      await model.stop();
      final oldStart = model.database!.recording(oldId)!.startUtc;
      engine.nextCaptureUtc = firstCaptureUtc.add(const Duration(hours: 1));
      await model.start();
      final activeId = model.activeRecordingId!;
      expect(activeId, isNot(oldId));
      final activeStart = model.database!.recording(activeId)!.startUtc;
      engine.emit(
        EngineEvent('captureStarted', {
          'recordingId': oldId,
          'startUTC': DateTime.utc(2001, 1, 1).toIso8601String(),
          'sourcePTSValue': 99,
          'sourcePTSTimescale': 1000,
          'hostPTSValue': 99,
          'hostPTSTimescale': 1000,
        }),
      );
      await Future<void>.delayed(Duration.zero);
      expect(model.database!.recording(activeId)!.startUtc, activeStart);
      expect(model.database!.recording(oldId)!.startUtc, oldStart);
      expect(model.error, isNull);
    },
  );
}

Future<void> waitUntil(bool Function() predicate) async {
  final expires = DateTime.now().add(const Duration(seconds: 15));
  while (!predicate()) {
    if (DateTime.now().isAfter(expires)) {
      throw TimeoutException('The recording lifecycle event did not settle.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// Test-only engine: events deliberately race command acknowledgements. Media
/// bytes are actual validated FFmpeg fixtures, not a production capture claim.
class LifecycleTestEngine implements RecordingEngine {
  LifecycleTestEngine(
    this.support,
    this.fixture,
    this.duration,
    this.nextCaptureUtc,
  );
  static const source = CaptureSource(
    id: 'test-card',
    name: 'Test capture card',
    kind: SourceKind.captureCard,
    formats: [
      CaptureFormat(index: 0, width: 64, height: 64, frameRates: [30]),
    ],
  );
  final Directory support;
  final File fixture;
  final Duration duration;
  DateTime nextCaptureUtc;
  DateTime? captureUtc;
  String? activeId;
  bool connected = false, recording = false, successfulFinalization = true;
  void Function()? beforeStopReturns;
  final _events = StreamController<EngineEvent>.broadcast(sync: true);
  @override
  Stream<EngineEvent> get events => _events.stream;
  @override
  bool get supportsStreaming => false;
  @override
  Future<void> connect() async {
    connected = true;
  }

  @override
  Future<List<CaptureSource>> sources({
    bool includeTestCameras = false,
  }) async => [source];
  @override
  Future<void> selectSource(
    CaptureSource selected, {
    CaptureFormat? format,
    double? fps,
  }) async {
    if (selected.id != source.id) throw StateError('Unexpected test source');
  }

  @override
  Future<EngineSnapshot> snapshot() async => EngineSnapshot(
    connected: connected,
    recording: recording,
    duration: recording ? duration : Duration.zero,
  );
  @override
  Future<void> start(String recordingId) async {
    activeId = recordingId;
    captureUtc = nextCaptureUtc;
    recording = true;
    emit(
      EngineEvent('captureStarted', {
        'recordingId': recordingId,
        'startUTC': captureUtc!.toIso8601String(),
        'sourcePTSValue': 1000,
        'sourcePTSTimescale': 1000,
        'hostPTSValue': 2000,
        'hostPTSTimescale': 1000,
      }),
    );
  }

  Future<void> publishPart() async {
    final directory = Directory(p.join(support.path, 'recordings', activeId!));
    await directory.create(recursive: true);
    final file = await fixture.copy(p.join(directory.path, 'Part001.mp4'));
    emit(
      EngineEvent('segmentReady', {
        'recordingId': activeId,
        'path': file.path,
        'shareable': true,
        'sequence': 1,
        'startSeconds': 0,
        'endSeconds': duration.inMicroseconds / 1000000,
      }),
    );
  }

  @override
  Future<void> stop() async {
    recording = false;
    emit(
      EngineEvent('recordingFinalized', {
        'recordingId': activeId,
        'expectedSegmentCount': 1,
        'endUTC': captureUtc!.add(duration).toIso8601String(),
        'completeSequence': true,
        'successful': successfulFinalization,
      }),
    );
    await Future<void>.delayed(Duration.zero);
    beforeStopReturns?.call();
  }

  void emit(EngineEvent event) => _events.add(event);
  @override
  Future<void> dispose() async {
    recording = false;
    await _events.close();
  }
}
