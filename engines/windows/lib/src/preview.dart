import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';
import 'obs_client.dart';
import 'sources.dart';

/// A real, deliberately low-cadence source preview. Active outputs use a smaller
/// image at most once every two seconds to bound GPU readback/PNG overhead.
/// Single-flight requests never queue a backlog or mutate capture outputs.
class ObsSourcePreview {
  final ObsClient client;
  final String sourceName;
  final void Function(Object error) onError;
  final _frames = StreamController<Uint8List>.broadcast();
  final Stopwatch _clock = Stopwatch()..start();
  Timer? _timer;
  int _lastCapture = -2000;
  int _generation = 0;
  bool _busy = false, _disposed = false;
  ObsSourcePreview(
    this.client, {
    this.sourceName = ObsSourceManager.sceneName,
    required this.onError,
  });
  Stream<Uint8List> get frames => _frames.stream;
  Future<Uint8List?> capture() async {
    if (_busy ||
        _disposed ||
        !client.connected ||
        _clock.elapsedMilliseconds - _lastCapture < 1000)
      return null;
    _busy = true;
    final generation = _generation;
    try {
      final state = await client.refreshState();
      if (_disposed || generation != _generation) return null;
      final active = state.recording || state.streaming;
      if (_clock.elapsedMilliseconds - _lastCapture < (active ? 2000 : 1000))
        return null;
      _lastCapture = _clock.elapsedMilliseconds;
      final response = await client.request('GetSourceScreenshot', {
        'sourceName': sourceName,
        'imageFormat': 'png',
        'imageWidth': active ? 640 : 960,
        'imageHeight': active ? 360 : 540,
      });
      if (_disposed || generation != _generation) return null;
      final data = response['imageData'] as String;
      const prefix = 'data:image/png;base64,';
      if (!data.startsWith(prefix) || data.length > 12 * 1024 * 1024)
        throw const FormatException('Invalid preview image.');
      return base64Decode(data.substring(prefix.length));
    } finally {
      _busy = false;
    }
  }

  /// Invalidate old screenshots before and after a source probe/selection.
  /// Does not stop capture, change sources, or cancel the OBS output. Pending
  /// responses remain transport-owned but cannot become visible preview frames.
  void discardPendingFrames() {
    _generation++;
    _lastCapture = -2000;
  }

  void start() {
    if (_disposed) throw StateError('Preview is disposed.');
    _timer ??= Timer.periodic(const Duration(seconds: 1), (_) async {
      final generation = _generation;
      try {
        final frame = await capture();
        if (frame != null && !_disposed && generation == _generation)
          _frames.add(frame);
      } catch (error) {
        if (!_disposed && generation == _generation) onError(error);
      }
    });
  }

  void stop() {
    discardPendingFrames();
    _timer?.cancel();
    _timer = null;
  }

  Future<void> dispose() async {
    _disposed = true;
    stop();
    await _frames.close();
  }
}
