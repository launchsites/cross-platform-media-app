import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_core/studio_core.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_storage/studio_storage.dart';

import 'fixture_media_tools.dart';

void main() {
  late Directory fixtures, root, shared;
  late File rawFixture;
  WorkspaceController? model;
  late ClosedFileTestEngine engine;
  setUpAll(() async {
    fixtures = await Directory.systemTemp.createTemp('studio-removal-media-');
    rawFixture = File(p.join(fixtures.path, 'known.mkv'));
    final result = await Process.run('ffmpeg', [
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
      '-metadata:s:a:0',
      'title=Gameplay Audio',
      '-shortest',
      rawFixture.path,
    ]);
    expect(result.exitCode, 0, reason: result.stderr.toString());
  });
  tearDownAll(() async {
    await fixtures.delete(recursive: true);
  });
  setUp(() async {
    root = await Directory.systemTemp.createTemp('studio-removal-workflow-');
    shared = await Directory(p.join(root.path, 'shared')).create();
  });
  tearDown(() async {
    await model?.shutdown();
    model?.dispose();
    model = null;
    await root.delete(recursive: true);
  });

  Future<String> capture({
    bool share = true,
    Future<void> Function(Directory)? beforeClosed,
  }) async {
    final support = Directory(p.join(root.path, 'app'));
    model = WorkspaceController(
      applicationDirectory: support,
      recordingEngineFactory: (_) => engine = ClosedFileTestEngine(),
      ffmpegExecutable: fixtureMediaTool('ffmpeg'),
      ffprobeExecutable: fixtureMediaTool('ffprobe'),
    );
    await model!.initialize();
    expect(model!.error, isNull);
    final workspace = WorkspaceRecord(
      id: model!.workspace!.id,
      name: 'Friends',
      destinationPath: shared.path,
      autoShare: share,
    );
    await model!.saveWorkspace(workspace);
    await model!.reconnect();
    await model!.selectSource(
      ClosedFileTestEngine.source,
      selectedFormat: ClosedFileTestEngine.source.formats.single,
      rate: 30,
    );
    await model!.start();
    expect(model!.error, isNull);
    final id = model!.activeRecordingId!;
    final originals = await Directory(
      p.join(model!.recordingRoot.path, 'obs'),
    ).create(recursive: true);
    await beforeClosed?.call(Directory(p.join(model!.recordingRoot.path, id)));
    for (var sequence = 0; sequence < 2; sequence++) {
      final raw = await rawFixture.copy(
        p.join(originals.path, '$id-$sequence.mkv'),
      );
      engine.rawFiles.add(raw);
      engine.emit(
        EngineEvent('closedFile', {
          'recordingId': id,
          'sequence': sequence,
          'path': raw.path,
          'observedStartUtc': engine.captureStart.toIso8601String(),
        }),
      );
    }
    await waitUntil(() => model!.database!.segments(id).length == 2, model!);
    await model!.stop();
    expect(model!.error, isNull);
    expect(model!.database!.recordingMediaComplete(id), isTrue);
    final journal =
        model!.database!.readSetting(
              'originals.${sha256.convert(utf8.encode(id))}',
            )
            as List;
    expect(
      journal,
      hasLength(2),
      reason:
          'Actual closed-file handling must persist raw-original integrity before deletion.',
    );
    for (final raw in engine.rawFiles) {
      final entry = journal.cast<Map>().singleWhere(
        (entry) => entry['path'] == raw.path,
      );
      expect(entry['sha256'], await sha256File(raw));
      expect(entry['sizeBytes'], await raw.length());
    }
    if (share) {
      final requiredIds = {'$id-0', '$id-1', 'manifest-$id'};
      // Native finalization can register the manifest before a closed part's
      // asynchronous manifest write finishes registering that part's upload.
      await waitUntil(
        () => model!.jobs.map((job) => job.id).toSet().containsAll(requiredIds),
        model!,
      );
      await model!.transfers!.awaitCompleted(
        requiredIds,
        timeout: const Duration(seconds: 20),
      );
    }
    return id;
  }

  test(
    'OBS redelivery repairs unindexed MP4s and preserves prior files before sharing',
    () async {
      final previous = <String>[];
      late final File oldStage;
      final id = await capture(
        beforeClosed: (folder) async {
          await folder.create(recursive: true);
          oldStage = await File(
            p.join(folder.path, 'part-0000.mp4.preparing.mp4'),
          ).writeAsString('leave alone');
          final truncated = await File(
            p.join(folder.path, 'part-0000.mp4'),
          ).writeAsString('incomplete');
          final unrelated = File(p.join(folder.path, 'part-0001.mp4'));
          final generated = await Process.run(fixtureMediaTool('ffmpeg'), [
            '-v',
            'error',
            '-nostdin',
            '-n',
            '-i',
            rawFixture.path,
            '-an',
            '-c:v',
            'copy',
            unrelated.path,
          ]);
          expect(generated.exitCode, 0, reason: generated.stderr.toString());
          previous.addAll([
            await sha256File(truncated),
            await sha256File(unrelated),
          ]);
        },
      );
      final parts = model!.database!.segments(id);
      expect(await oldStage.readAsString(), 'leave alone');
      expect(parts[0].sha256, parts[1].sha256);
      for (final (i, part) in parts.indexed) {
        expect(part.sha256, isNot(previous[i]));
        final prior = File(part.path).parent
            .listSync()
            .whereType<File>()
            .singleWhere((f) => f.path.startsWith('${part.path}.unverified-'));
        expect(await sha256File(prior), previous[i]);
        final job = model!.jobs.singleWhere((j) => j.id == part.id);
        expect(job.remoteFile!.sha256, part.sha256);
      }
    },
  );

  test(
    'OBS redelivery restores a damaged indexed part only from its exact original',
    () async {
      final id = await capture(share: false);
      final first = model!.database!.segments(id).first;
      final ready = File(first.path);
      await ready.writeAsString('broken copy');
      void retry() => engine.emit(
        EngineEvent('closedFile', {
          'recordingId': id,
          'path': engine.rawFiles.first.path,
          'sequence': 0,
        }),
      );
      retry();
      await waitUntil(() => !model!.preparingMedia, model!);
      expect(model!.error, isNull);
      expect(await sha256File(ready), first.sha256);
      retry();
      await waitUntil(() => !model!.preparingMedia, model!);
      expect(model!.error, isNull);
      expect(model!.database!.segments(id), hasLength(2));
      expect(
        ready.parent.listSync().where(
          (f) => f.path.startsWith('${first.path}.unverified-'),
        ),
        hasLength(1),
      );
      expect(model!.jobs, isEmpty);
      // A damaged source must not displace an existing copy or leave a
      // half-written candidate behind.
      await ready.writeAsString('keep this copy');
      await engine.rawFiles.first.writeAsString('bad source');
      retry();
      await waitUntil(() => !model!.preparingMedia, model!);
      expect(model!.error, isNotNull);
      expect(await ready.readAsString(), 'keep this copy');
      expect(model!.database!.segments(id).first.sha256, first.sha256);
      expect(
        ready.parent.listSync().where(
          (f) => p.basename(f.path).startsWith('.obs-'),
        ),
        isEmpty,
      );
    },
  );

  Future<Map<String, String>> remoteBytes() async {
    final output = <String, String>{};
    await for (final entity in shared.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is File) {
        output[p.relative(entity.path, from: shared.path)] = await sha256File(
          entity,
        );
      }
    }
    return output;
  }

  test(
    'sharing never deletes originals and explicit local removal preserves every remote file and unindexed artifact',
    () async {
      final id = await capture();
      final parts = model!.database!.segments(id);
      final before = await remoteBytes();
      expect(before, isNotEmpty);
      final keep = await File(
        p.join(p.dirname(parts.first.path), 'Keep Unindexed.mp4'),
      ).writeAsBytes([9, 8, 7]);
      final manifest = File(
        p.join(p.dirname(parts.first.path), 'Recording Manifest-0.json'),
      );
      expect(await manifest.exists(), isTrue);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      for (final raw in engine.rawFiles) {
        expect(await raw.exists(), isTrue);
      }
      for (final part in parts) {
        expect(await sha256File(File(part.path)), part.sha256);
      }
      expect(model!.localCopyRemoved(id), isFalse);
      await model!.deleteLocalRecording(id);
      expect(model!.localCopyRemoved(id), isTrue);
      for (final raw in engine.rawFiles) {
        expect(await raw.exists(), isFalse);
      }
      for (final part in parts) {
        expect(await File(part.path).exists(), isFalse);
      }
      expect(await keep.readAsBytes(), [9, 8, 7]);
      expect(await manifest.exists(), isTrue);
      expect(model!.database!.recording(id), isNotNull);
      expect(model!.database!.segments(id), hasLength(2));
      expect(await remoteBytes(), before);
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );

  test(
    'waiting paused and failed transfers refuse local deletion until explicitly cancelled',
    () async {
      final id = await capture(share: false);
      final parts = model!.database!.segments(id);
      model!.transfers!.suspend();
      final job = model!.transfers!.enqueueUpload(
        providerId: model!.workspace!.id,
        sourcePath: parts.first.path,
        remoteKey: '$id/pending.mp4',
        metadata: {'recording': model!.database!.recording(id)!.toJson()},
      );
      for (final status in [
        TransferStatus.waiting,
        TransferStatus.paused,
        TransferStatus.failed,
      ]) {
        model!.transferDatabase!.setStatus(job.id, status);
        await expectLater(model!.deleteLocalRecording(id), throwsStateError);
        expect(model!.localCopyRemoved(id), isFalse);
        for (final part in parts) {
          expect(await sha256File(File(part.path)), part.sha256);
        }
        for (final raw in engine.rawFiles) {
          expect(await raw.exists(), isTrue);
        }
      }
      model!.transfers!.cancel(job.id);
      await model!.deleteLocalRecording(id);
      expect(model!.localCopyRemoved(id), isTrue);
      expect(await remoteBytes(), isEmpty);
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );

  test(
    'a corrupted raw original refuses the whole request before valid prepared footage is removed',
    () async {
      final id = await capture();
      final parts = model!.database!.segments(id);
      final before = await remoteBytes();
      final changed = engine.rawFiles.last;
      final bytes = await changed.readAsBytes();
      bytes[bytes.length - 1] ^= 1;
      await changed.writeAsBytes(bytes, flush: true);
      await expectLater(model!.deleteLocalRecording(id), throwsStateError);
      expect(model!.localCopyRemoved(id), isFalse);
      expect(model!.busy, isFalse);
      for (final part in parts) {
        expect(await sha256File(File(part.path)), part.sha256);
      }
      expect(await changed.readAsBytes(), bytes);
      expect(await engine.rawFiles.first.exists(), isTrue);
      expect(await remoteBytes(), before);
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );

  test(
    'explicitly removed local media can be restored from unchanged shared footage and clears its removal marker',
    () async {
      final id = await capture();
      final expected = model!.database!.segments(id);
      final before = await remoteBytes();
      await model!.synchronizeLibrary();
      final remote = model!.remoteRecordings.single;
      expect(remote.isComplete, isTrue);
      await model!.deleteLocalRecording(id);
      expect(model!.localCopyRemoved(id), isTrue);
      final requested = await model!.downloadRecording(remote);
      expect(requested, hasLength(2));
      await model!.transfers!.awaitCompleted(
        requested,
        timeout: const Duration(seconds: 20),
      );
      await model!.reconcileDownloads();
      expect(model!.error, isNull);
      expect(model!.localCopyRemoved(id), isFalse);
      final restored = model!.database!.segments(id);
      expect(restored, hasLength(2));
      for (final part in restored) {
        expect(
          await sha256File(File(part.path)),
          expected[part.sequence].sha256,
        );
      }
      for (final raw in engine.rawFiles) {
        expect(
          await raw.exists(),
          isFalse,
          reason:
              'Restoring normal MP4 editing media does not recreate explicitly deleted original containers.',
        );
      }
      expect(model!.database!.recordingMediaComplete(id), isTrue);
      expect(await remoteBytes(), before);
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );
}

Future<void> waitUntil(bool Function() done, WorkspaceController model) async {
  final expires = DateTime.now().add(const Duration(seconds: 20));
  while (!done()) {
    if (model.error != null) throw StateError(model.error!);
    if (DateTime.now().isAfter(expires)) {
      throw TimeoutException('Closed media processing did not settle.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// Test-only native event source. Real MKV bytes pass through the production
/// remuxer, validator, original-integrity journal, queue and deletion code.
final class ClosedFileTestEngine
    implements RecordingEngine, RecordingRecoveryEngine {
  static const source = CaptureSource(
    id: 'test-capture',
    name: 'Test gameplay',
    kind: SourceKind.game,
    formats: [
      CaptureFormat(index: 0, width: 64, height: 64, frameRates: [30]),
    ],
  );
  final eventsController = StreamController<EngineEvent>.broadcast(sync: true);
  final rawFiles = <File>[];
  final captureStart = DateTime.utc(2026, 12, 3, 12);
  bool connected = false, running = false;
  String? id;
  @override
  Stream<EngineEvent> get events => eventsController.stream;
  @override
  bool get supportsStreaming => false;
  @override
  String? get currentRecordingId => running ? id : null;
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
    CaptureSource source, {
    CaptureFormat? format,
    double? fps,
  }) async {}
  @override
  Future<EngineSnapshot> snapshot() async =>
      EngineSnapshot(connected: connected, recording: running);
  @override
  Future<void> start(String recordingId) async {
    id = recordingId;
    running = true;
    emit(
      EngineEvent('captureStarted', {
        'recordingId': id,
        'startUTC': captureStart.toIso8601String(),
      }),
    );
  }

  @override
  Future<void> stop() async {
    running = false;
    emit(
      EngineEvent('recordingFinalized', {
        'recordingId': id,
        'expectedSegmentCount': 2,
        'successful': true,
        'completeSequence': true,
        'endUTC': captureStart
            .add(const Duration(milliseconds: 400))
            .toIso8601String(),
      }),
    );
    await Future<void>.delayed(Duration.zero);
  }

  void emit(EngineEvent event) => eventsController.add(event);
  @override
  Future<void> dispose() async {
    await eventsController.close();
  }
}
