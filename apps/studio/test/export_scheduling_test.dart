import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_core/studio_core.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_media/studio_media.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';

import 'fixture_media_tools.dart';

/// Delay the real idle export-recovery directory enumeration, without changing
/// production cancellation or introducing an alternate export implementation.
final class _RecoveryGate extends IOOverrides {
  final entered = Completer<void>();
  final release = Completer<void>();
  @override
  Directory createDirectory(String path) {
    final directory = super.createDirectory(path);
    return p.basename(path) == 'editing-recovery'
        ? _GatedDirectory(directory, this)
        : directory;
  }
}

final class _GatedDirectory implements Directory {
  _GatedDirectory(this.delegate, this.gate);
  final Directory delegate;
  final _RecoveryGate gate;
  @override
  String get path => delegate.path;
  @override
  Future<Directory> create({bool recursive = false}) =>
      delegate.create(recursive: recursive);
  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) async* {
    if (!gate.entered.isCompleted) gate.entered.complete();
    await gate.release.future;
    yield* delegate.list(recursive: recursive, followLinks: followLinks);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw StateError(
    'Unexpected recovery directory operation: ${invocation.memberName}',
  );
}

final class _CaptureEngine extends UnsupportedRecordingEngine {
  static const source = CaptureSource(
    id: 'synthetic',
    name: 'Synthetic scheduling adapter',
    kind: SourceKind.captureCard,
    formats: [
      CaptureFormat(index: 0, width: 64, height: 64, frameRates: [30]),
    ],
  );
  bool connected = false, recording = false;
  int starts = 0;
  Completer<void>? selection;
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
  }) async {
    await selection?.future;
  }

  @override
  Future<EngineSnapshot> snapshot() async =>
      EngineSnapshot(connected: connected, recording: recording);
  @override
  Future<void> start(String id) async {
    starts++;
    recording = true;
  }

  @override
  Future<void> stop() async {
    recording = false;
  }

  @override
  Future<void> dispose() async {
    recording = false;
  }
}

final class _Harness {
  _Harness(this.root, this.app, this.engine, this.gate);
  final Directory root;
  final WorkspaceController app;
  final _CaptureEngine engine;
  final _RecoveryGate gate;
  final pending = <Future<Object?>>[];
  Future<Object?> track<T>(Future<T> work) {
    final result = work.then<Object?>(
      (_) => null,
      onError: (Object error) => error,
    );
    pending.add(result);
    return result;
  }
}

Future<void> _withApp(Future<void> Function(_Harness) check) async {
  final root = await Directory.systemTemp.createTemp('export-reservation-');
  final gate = _RecoveryGate();
  final engine = _CaptureEngine();
  WorkspaceController? app;
  _Harness? harness;
  try {
    await IOOverrides.runWithIOOverrides(() async {
      app = WorkspaceController(
        ffmpegExecutable: fixtureMediaTool('ffmpeg'),
        ffprobeExecutable: fixtureMediaTool('ffprobe'),
        applicationDirectory: root,
        recordingEngineFactory: (_) => engine,
      );
      final model = app!;
      await model.initialize();
      expect(model.error, isNull);
      await gate.entered.future.timeout(const Duration(seconds: 5));
      await model.reconnect();
      await model.selectSource(
        _CaptureEngine.source,
        selectedFormat: _CaptureEngine.source.formats.single,
        rate: 30,
      );
      model.database!.writeSetting('pendingExport', {
        'state': 'historical-untouched',
      });
      harness = _Harness(root, model, engine, gate);
      await check(harness!);
    }, gate);
  } finally {
    if (!gate.release.isCompleted) gate.release.complete();
    if (engine.selection?.isCompleted == false) engine.selection!.complete();
    await Future.wait(harness?.pending ?? <Future<Object?>>[]);
    await app?.shutdown();
    app?.dispose();
    await root.delete(recursive: true);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'export reserves before recovery; second export rejects and cancellation/shutdown drain without creating an editing plan',
    () => _withApp((h) async {
      final first = h.track(
        h.app.prepareSelectionForEditing({
          'recording-one',
        }, p.join(h.root.path, 'out')),
      );
      expect(
        h.app.exportPhase,
        isNotNull,
        reason:
            'The reservation must precede the first asynchronous recovery wait.',
      );
      final second = h.track(
        h.app.prepareSelectionForEditing({
          'recording-two',
        }, p.join(h.root.path, 'other')),
      );
      expect(
        await second.timeout(const Duration(seconds: 1)),
        isA<StateError>(),
      );
      var cancelled = false, closed = false;
      final cancel = h.app.cancelExport().then((_) {
        cancelled = true;
      });
      final shutdown = h.app.shutdown().then((_) {
        closed = true;
      });
      await Future<void>.delayed(Duration.zero);
      expect(
        cancelled,
        isFalse,
        reason: 'Cancellation must wait for its reserved operation to release.',
      );
      expect(closed, isFalse);
      h.gate.release.complete();
      expect(await first, isA<MediaCancelled>());
      await cancel;
      await shutdown;
      final reopened = StudioDatabase.open(
        p.join(h.root.path, 'metadata.sqlite'),
      );
      try {
        expect(reopened.readSetting('editingRequests'), isNull);
        expect(reopened.readSetting('pendingExport'), {
          'state': 'historical-untouched',
        });
      } finally {
        reopened.close();
      }
      expect(h.app.exportPhase, isNull);
      expect(h.engine.starts, 0);
    }),
  );

  test(
    'export waiting for recovery prevents capture from entering start',
    () => _withApp((h) async {
      final export = h.track(
        h.app.prepareSelectionForEditing({
          'recording-one',
        }, p.join(h.root.path, 'out')),
      );
      final start = h.track(h.app.start());
      await Future<void>.delayed(Duration.zero);
      expect(
        h.app.busy,
        isFalse,
        reason:
            'Capture must not acquire its start slot while export recovery is pending.',
      );
      expect(h.engine.starts, 0);
      final cancel = h.app.cancelExport();
      h.gate.release.complete();
      expect(await export, isA<MediaCancelled>());
      await cancel;
      expect(await start, isNull);
    }),
  );

  test(
    'capture already starting prevents export before its recovery await',
    () => _withApp((h) async {
      final start = h.track(h.app.start());
      expect(h.app.busy, isTrue);
      final export = h.track(
        h.app.prepareSelectionForEditing({
          'recording-one',
        }, p.join(h.root.path, 'out')),
      );
      expect(
        await export.timeout(const Duration(seconds: 1)),
        isA<StateError>(),
      );
      expect(h.app.exportPhase, isNull);
      expect(h.app.database!.readSetting('editingRequests'), isNull);
      h.gate.release.complete();
      expect(await start, isNull);
      expect(h.engine.starts, 1);
      expect(h.app.recording, isTrue);
      await h.app.stop();
    }),
  );

  test(
    'pending source setup prevents export and failed plan validation releases its reservation',
    () => _withApp((h) async {
      h.gate.release.complete();
      h.engine.selection = Completer<void>();
      final selection = h.track(h.app.selectSource(_CaptureEngine.source));
      expect(h.app.busy, isTrue);
      final blocked = h.track(
        h.app.prepareSelectionForEditing({
          'recording-one',
        }, p.join(h.root.path, 'out')),
      );
      expect(
        await blocked.timeout(const Duration(seconds: 1)),
        isA<StateError>(),
      );
      h.engine.selection!.complete();
      await selection;
      expect(
        await h.track(
          h.app.prepareSelectionForEditing({
            'invalid/id',
          }, p.join(h.root.path, 'out')),
        ),
        isA<ArgumentError>(),
      );
      expect(h.app.exportPhase, isNull);
      expect(h.app.database!.readSetting('editingRequests'), isNull);
      expect(h.app.database!.readSetting('pendingExport'), {
        'state': 'historical-untouched',
      });
      await h.app.cancelExport();
    }),
  );
}
