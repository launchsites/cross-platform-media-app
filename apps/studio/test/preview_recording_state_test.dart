import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_core/studio_core.dart';

void main() {
  late Directory root;
  WorkspaceController? model;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('studio-preview-state-');
  });
  tearDown(() async {
    await model?.shutdown();
    model?.dispose();
    await root.delete(recursive: true);
    model = null;
  });
  Future<PreviewStateEngine> open({bool authoritative = false}) async {
    late PreviewStateEngine engine;
    model = WorkspaceController(
      applicationDirectory: root,
      recordingEngineFactory: (_) => engine = authoritative
          ? IdentifiedPreviewStateEngine()
          : PreviewStateEngine(),
      ffmpegExecutable: 'ffmpeg',
      ffprobeExecutable: 'ffprobe',
    );
    await model!.initialize();
    expect(model!.error, isNull);
    await model!.reconnect();
    await model!.selectSource(
      PreviewStateEngine.first,
      selectedFormat: PreviewStateEngine.first.formats.single,
      rate: 30,
    );
    return engine;
  }

  test(
    'late OBS connection restores sources once without starting capture',
    () async {
      final engine = PreviewStateEngine()..failConnect = true;
      model = WorkspaceController(
        applicationDirectory: root,
        recordingEngineFactory: (_) => engine,
        ffmpegExecutable: 'ffmpeg',
        ffprobeExecutable: 'ffprobe',
      );
      await model!.initialize();
      await model!.reconnect();
      expect(model!.phase, CapturePhase.disconnected);
      final attempts = engine.connectAttempts;
      engine.failConnect = false;
      engine.emit(const EngineEvent('Connected', {}));
      engine.emit(const EngineEvent('Connected', {}));
      await Future<void>.delayed(Duration.zero);
      expect(model!.phase, CapturePhase.ready);
      expect(model!.sources, contains(PreviewStateEngine.first));
      engine.emit(const EngineEvent('Connected', {}));
      await Future<void>.delayed(Duration.zero);
      expect(engine.connectAttempts, attempts + 1);
      expect(engine.startRequests, isEmpty);
    },
  );

  test(
    'native typed preview bytes retain their backing buffer without a per-frame copy',
    () async {
      final engine = await open();
      final native = Uint8List.fromList([255, 216, 255, 217]);
      engine.emitPreview(native);
      expect(identical(model!.previewBytes, native), isTrue);
      final fallback = <int>[1, 2, 3, 4];
      engine.emitPreview(fallback);
      expect(model!.previewBytes, isA<Uint8List>());
      expect(model!.previewBytes, fallback);
      fallback[0] = 99;
      expect(
        model!.previewBytes!.first,
        1,
        reason: 'A platform-codec List fallback must become owned typed bytes.',
      );
    },
  );

  test(
    'changing source clears the old preview and ignores frames while native configuration is unresolved',
    () async {
      final engine = await open();
      final old = Uint8List.fromList([1, 2, 3]);
      engine.emitPreview(old);
      expect(model!.previewBytes, same(old));
      final gate = Completer<void>();
      engine.selectionGate = gate;
      final selection = model!.selectSource(
        PreviewStateEngine.second,
        selectedFormat: PreviewStateEngine.second.formats.single,
        rate: 30,
      );
      expect(model!.previewBytes, isNull);
      expect(model!.busy, isTrue);
      await expectLater(
        model!.selectSource(
          PreviewStateEngine.first,
          selectedFormat: PreviewStateEngine.first.formats.single,
          rate: 30,
        ),
        throwsStateError,
      );
      expect(
        model!.busy,
        isTrue,
        reason:
            'A rejected second selection must not unlock the first native operation.',
      );
      await model!.start();
      expect(engine.startRequests, isEmpty);
      expect(model!.database!.recordings(), isEmpty);
      engine.emitPreview(old);
      expect(model!.previewBytes, isNull);
      gate.complete();
      await selection;
      expect(model!.busy, isFalse);
      expect(model!.recorder!.source!.id, PreviewStateEngine.second.id);
      expect(model!.previewBytes, isNull);
      final current = Uint8List.fromList([4, 5, 6]);
      engine.emitPreview(current);
      expect(model!.previewBytes, same(current));
    },
  );

  test(
    'oversized or incorrectly typed preview events never reach the renderer',
    () async {
      final engine = await open();
      final valid = Uint8List.fromList([1, 2]);
      engine.emitPreview(valid);
      engine.emit(EngineEvent('previewFrame', {'bytes': 'not bytes'}));
      expect(model!.previewBytes, same(valid));
      engine.emitPreview(Uint8List(8 * 1024 * 1024 + 1));
      expect(model!.previewBytes, same(valid));
      expect(model!.error, isNull);
    },
  );

  test(
    'an already active native output with unknown identity never creates or binds a fresh recording UUID',
    () async {
      final engine = await open();
      engine.actualRecording = true;
      await model!.start();
      expect(engine.startRequests, isEmpty);
      expect(model!.database!.recordings(), isEmpty);
      expect(model!.activeRecordingId, isNull);
      expect(model!.recording, isTrue);
      expect(
        model!.notice,
        contains('existing recording'),
        reason:
            'The user must be informed that another capture is already active.',
      );
    },
  );

  test(
    'a lost start acknowledgement preserves only the authoritative native recording identity',
    () async {
      final engine = await open(authoritative: true);
      engine.loseStartAcknowledgement = true;
      await model!.start();
      expect(engine.startRequests, hasLength(1));
      final authoritative =
          (engine as RecordingRecoveryEngine).currentRecordingId;
      expect(authoritative, engine.startRequests.single);
      expect(model!.activeRecordingId, authoritative);
      final record = model!.database!.recordings().single;
      expect(record.id, authoritative);
      expect(record.status, 'recording');
      expect(record.captureComplete, isFalse);
      expect(model!.recording, isTrue);
      expect(engine.actualRecording, isTrue);
    },
    skip: Platform.isWindows
        ? 'Host state fixture uses the verified Linux FFmpeg tool paths.'
        : false,
  );
}

/// Test-only state engine. Preview packets and active-output acknowledgements
/// exercise application ownership/state, not hardware capture or image decoding.
class PreviewStateEngine implements RecordingEngine {
  static const first = CaptureSource(
    id: 'first',
    name: 'Test window',
    kind: SourceKind.window,
    formats: [
      CaptureFormat(index: 0, width: 1280, height: 720, frameRates: [30]),
    ],
  );
  static const second = CaptureSource(
    id: 'second',
    name: 'Test capture card',
    kind: SourceKind.captureCard,
    formats: [
      CaptureFormat(index: 0, width: 1920, height: 1080, frameRates: [30]),
    ],
  );
  final _events = StreamController<EngineEvent>.broadcast(sync: true);
  final startRequests = <String>[];
  Completer<void>? selectionGate;
  bool failConnect = false;
  int connectAttempts = 0;
  bool connected = false,
      actualRecording = false,
      loseStartAcknowledgement = false;
  String? nativeIdentity;
  @override
  Stream<EngineEvent> get events => _events.stream;
  @override
  bool get supportsStreaming => false;
  @override
  Future<void> connect() async {
    connectAttempts++;
    if (failConnect) throw TimeoutException("OBS is starting");
    connected = true;
  }

  @override
  Future<List<CaptureSource>> sources({
    bool includeTestCameras = false,
  }) async => [first, second];
  @override
  Future<void> selectSource(
    CaptureSource source, {
    CaptureFormat? format,
    double? fps,
  }) async {
    await selectionGate?.future;
  }

  @override
  Future<EngineSnapshot> snapshot() async =>
      EngineSnapshot(connected: connected, recording: actualRecording);
  @override
  Future<void> start(String recordingId) async {
    startRequests.add(recordingId);
    nativeIdentity = recordingId;
    actualRecording = true;
    if (loseStartAcknowledgement) {
      throw StateError('Native start acknowledgement was interrupted.');
    }
  }

  @override
  Future<void> stop() async {
    actualRecording = false;
  }

  void emitPreview(List<int> bytes) =>
      emit(EngineEvent('previewFrame', {'bytes': bytes}));
  void emit(EngineEvent event) => _events.add(event);
  @override
  Future<void> dispose() async {
    await _events.close();
  }
}

final class IdentifiedPreviewStateEngine extends PreviewStateEngine
    implements RecordingRecoveryEngine {
  @override
  String? get currentRecordingId => actualRecording ? nativeIdentity : null;
}
