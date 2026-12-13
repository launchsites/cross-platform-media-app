import 'dart:async';
import 'obs_client.dart';
import 'secure_store.dart';
import 'overlays.dart';

enum ObsStreamPlatform { youtube, twitch, custom }

enum ObsStreamPhase {
  disconnected,
  idle,
  connecting,
  live,
  reconnecting,
  stopping,
  failed,
}

class ObsStreamDestination {
  final String id;
  final String displayName;
  final ObsStreamPlatform platform;
  final Uri endpoint;
  ObsStreamDestination({
    required this.id,
    required this.displayName,
    required this.platform,
    required this.endpoint,
  }) {
    if (!RegExp(r'^[a-zA-Z0-9_-]{1,64}$').hasMatch(id) ||
        displayName.trim().isEmpty ||
        !{'rtmp', 'rtmps'}.contains(endpoint.scheme) ||
        endpoint.host.isEmpty ||
        endpoint.userInfo.isNotEmpty ||
        endpoint.hasFragment) {
      throw ArgumentError('A valid RTMP/RTMPS destination is required.');
    }
  }
  Map<String, dynamic> toJson() => {
    'id': id,
    'displayName': displayName,
    'platform': platform.name,
    'endpoint': endpoint.toString(),
  };
  factory ObsStreamDestination.fromJson(Map<String, dynamic> json) =>
      ObsStreamDestination(
        id: json['id'] as String,
        displayName: json['displayName'] as String,
        platform: ObsStreamPlatform.values.byName(json['platform'] as String),
        endpoint: Uri.parse(json['endpoint'] as String),
      );
}

class ObsStreamHealth {
  final ObsStreamPhase phase;
  final Duration duration;
  final int bytes;
  final double bytesPerSecond;
  final double congestion;
  final int skippedFrames;
  final int totalFrames;
  final int restartAttempts;
  const ObsStreamHealth({
    required this.phase,
    required this.duration,
    required this.bytes,
    required this.bytesPerSecond,
    required this.congestion,
    required this.skippedFrames,
    required this.totalFrames,
    required this.restartAttempts,
  });
  bool get congested => congestion >= 0.2;
  Map<String, dynamic> toJson() => {
    'phase': phase.name,
    'durationMilliseconds': duration.inMilliseconds,
    'bytes': bytes,
    'bytesPerSecond': bytesPerSecond,
    'congestion': congestion,
    'skippedFrames': skippedFrames,
    'totalFrames': totalFrames,
    'restartAttempts': restartAttempts,
  };
}

/// Official RTMP ingest through OBS. No OAuth, title mutation or service
/// eligibility claims are made. Built-in OBS reconnect runs first; up to three
/// extra restart attempts follow a completely stopped output, never recording.
class ObsStreamingController {
  final ObsClient client;
  final EngineSecretStore secrets;
  final void Function(Object error) onError;
  final int maxRestartAttempts;
  final Duration pollInterval;
  final Duration startupGrace;
  final ObsOverlayManager? composition;
  final _health = StreamController<ObsStreamHealth>.broadcast();
  final Stopwatch _clock = Stopwatch()..start();
  Timer? _pollTimer;
  StreamSubscription<ObsEvent>? _subscription;
  ObsStreamDestination? destination;
  ObsStreamHealth? health;
  bool _desired = false;
  bool _explicitStop = false;
  bool _busy = false;
  bool _disposed = false;
  int _restarts = 0;
  int? _restartAt;
  int? _lastBytes;
  int? _lastAt;
  double _speed = 0;
  ObsStreamPhase _phase = ObsStreamPhase.idle;
  ObsStreamingController(
    this.client, {
    required this.secrets,
    required this.onError,
    this.maxRestartAttempts = 3,
    this.pollInterval = const Duration(seconds: 1),
    this.startupGrace = const Duration(seconds: 15),
    this.composition,
  }) {
    if (maxRestartAttempts < 0 ||
        maxRestartAttempts > 5 ||
        pollInterval < const Duration(milliseconds: 500) ||
        startupGrace < const Duration(milliseconds: 500)) {
      throw ArgumentError('Invalid streaming recovery limits.');
    }
  }
  Stream<ObsStreamHealth> get states => _health.stream;
  bool get wantsStreaming => _desired;

  Future<void> configure({
    required ObsStreamDestination destination,
    required String streamKey,
  }) async {
    if (streamKey.trim().isEmpty ||
        streamKey.length > 8192 ||
        streamKey.contains('\u0000')) {
      throw ArgumentError('Enter a valid stream key.');
    }
    await client.connect();
    if ((await client.refreshState()).streaming)
      throw const ObsException(
        'Stop streaming before changing its destination.',
      );
    await secrets.write('stream-${destination.id}', {
      'schemaVersion': 1,
      'destination': destination.toJson(),
      'key': streamKey,
    });
    await client.configureRtmp(destination.endpoint, streamKey);
    this.destination = destination;
  }

  Future<ObsStreamDestination?> restore(String id) async {
    final saved = await secrets.read('stream-$id');
    if (saved == null) return null;
    if (saved['schemaVersion'] != 1)
      throw const FormatException('Unknown streaming credential format.');
    final target = ObsStreamDestination.fromJson(
      saved['destination'] as Map<String, dynamic>,
    );
    if (target.id != id)
      throw const FormatException('Streaming destination identity mismatch.');
    await client.connect();
    if (!(await client.refreshState()).streaming) {
      await client.configureRtmp(target.endpoint, saved['key'] as String);
    }
    destination = target;
    return target;
  }

  Future<void> forget(String id) => secrets.remove('stream-$id');

  Future<void> monitor() async {
    if (_disposed) throw StateError('Streaming controller is disposed.');
    _subscription ??= client.events.listen((event) {
      if (event.type == 'StreamStateChanged') {
        final state = event.data['outputState'];
        if (state == 'OBS_WEBSOCKET_OUTPUT_STARTING')
          _phase = ObsStreamPhase.connecting;
        if (state == 'OBS_WEBSOCKET_OUTPUT_STOPPING')
          _phase = ObsStreamPhase.stopping;
      }
    });
    _pollTimer ??= Timer.periodic(pollInterval, (_) {
      unawaited(_poll());
    });
    await _poll();
  }

  Future<void> start() async {
    if (destination == null)
      throw const ObsException('Choose a streaming destination first.');
    await client.connect();
    await composition?.beforeStreamStart();
    _desired = true;
    _explicitStop = false;
    _restarts = 0;
    _restartAt = null;
    _phase = ObsStreamPhase.connecting;
    try {
      await client.startStreaming();
      await composition?.afterStreamStart();
      await monitor();
    } catch (_) {
      _desired = false;
      _explicitStop = true;
      // A failed native view must never silently become a shared-canvas stream.
      // Stop only the stream; a dispatch race is also caught by _poll's intent.
      try {
        await client.stopStreaming();
        await monitor();
      } catch (e) {
        onError(e);
      }
      rethrow;
    }
  }

  Future<void> stop() async {
    // Change intent before awaiting any network call, so no scheduled retry wins.
    _desired = false;
    _explicitStop = true;
    _restartAt = null;
    _phase = ObsStreamPhase.stopping;
    await client.stopStreaming();
    await _poll();
  }

  Future<void> _poll() async {
    if (_busy || _disposed) return;
    _busy = true;
    try {
      if (!client.connected) {
        _emit(ObsStreamPhase.disconnected, const {});
        return;
      }
      final data = await client.request('GetStreamStatus');
      final active = data['outputActive'] == true;
      final reconnecting = data['outputReconnecting'] == true;
      if (_explicitStop && active) {
        await client.stopStreaming();
        _phase = ObsStreamPhase.stopping;
      } else if (reconnecting) {
        _phase = ObsStreamPhase.reconnecting;
        _restartAt = null;
      } else if (active) {
        _phase = ObsStreamPhase.live;
        _restartAt = null;
      } else if (_desired) {
        if (_phase == ObsStreamPhase.connecting && _restartAt == null) {
          // StartStream acknowledges dispatch before the output actually starts.
          _restartAt = _clock.elapsedMilliseconds + startupGrace.inMilliseconds;
        } else {
          _restartAt ??= _clock.elapsedMilliseconds + 5000 * (1 << _restarts);
        }
        if (_clock.elapsedMilliseconds >= _restartAt!) {
          if (_restarts >= maxRestartAttempts) {
            _desired = false;
            _phase = ObsStreamPhase.failed;
            onError(
              const ObsException(
                'The livestream could not reconnect. Your local recording is still running. Check your destination and connection.',
              ),
            );
          } else {
            _restarts++;
            _phase = ObsStreamPhase.connecting;
            _restartAt =
                _clock.elapsedMilliseconds + startupGrace.inMilliseconds;
            try {
              await composition?.beforeStreamStart();
              await client.startStreaming();
              await composition?.afterStreamStart();
            } catch (error) {
              _desired = false;
              _explicitStop = true;
              _phase = ObsStreamPhase.failed;
              await client.stopStreaming();
              onError(error);
            }
          }
        }
      } else {
        _phase = ObsStreamPhase.idle;
      }
      _emit(_phase, data);
    } catch (error) {
      onError(error);
    } finally {
      _busy = false;
    }
  }

  void _emit(ObsStreamPhase phase, Map<String, dynamic> data) {
    if (_disposed) return;
    final bytes = (data['outputBytes'] as num?)?.toInt() ?? 0;
    final now = _clock.elapsedMilliseconds;
    if (_lastAt != null &&
        now > _lastAt! &&
        _lastBytes != null &&
        bytes >= _lastBytes!) {
      final sample = (bytes - _lastBytes!) * 1000 / (now - _lastAt!);
      _speed = _speed == 0 ? sample : 0.25 * sample + 0.75 * _speed;
    }
    if (!{ObsStreamPhase.live, ObsStreamPhase.reconnecting}.contains(phase))
      _speed = 0;
    _lastAt = now;
    _lastBytes = bytes;
    health = ObsStreamHealth(
      phase: phase,
      duration: Duration(
        milliseconds: (data['outputDuration'] as num?)?.toInt() ?? 0,
      ),
      bytes: bytes,
      bytesPerSecond: _speed,
      congestion: ((data['outputCongestion'] as num?)?.toDouble() ?? 0).clamp(
        0,
        1,
      ),
      skippedFrames: (data['outputSkippedFrames'] as num?)?.toInt() ?? 0,
      totalFrames: (data['outputTotalFrames'] as num?)?.toInt() ?? 0,
      restartAttempts: _restarts,
    );
    _health.add(health!);
  }

  /// Disconnecting the UI never stops the engine or a user-started livestream.
  Future<void> dispose() async {
    _disposed = true;
    _pollTimer?.cancel();
    await _subscription?.cancel();
    await _health.close();
  }
}
