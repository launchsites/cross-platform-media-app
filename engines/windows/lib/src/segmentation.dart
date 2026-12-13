import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'package:path/path.dart' as p;

import 'obs_client.dart';
import 'native_policy.dart';

/// Uses OBS's continuous muxer rotation; never stop/restarts recording.
/// Native profile size splitting remains active when this process exits.
class ObsSegmentController {
  final ObsClient client;
  Duration duration;
  int targetBytes;
  File? nativePolicyFile;
  final Duration pollInterval;
  final void Function(Object error) onError;
  Timer? _timer;
  StreamSubscription<ObsEvent>? _subscription;
  int _startMilliseconds = 0;
  int _startBytes = 0;
  bool _polling = false;
  bool _awaitingRotation = false;
  DateTime? _splitRequestedAt;

  ObsSegmentController(
    this.client, {
    required this.onError,
    this.duration = const Duration(minutes: 5),
    this.targetBytes = 1700000000,
    this.pollInterval = const Duration(seconds: 1),
    this.nativePolicyFile,
  }) {
    if (duration < const Duration(seconds: 10) || targetBytes < 1000000) {
      throw ArgumentError('Segmentation limits are too small.');
    }
  }

  /// Uses the bundled native OBS Lua timer for duration and the native muxer
  /// size cap together. Both keep working if Flutter exits. The UI policy below
  /// is a fallback only when the timer's recent heartbeat is unavailable.
  Future<void> configure({
    Duration? duration,
    int? targetBytes,
    File? nativePolicyFile,
  }) async {
    final nextDuration = duration ?? this.duration,
        nextBytes = targetBytes ?? this.targetBytes;
    if (nextDuration < const Duration(seconds: 10) ||
        nextDuration > const Duration(minutes: 5) ||
        nextBytes < 1000000 ||
        nextBytes > 1700000000)
      throw ArgumentError('Invalid safe segment limits.');
    await client.connect();
    final state = await client.refreshState();
    if (state.recording || state.streaming)
      throw const ObsException(
        'Stop capture before changing segment duration.',
      );
    final policy = nativePolicyFile ?? this.nativePolicyFile;
    if (policy != null) {
      await NativeRecordingPolicy.update(policy, {
        'durationSeconds': nextDuration.inSeconds,
        'targetBytes': nextBytes,
      });
      this.nativePolicyFile = policy;
    }
    final sizeMiB = math.max(
      1,
      math.min(
        1600,
        ((nextBytes - math.min(67108864, nextBytes ~/ 2)) / 1048576).floor(),
      ),
    );
    for (final entry in {
      'RecSplitFile': 'true',
      'RecSplitFileType': 'Size',
      'RecSplitFileSize': '$sizeMiB',
    }.entries) {
      await client.request('SetProfileParameter', {
        'parameterCategory': 'AdvOut',
        'parameterName': entry.key,
        'parameterValue': entry.value,
      });
    }
    this.duration = nextDuration;
    this.targetBytes = nextBytes;
  }

  /// Fail closed before StartRecord if the bundled native duration/journal
  /// service is absent, stale, incompatible or cannot checkpoint its own folder.
  Future<void> ensureNativeReady() async {
    final policy = nativePolicyFile;
    if (policy == null)
      throw const ObsException(
        'Prepare the recording engine before recording so footage can be recovered after an interruption.',
      );
    var initialHeartbeat = -1;
    try {
      final initial =
          jsonDecode(await File('${policy.path}.heartbeat').readAsString())
              as Map;
      initialHeartbeat = (initial['heartbeatSequence'] as num?)?.toInt() ?? -1;
    } on Object {
      /* A missing/partial first heartbeat is retried below. */
    }
    final expectedProfile =
        (await client.request('GetProfileList'))['currentProfileName']
            as String?;
    for (var attempt = 0; attempt < 15; attempt++) {
      try {
        final heartbeat = File('${policy.path}.heartbeat');
        if (await heartbeat.exists() &&
            await heartbeat.length() < 65536 &&
            DateTime.now()
                    .difference(await heartbeat.lastModified())
                    .inMilliseconds
                    .abs() <
                3500) {
          final data =
              jsonDecode(await heartbeat.readAsString())
                  as Map<String, dynamic>;
          if (data['schemaVersion'] == 1 &&
              data['heartbeatSequence'] is int &&
              (data['heartbeatSequence'] as int) > initialHeartbeat &&
              data['journalSupportVersion'] == 1 &&
              data['journalReady'] == true &&
              data['signalReady'] == true &&
              (expectedProfile == null ||
                  data['profileName'] == expectedProfile) &&
              data['journalHealthy'] != false &&
              data['durationSeconds'] == duration.inSeconds &&
              data['policyPath'] is String &&
              p.equals(
                p.normalize(data['policyPath'] as String),
                p.normalize(policy.absolute.path),
              ) &&
              data['journalRoot'] is String &&
              p.equals(
                p.normalize(data['journalRoot'] as String),
                p.normalize(
                  p.join(policy.parent.absolute.path, 'native-recordings'),
                ),
              ))
            return;
        }
      } on FileSystemException {
        /* A native atomic checkpoint may be rotating. */
      } on FormatException {
        /* Retry the next native checkpoint. */
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    throw const ObsException(
      'The recording recovery service is not ready. Close the idle recording engine and prepare equipment again. Your existing footage is safe.',
    );
  }

  Future<bool> _nativeTimerAlive() async {
    final policy = nativePolicyFile;
    if (policy == null) return false;
    try {
      final heartbeat = File('${policy.path}.heartbeat');
      if (!await heartbeat.exists()) return false;
      return DateTime.now()
              .difference(await heartbeat.lastModified())
              .inMilliseconds
              .abs() <
          3500;
    } on FileSystemException {
      return false;
    }
  }

  Future<void> start() async {
    await stop();
    await client.connect();
    if (!(client.capabilities?.requests.contains('SplitRecordFile') ?? false)) {
      throw const ObsException(
        'This OBS build does not support seamless file splitting.',
      );
    }
    _subscription = client.events.listen((event) {
      if (event.type == 'RecordFileChanged') {
        _awaitingRotation = false;
        _splitRequestedAt = null;
        _startMilliseconds =
            client.state?.recordingMilliseconds ?? _startMilliseconds;
        _startBytes = client.state?.recordingBytes ?? _startBytes;
      }
    });
    _timer = Timer.periodic(pollInterval, (_) => _poll());
    await _poll();
  }

  Future<void> _poll() async {
    if (_polling || !client.connected) return;
    _polling = true;
    try {
      final state = await client.refreshState();
      if (!state.recording) {
        _startMilliseconds = 0;
        _startBytes = 0;
        return;
      }
      if (_awaitingRotation) {
        if (DateTime.now().difference(_splitRequestedAt!) >
            const Duration(seconds: 20)) {
          // A missing response is ambiguous; do not repeatedly create tiny files.
          onError(
            const ObsException(
              'The engine has not confirmed the segment boundary. Check recording diagnostics.',
            ),
          );
          _splitRequestedAt = DateTime.now();
        }
        return;
      }
      final nativeTimer = await _nativeTimerAlive();
      if ((!nativeTimer &&
              state.recordingMilliseconds - _startMilliseconds >=
                  duration.inMilliseconds - 5000) ||
          state.recordingBytes - _startBytes >= targetBytes) {
        _awaitingRotation = true;
        _splitRequestedAt = DateTime.now();
        await client.splitRecording();
      }
    } catch (error) {
      onError(error);
    } finally {
      _polling = false;
    }
  }

  /// Stops only policy polling, preserving the OBS recording.
  Future<void> stop() async {
    _timer?.cancel();
    _timer = null;
    await _subscription?.cancel();
    _subscription = null;
    _awaitingRotation = false;
    _splitRequestedAt = null;
  }
}
