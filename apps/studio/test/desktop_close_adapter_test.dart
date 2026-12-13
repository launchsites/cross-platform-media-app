import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:studio_app/desktop_close.dart';
import 'package:studio_app/desktop_close_adapter.dart';
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_core/studio_core.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';
import 'package:studio_storage/studio_storage.dart';
import 'package:studio_windows/studio_windows.dart';

void main() {
  late Directory root;
  final models = <WorkspaceController>[];
  setUp(() async {
    root = await Directory.systemTemp.createTemp('studio-close-adapter-');
  });
  tearDown(() async {
    for (final model in models.reversed) {
      await model.shutdown();
      model.dispose();
    }
    models.clear();
    await root.delete(recursive: true);
  });

  WorkspaceController localModel(_NativeOutputEngine engine) {
    final database = StudioDatabase.open(p.join(root.path, 'metadata.sqlite'));
    final workspace = WorkspaceRecord(id: 'friends', name: 'Friends');
    database.saveWorkspace(workspace);
    database.beginRecording(
      RecordingRecord(
        id: 'native-recording',
        workspaceId: workspace.id,
        creatorName: 'Player',
        sourceName: 'Selected game',
        startUtc: DateTime.now().toUtc(),
      ),
    );
    final model = WorkspaceController()
      ..database = database
      ..support = root
      ..workspace = workspace
      ..activeRecordingId = 'native-recording'
      ..recorder = RecordingController(engine)
      ..loading = false;
    models.add(model);
    return model;
  }

  test(
    'first-run close never initializes or provisions recording equipment',
    () async {
      var factoryCalls = 0;
      final model = WorkspaceController(
        applicationDirectory: root,
        recordingEngineFactory: (_) {
          factoryCalls++;
          throw StateError('Closing must not prepare equipment.');
        },
      );
      models.add(model);
      final callbacks = desktopCloseCallbacks(model);
      final empty = await callbacks.readState();
      expect(empty.needsDecision, isFalse);
      expect(await callbacks.closeIdleEngine(), isTrue);
      await callbacks.stopRecording();
      await callbacks.stopStreaming();
      expect(factoryCalls, 0);
      expect(model.database, isNull);

      // Exercise the real Windows bridge's unprepared branch on this host. A
      // launcher that does not exist must never be invoked merely to close a new
      // installation; no OBS process or native capture capability is simulated.
      final engineRoot = p.join(root.path, 'unprepared-engine');
      final engine = WindowsRecordingEngine(
        ManagedObs(
          rootDirectory: engineRoot,
          launcherScript: p.join(root.path, 'must-not-run.ps1'),
        ),
        recordingDirectory: Directory(p.join(root.path, 'recordings')),
      );
      model.recorder = RecordingController(engine);
      expect((await callbacks.readState()).needsDecision, isFalse);
      expect(await callbacks.closeIdleEngine(), isTrue);
      expect(engine.hasClient, isFalse);
      expect(await Directory(engineRoot).exists(), isFalse);
      await callbacks.shutdown();
      expect(factoryCalls, 0);
      expect(await Directory(engineRoot).exists(), isFalse);
    },
  );

  test(
    'adapter queries actual outputs and uses independent explicit stops',
    () async {
      final engine = _NativeOutputEngine()
        ..recording = true
        ..streaming = true;
      final model = localModel(engine);
      final broadcast = _NativeBroadcastSession(engine);
      model.broadcast = broadcast;
      final callbacks = desktopCloseCallbacks(model);

      // Neither cached controller has observed the already-running outputs.
      expect(model.recording, isFalse);
      expect(model.broadcastHealth.active, isFalse);
      final actual = await callbacks.readState();
      expect(actual.recording, isTrue);
      expect(actual.streaming, isTrue);
      expect(engine.startCalls, 0);
      expect(engine.connectCalls, 0);

      // The inverse stale state must not leave an idle engine looking active.
      model.recorder!.state = const EngineSnapshot(
        connected: true,
        recording: true,
        streaming: true,
      );
      model.broadcastHealth = const BroadcastHealth(
        phase: 'live',
        active: true,
      );
      engine.recording = false;
      engine.streaming = false;
      final idle = await callbacks.readState();
      expect(idle.hasActiveOutputs, isFalse);

      engine.recording = true;
      engine.streaming = true;
      await callbacks.stopRecording();
      expect(engine.stopCalls, 1);
      expect(engine.recording, isFalse);
      expect(engine.streaming, isTrue);
      expect(broadcast.stopCalls, 0);
      await callbacks.stopRecording();
      expect(
        engine.stopCalls,
        1,
        reason: 'An idle recording is never toggled on.',
      );
      await callbacks.stopStreaming();
      await callbacks.stopStreaming();
      expect(broadcast.stopCalls, 2);
      expect(broadcast.startCalls, 0);
      expect(engine.startCalls, 0);
      expect((await callbacks.readState()).hasActiveOutputs, isFalse);
      expect(
        model.database!.recording('native-recording')!.status,
        'interrupted',
      );
      expect(
        model.database!.recordingMediaComplete('native-recording'),
        isFalse,
      );
      expect(model.error, isNull);
    },
  );

  test(
    'background close releases real controller clients without stopping native outputs',
    () async {
      final engine = _NativeOutputEngine()
        ..recording = true
        ..streaming = true;
      final model = localModel(engine);
      final broadcast = _NativeBroadcastSession(engine);
      model.broadcast = broadcast;
      final window = _CloseWindow();
      final decisions = <DesktopCloseState>[];
      final errors = <String>[];
      final coordinator = DesktopCloseCoordinator(
        window: window,
        callbacks: desktopCloseCallbacks(model),
        choose: (state) async {
          decisions.add(state);
          return DesktopCloseChoice.continueInBackground;
        },
        inform: (message) async => errors.add(message),
      );
      await coordinator.install();
      expect(await coordinator.requestClose(), DesktopCloseOutcome.closed);
      expect(decisions.single.hasActiveOutputs, isTrue);
      expect(window.destroyed, isTrue);
      expect(errors, isEmpty);
      expect(engine.disposed, isTrue);
      expect(broadcast.disposed, isTrue);
      expect(engine.recording, isTrue);
      expect(engine.streaming, isTrue);
      expect(engine.startCalls, 0);
      expect(engine.stopCalls, 0);
      expect(broadcast.stopCalls, 0);
      final reopened = StudioDatabase.open(
        p.join(root.path, 'metadata.sqlite'),
      );
      try {
        expect(reopened.recording('native-recording')!.status, 'recording');
        expect(
          reopened.recording('native-recording')!.captureComplete,
          isFalse,
        );
      } finally {
        reopened.close();
      }
      coordinator.dispose();
    },
  );

  test(
    'failed durable jobs and pending closed-file recovery require a sharing decision',
    () async {
      final engine = _NativeOutputEngine();
      final model = WorkspaceController(
        applicationDirectory: root,
        recordingEngineFactory: (_) => engine,
        ffmpegExecutable: 'ffmpeg',
        ffprobeExecutable: 'ffprobe',
      );
      models.add(model);
      await model.initialize();
      expect(model.error, isNull);
      model.transfers!.suspend();
      final source = await File(
        p.join(root.path, 'project.bin'),
      ).writeAsBytes([1, 2, 3]);
      final job = model.transferDatabase!.enqueue(
        id: 'unresolved-share',
        providerId: 'explicit-test-workspace',
        direction: TransferDirection.upload,
        localPath: source.path,
        remoteKey: 'shared-files/project.bin',
      );
      final callbacks = desktopCloseCallbacks(model);
      for (final state in [
        TransferStatus.waiting,
        TransferStatus.paused,
        TransferStatus.waitingForProvider,
        TransferStatus.failed,
      ]) {
        model.transferDatabase!.setStatus(job.id, state);
        expect(
          (await callbacks.readState()).hasPendingTransfers,
          isTrue,
          reason: state.name,
        );
      }
      for (final state in [
        TransferStatus.completed,
        TransferStatus.cancelled,
      ]) {
        model.transferDatabase!.setStatus(job.id, state);
        expect(
          (await callbacks.readState()).hasPendingTransfers,
          isFalse,
          reason: state.name,
        );
      }

      // Fault injection: the engine reports a closed source that disappeared.
      // Even before its asynchronous file check finishes, close protection must
      // see serialized media work; no usable recording is fabricated on failure.
      model.database!.beginRecording(
        RecordingRecord(
          id: 'recovering-file',
          workspaceId: model.workspace!.id,
          creatorName: 'Player',
          sourceName: 'Selected game',
          startUtc: DateTime.now().toUtc(),
        ),
      );
      engine.emit(
        EngineEvent('closedFile', {
          'recordingId': 'recovering-file',
          'path': p.join(root.path, 'missing-original.mkv'),
          'sequence': 0,
        }),
      );
      expect(model.preparingMedia, isTrue);
      expect(model.hasPendingSharing, isTrue);
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (model.preparingMedia && DateTime.now().isBefore(deadline)) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(model.preparingMedia, isFalse);
      expect(model.error, contains('could not be found'));
      expect(model.database!.segments('recovering-file'), isEmpty);
      expect(
        model.database!.recordingMediaComplete('recovering-file'),
        isFalse,
      );
      expect((await callbacks.readState()).hasPendingTransfers, isFalse);
      expect(await source.readAsBytes(), [1, 2, 3]);
    },
  );
}

/// Test-only transport state; disposing a client deliberately leaves the
/// independently running native outputs untouched, as the engine contract does.
final class _NativeOutputEngine implements RecordingEngine {
  final _events = StreamController<EngineEvent>.broadcast(sync: true);
  bool recording = false, streaming = false, disposed = false;
  int connectCalls = 0, startCalls = 0, stopCalls = 0;
  @override
  Stream<EngineEvent> get events => _events.stream;
  @override
  bool get supportsStreaming => true;
  @override
  Future<void> connect() async => connectCalls++;
  @override
  Future<List<CaptureSource>> sources({
    bool includeTestCameras = false,
  }) async => [];
  @override
  Future<void> selectSource(
    CaptureSource source, {
    CaptureFormat? format,
    double? fps,
  }) async {}
  @override
  Future<EngineSnapshot> snapshot() async => EngineSnapshot(
    connected: true,
    recording: recording,
    streaming: streaming,
  );
  @override
  Future<void> start(String recordingId) async {
    startCalls++;
    recording = true;
  }

  @override
  Future<void> stop() async {
    stopCalls++;
    recording = false;
  }

  void emit(EngineEvent event) => _events.add(event);
  @override
  Future<void> dispose() async {
    disposed = true;
    await _events.close();
  }
}

final class _NativeBroadcastSession implements BroadcastSession {
  _NativeBroadcastSession(this.engine);
  final _NativeOutputEngine engine;
  int startCalls = 0, stopCalls = 0;
  bool disposed = false;
  @override
  Stream<BroadcastHealth> get changes => const Stream.empty();
  @override
  Future<void> configure(
    BroadcastDestination destination,
    String streamKey,
  ) async {}
  @override
  Future<void> restore(String destinationId) async {}
  @override
  Future<void> start() async {
    startCalls++;
    engine.streaming = true;
  }

  @override
  Future<void> stop() async {
    stopCalls++;
    engine.streaming = false;
  }

  @override
  Future<BroadcastHealth> snapshot() async => BroadcastHealth(
    phase: engine.streaming ? 'live' : 'stopped',
    active: engine.streaming,
  );
  @override
  Future<void> dispose() async => disposed = true;
}

final class _CloseWindow implements DesktopWindowPort {
  bool destroyed = false;
  @override
  Future<void> initialize() async {}
  @override
  Future<void> preventClose(bool value) async {}
  @override
  void listen(void Function() onClose) {}
  @override
  void unlisten() {}
  @override
  Future<void> destroy() async => destroyed = true;
}
