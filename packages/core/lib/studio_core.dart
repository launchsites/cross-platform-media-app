library;

export 'src/media_metadata.dart';
export 'src/network_clock.dart';
export 'src/diagnostic_redaction.dart';

import 'dart:async';
import 'package:timezone/timezone.dart' as tz;

enum CapturePhase {
  disconnected,
  ready,
  starting,
  recording,
  stopping,
  interrupted,
  failed,
}

enum SourceKind { game, window, display, captureCard, testCamera }

class CaptureFormat {
  final int index, width, height;
  final String? stableId;
  final List<double> frameRates;
  const CaptureFormat({
    required this.index,
    required this.width,
    required this.height,
    required this.frameRates,
    this.stableId,
  });
  String get label => '$width × $height';
}

class CaptureSource {
  final String id, name;
  final SourceKind kind;
  final List<CaptureFormat> formats;
  const CaptureSource({
    required this.id,
    required this.name,
    required this.kind,
    this.formats = const [],
  });
}

class EngineSnapshot {
  final bool connected, recording, streaming;
  final Duration duration;
  const EngineSnapshot({
    this.connected = false,
    this.recording = false,
    this.streaming = false,
    this.duration = Duration.zero,
  });
}

class EngineEvent {
  final String type;
  final Map<String, dynamic> data;
  const EngineEvent(this.type, [this.data = const {}]);
}

/// Optional recovery capability. Only a native engine journal or another
/// authoritative engine-owned identity may supply this UUID. Null means unknown;
/// callers must not infer identity from database rows, source names or timestamps.
abstract interface class RecordingRecoveryEngine {
  String? get currentRecordingId;
}

abstract interface class RecordingEngine {
  Stream<EngineEvent> get events;
  bool get supportsStreaming;
  Future<void> connect();
  Future<List<CaptureSource>> sources({bool includeTestCameras = false});
  Future<void> selectSource(
    CaptureSource source, {
    CaptureFormat? format,
    double? fps,
  });
  Future<EngineSnapshot> snapshot();
  Future<void> start(String recordingId);
  Future<void> stop();
  Future<void> dispose();
}

/// Serializes commands and uses engine acknowledgements; elapsed UI time is not
/// capture timing. Recovery queries the engine rather than replaying mutations.
class RecordingController {
  final RecordingEngine engine;
  CapturePhase phase = CapturePhase.disconnected;
  EngineSnapshot state = const EngineSnapshot();
  CaptureSource? source;
  Object? lastError;
  bool _busy = false;
  final _changes = StreamController<CapturePhase>.broadcast();
  Stream<CapturePhase> get changes => _changes.stream;
  RecordingController(this.engine);
  void _set(CapturePhase next) {
    phase = next;
    _changes.add(next);
  }

  Future<void> recover() async {
    if (_busy) throw StateError('A recording command is already in progress.');
    _busy = true;
    try {
      await engine.connect();
      state = await engine.snapshot();
      _set(state.recording ? CapturePhase.recording : CapturePhase.ready);
      lastError = null;
    } catch (e) {
      lastError = e;
      _set(CapturePhase.disconnected);
      rethrow;
    } finally {
      _busy = false;
    }
  }

  Future<void> select(
    CaptureSource selected, {
    CaptureFormat? format,
    double? fps,
  }) async {
    if (_busy || phase != CapturePhase.ready)
      throw StateError(
        'Finish the current recording before changing its source.',
      );
    _busy = true;
    try {
      await engine.selectSource(selected, format: format, fps: fps);
      source = selected;
      lastError = null;
    } finally {
      _busy = false;
    }
  }

  Future<void> start(String id) async {
    if (_busy || phase != CapturePhase.ready || source == null) {
      throw StateError('Choose an available video source before recording.');
    }
    _busy = true;
    _set(CapturePhase.starting);
    var recoveredExisting = false;
    try {
      // Avoid duplicate commands after an ambiguous result or recovered engine.
      state = await engine.snapshot();
      if (state.recording) {
        recoveredExisting = true;
        throw StateError(
          'An existing recording is already active. It was recovered; no new recording was started.',
        );
      }
      await engine.start(id);
      state = await engine.snapshot();
      if (!state.recording)
        throw StateError('The recording engine did not start.');
      _set(CapturePhase.recording);
    } catch (e) {
      lastError = e;
      _set(
        recoveredExisting ? CapturePhase.recording : CapturePhase.interrupted,
      );
      rethrow;
    } finally {
      _busy = false;
    }
  }

  Future<void> stop() async {
    if (_busy ||
        !{CapturePhase.recording, CapturePhase.interrupted}.contains(phase)) {
      throw StateError('No active recording is ready to stop.');
    }
    _busy = true;
    _set(CapturePhase.stopping);
    try {
      state = await engine.snapshot();
      if (state.recording) await engine.stop();
      state = await engine.snapshot();
      if (state.recording) throw StateError('The engine is still recording.');
      _set(CapturePhase.ready);
    } catch (e) {
      lastError = e;
      _set(CapturePhase.interrupted);
      rethrow;
    } finally {
      _busy = false;
    }
  }

  Future<void> dispose() async {
    await engine.dispose();
    await _changes.close();
  }
}

/// Uses the recording start date, even for a recording spanning midnight.
String workspaceDate(DateTime startUtc, tz.Location location) {
  final local = tz.TZDateTime.from(startUtc.toUtc(), location);
  return '${local.year.toString().padLeft(4, '0')}-${local.month.toString().padLeft(2, '0')}-${local.day.toString().padLeft(2, '0')}';
}

class AlignmentEstimate {
  final Duration offset, uncertainty;
  final String basis;
  const AlignmentEstimate({
    required this.offset,
    required this.uncertainty,
    required this.basis,
  });
  bool get frameAccurate => false; // UTC-only estimates never establish this.
  static AlignmentEstimate fromClocks({
    required DateTime originUtc,
    required DateTime captureUtc,
    required Duration uncertainty,
    Duration manualAdjustment = Duration.zero,
  }) {
    if (uncertainty.isNegative)
      throw ArgumentError('Uncertainty cannot be negative.');
    return AlignmentEstimate(
      offset: captureUtc.difference(originUtc) + manualAdjustment,
      uncertainty: uncertainty,
      basis: manualAdjustment == Duration.zero
          ? 'system-clock estimate'
          : 'manual adjustment',
    );
  }
}

class CaptureAudioInput {
  final String id, name;
  final bool external;
  const CaptureAudioInput({
    required this.id,
    required this.name,
    required this.external,
  });
}

abstract interface class AudioInputEngine {
  Future<List<CaptureAudioInput>> audioInputs();
  Future<void> selectAudioInput(CaptureAudioInput input);
}
