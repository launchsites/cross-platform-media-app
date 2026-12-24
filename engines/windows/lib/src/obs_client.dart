import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

/// Authentication specified by obs-websocket v5 protocol, not HTTP Basic auth.
String obsAuthentication(String password, String salt, String challenge) {
  final secret = base64.encode(
    sha256.convert(utf8.encode('$password$salt')).bytes,
  );
  return base64.encode(sha256.convert(utf8.encode('$secret$challenge')).bytes);
}

class ObsException implements Exception {
  final String message;
  final int? code;
  const ObsException(this.message, [this.code]);
  // Do not include request payloads, which can contain stream credentials.
  @override
  String toString() =>
      'ObsException: $message${code == null ? '' : ' ($code)'}';
}

class ObsEvent {
  final String type;
  final Map<String, dynamic> data;
  const ObsEvent(this.type, this.data);
}

class ObsCapabilities {
  final String obsVersion;
  final String websocketVersion;
  final Set<String> requests;
  ObsCapabilities.fromJson(Map<String, dynamic> json)
    : obsVersion = json['obsVersion'] as String,
      websocketVersion = json['obsWebSocketVersion'] as String,
      requests = Set.unmodifiable(
        (json['availableRequests'] as List).cast<String>(),
      );
}

class ObsOutputState {
  final bool recording;
  final bool streaming;
  final bool paused;
  final int recordingMilliseconds;
  final DateTime? recordingSampleUtc;
  final int recordingBytes;
  final double streamCongestion;
  const ObsOutputState({
    required this.recording,
    required this.streaming,
    required this.paused,
    required this.recordingMilliseconds,
    this.recordingSampleUtc,
    required this.recordingBytes,
    required this.streamCongestion,
  });
}

/// An authenticated connection to the managed engine on literal loopback only.
///
/// Connections recover by querying actual output state. Mutations are NEVER
/// replayed after a lost response: they may already have reached OBS.
class ObsClient {
  final Uri endpoint;
  String _password;
  Future<ObsClient> Function()? reconnectFactory;
  final String? expectedObsVersion;
  final Duration requestTimeout;
  final Duration initialConnectionTimeout;
  final bool autoReconnect;
  final _events = StreamController<ObsEvent>.broadcast();
  final Map<String, Completer<Map<String, dynamic>>> _pending = {};
  WebSocket? _socket;
  Future<void>? _connecting;
  Completer<void>? _identified;
  Timer? _reconnectTimer;
  ObsCapabilities? capabilities;
  ObsOutputState? state;
  bool _disposed = false;
  bool _everConnected = false;
  bool _reconnectSuspended = false;
  bool _ready = false;
  int _requestNumber = 0;
  int _failures = 0;

  ObsClient({
    required this.endpoint,
    required String password,
    this.requestTimeout = const Duration(seconds: 10),
    this.autoReconnect = true,
    this.expectedObsVersion,
    this.initialConnectionTimeout = Duration.zero,
  }) : _password = password {
    if (endpoint.scheme != 'ws' ||
        !{'127.0.0.1', '::1', '[::1]'}.contains(endpoint.host) ||
        endpoint.userInfo.isNotEmpty ||
        password.isEmpty) {
      throw ArgumentError(
        'An authenticated literal-loopback OBS endpoint is required.',
      );
    }
    if (initialConnectionTimeout.isNegative ||
        initialConnectionTimeout > const Duration(minutes: 1)) {
      throw ArgumentError('Invalid managed engine startup timeout.');
    }
  }

  Stream<ObsEvent> get events => _events.stream;
  bool get connected => _ready;

  Future<void> connect() {
    if (_disposed) return Future.error(StateError('OBS client is disposed.'));
    if (_ready) return Future.value();
    return _connecting ??= _connect().whenComplete(() => _connecting = null);
  }

  Future<void> _connect() async {
    _reconnectTimer?.cancel();
    final identified = Completer<void>();
    _identified = identified;
    try {
      if (_everConnected && reconnectFactory != null) {
        final replacement = await reconnectFactory!();
        if (replacement.endpoint != endpoint) {
          await replacement.dispose();
          throw const ObsException(
            'The managed engine local endpoint changed. Reopen the application to recover it safely.',
          );
        }
        _password = replacement._password;
        await replacement.dispose();
        if (_disposed) return;
      }
      final socket = await _openSocket();
      if (_disposed) {
        await socket.close();
        return;
      }
      _socket = socket;
      socket.pingInterval = const Duration(seconds: 10);
      socket.listen(
        (message) => _receive(socket, message),
        onError: (Object _) => _lost(socket),
        onDone: () => _lost(socket),
      );
      await identified.future.timeout(requestTimeout);
      final version = await _request(
        'GetVersion',
        const {},
        skipCapability: true,
      );
      capabilities = ObsCapabilities.fromJson(version);
      if (expectedObsVersion != null &&
          capabilities!.obsVersion != expectedObsVersion) {
        throw const ObsException(
          'The managed recording engine version changed. Set up recording again to use the tested engine version.',
        );
      }
      for (final required in ['GetRecordStatus', 'GetStreamStatus']) {
        if (!capabilities!.requests.contains(required)) {
          throw ObsException(
            'The recording engine lacks required capabilities.',
          );
        }
      }
      await refreshState();
      _ready = true;
      _everConnected = true;
      _reconnectSuspended = false;
      _failures = 0;
      _events.add(const ObsEvent('Connected', {}));
    } catch (_) {
      final socket = _socket;
      if (socket != null) {
        _lost(socket);
        await socket.close();
      } else {
        _scheduleReconnect();
      }
      rethrow;
    } finally {
      if (identical(_identified, identified)) _identified = null;
    }
  }

  Future<WebSocket> _openSocket() async {
    final startup = Stopwatch()..start();
    while (true) {
      if (_disposed) throw StateError('OBS client is disposed.');
      try {
        return await WebSocket.connect(
          endpoint.toString(),
          protocols: ['obswebsocket.json'],
        ).timeout(requestTimeout);
      } on SocketException {
        // A newly launched native process has not bound its local server yet.
        // Only retry a refused/unavailable socket, never auth/protocol failures
        // or recording/streaming mutations with an ambiguous acknowledgement.
        if (startup.elapsed >= initialConnectionTimeout) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    }
  }

  void _receive(WebSocket socket, dynamic message) {
    if (!identical(_socket, socket) || _disposed) return;
    try {
      final frame = jsonDecode(message as String) as Map<String, dynamic>;
      final data = frame['d'] as Map<String, dynamic>;
      switch (frame['op']) {
        case 0:
          if ((data['rpcVersion'] as num).toInt() < 1) {
            throw const ObsException('Unsupported OBS WebSocket protocol.');
          }
          final auth = data['authentication'] as Map<String, dynamic>?;
          if (auth == null) {
            throw const ObsException(
              'OBS authentication is disabled. Recording is blocked.',
            );
          }
          socket.add(
            jsonEncode({
              'op': 1,
              'd': {
                'rpcVersion': 1,
                'authentication': obsAuthentication(
                  _password,
                  auth['salt'] as String,
                  auth['challenge'] as String,
                ),
                // All low-volume events plus input volume meters.
                'eventSubscriptions': 2047 | (1 << 16),
              },
            }),
          );
        case 2:
          if (data['negotiatedRpcVersion'] != 1) {
            throw const ObsException(
              'OBS did not negotiate supported RPC version 1.',
            );
          }
          if (!(_identified?.isCompleted ?? true)) _identified!.complete();
        case 5:
          _events.add(
            ObsEvent(
              data['eventType'] as String,
              (data['eventData'] as Map<String, dynamic>?) ?? const {},
            ),
          );
        case 7:
          final pending = _pending.remove(data['requestId']);
          if (pending == null) return;
          final status = data['requestStatus'] as Map<String, dynamic>;
          if (status['result'] == true) {
            pending.complete(
              (data['responseData'] as Map<String, dynamic>?) ?? {},
            );
          } else {
            // OBS comments may echo user input. Expose code and method only.
            pending.completeError(
              ObsException(
                'OBS rejected ${data['requestType']}.',
                (status['code'] as num?)?.toInt(),
              ),
            );
          }
      }
    } catch (error) {
      if (!(_identified?.isCompleted ?? true)) {
        _identified!.completeError(
          error is ObsException
              ? error
              : const ObsException(
                  'The recording engine returned invalid protocol data.',
                ),
        );
      }
      _lost(socket);
      unawaited(socket.close());
    }
  }

  void _lost(WebSocket socket) {
    if (!identical(_socket, socket)) return;
    _socket = null;
    _ready = false;
    capabilities = null;
    if (!(_identified?.isCompleted ?? true)) {
      _identified!.completeError(
        const ObsException('Connection to the recording engine closed.'),
      );
    }
    for (final pending in _pending.values) {
      if (!pending.isCompleted)
        pending.completeError(
          const ObsException(
            'Connection lost. The action may have completed; reconnect to check.',
          ),
        );
    }
    _pending.clear();
    if (!_disposed) {
      _events.add(const ObsEvent('Disconnected', {}));
      _scheduleReconnect();
    }
  }

  /// Intentional idle shutdown must not launch another engine behind an updater.
  void suspendAutomaticReconnect() {
    _reconnectSuspended = true;
    _reconnectTimer?.cancel();
  }

  void resumeAutomaticReconnect() {
    _reconnectSuspended = false;
    if (!_disposed && !_ready && _socket == null) _scheduleReconnect();
  }

  void _scheduleReconnect() {
    if (_disposed || !autoReconnect || _reconnectSuspended) return;
    _reconnectTimer?.cancel();
    final seconds = (1 << _failures.clamp(0, 4)).clamp(1, 15);
    _failures++;
    _reconnectTimer = Timer(Duration(seconds: seconds), () async {
      try {
        await connect();
      } catch (_) {
        /* Next attempt is scheduled in _connect. */
      }
    });
  }

  Future<Map<String, dynamic>> request(
    String type, [
    Map<String, dynamic> data = const {},
  ]) async {
    await connect();
    return _request(type, data);
  }

  Future<Map<String, dynamic>> _request(
    String type,
    Map<String, dynamic> data, {
    bool skipCapability = false,
  }) async {
    final socket = _socket;
    if (socket == null)
      throw const ObsException('The recording engine is disconnected.');
    if (!skipCapability &&
        capabilities != null &&
        !capabilities!.requests.contains(type)) {
      throw ObsException('This engine version does not support $type.');
    }
    final id = '${++_requestNumber}';
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    try {
      socket.add(
        jsonEncode({
          'op': 6,
          'd': {'requestType': type, 'requestId': id, 'requestData': data},
        }),
      );
      return await completer.future.timeout(
        requestTimeout,
        onTimeout: () => throw ObsException(
          '$type timed out. Check engine state before retrying.',
        ),
      );
    } finally {
      _pending.remove(id);
    }
  }

  Future<ObsOutputState> refreshState() async {
    final query = Stopwatch()..start();
    final record = await _request('GetRecordStatus', const {});
    // Estimate when OBS sampled duration, before the independent stream query.
    final sampled = DateTime.now().toUtc().subtract(query.elapsed ~/ 2);
    final stream = await _request('GetStreamStatus', const {});
    return state = ObsOutputState(
      recording: record['outputActive'] == true,
      streaming: stream['outputActive'] == true,
      paused: record['outputPaused'] == true,
      recordingSampleUtc: sampled,
      recordingMilliseconds: (record['outputDuration'] as num).toInt(),
      recordingBytes: (record['outputBytes'] as num).toInt(),
      streamCongestion: (stream['outputCongestion'] as num).toDouble(),
    );
  }

  Future<void> _waitForRecording(bool expected) async {
    final elapsed = Stopwatch()..start();
    while (elapsed.elapsed < requestTimeout) {
      if ((await refreshState()).recording == expected) return;
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    throw ObsException(
      expected
          ? 'The recorder did not confirm starting. Check your equipment and recording status before trying again.'
          : 'The recorder is still finishing. Keep the application open and check its status before trying again.',
    );
  }

  Future<void> startRecording() async {
    await connect();
    if ((await refreshState()).recording) return;
    await _request('StartRecord', const {});
    // OBS acknowledges command dispatch before the frontend output starts.
    await _waitForRecording(true);
  }

  Future<String?> stopRecording() async {
    await connect();
    if (!(await refreshState()).recording) return null;
    final path =
        (await _request('StopRecord', const {}))['outputPath'] as String?;
    await _waitForRecording(false);
    return path;
  }

  Future<void> splitRecording() async {
    await connect();
    if (!(await refreshState()).recording)
      throw const ObsException('There is no active recording to split.');
    await _request('SplitRecordFile', const {});
  }

  Future<void> startStreaming() async {
    await connect();
    if (!(await refreshState()).streaming)
      await _request('StartStream', const {});
  }

  Future<void> stopStreaming() async {
    await connect();
    if ((await refreshState()).streaming)
      await _request('StopStream', const {});
  }

  Future<List<Map<String, dynamic>>> inputs() async =>
      ((await request('GetInputList'))['inputs'] as List)
          .cast<Map<String, dynamic>>();
  Future<List<String>> inputKinds() async =>
      ((await request('GetInputKindList'))['inputKinds'] as List)
          .cast<String>();
  Future<List<Map<String, dynamic>>> propertyItems(
    String inputName,
    String property,
  ) async =>
      ((await request('GetInputPropertiesListPropertyItems', {
                'inputName': inputName,
                'propertyName': property,
              }))['propertyItems']
              as List)
          .cast<Map<String, dynamic>>();
  Future<void> setAudioTracks(String inputName, Set<int> tracks) async {
    if (tracks.any((track) => track < 1 || track > 6))
      throw ArgumentError('OBS supports tracks 1–6.');
    await request('SetInputAudioTracks', {
      'inputName': inputName,
      'inputAudioTracks': {
        for (var i = 1; i <= 6; i++) '$i': tracks.contains(i),
      },
    });
  }

  Future<void> configureRtmp(Uri endpoint, String key) async {
    if (!{'rtmp', 'rtmps'}.contains(endpoint.scheme) ||
        endpoint.host.isEmpty ||
        key.isEmpty) {
      throw ArgumentError(
        'A valid RTMP destination and stream key are required.',
      );
    }
    await connect();
    if ((await refreshState()).streaming)
      throw const ObsException(
        'Stop streaming before changing its destination.',
      );
    await _request('SetStreamServiceSettings', {
      'streamServiceType': 'rtmp_custom',
      'streamServiceSettings': {'server': endpoint.toString(), 'key': key},
    });
  }

  /// Close the UI connection only. Active recordings and streams are preserved.
  Future<void> dispose() async {
    _disposed = true;
    _reconnectTimer?.cancel();
    final socket = _socket;
    if (socket != null) {
      _lost(socket);
      await socket.close();
    }
    await _events.close();
  }
}
