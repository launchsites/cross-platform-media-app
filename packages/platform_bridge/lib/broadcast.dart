import 'dart:async';
import 'dart:io';
import 'package:flutter/services.dart';
import 'package:studio_windows/studio_windows.dart';

class BroadcastDestination {
  final String id, name, platform;
  final Uri endpoint;
  BroadcastDestination({
    required this.id,
    required this.name,
    required this.platform,
    required this.endpoint,
  }) {
    if (!{'youtube', 'twitch', 'custom'}.contains(platform) ||
        name.trim().isEmpty ||
        !{'rtmp', 'rtmps'}.contains(endpoint.scheme) ||
        endpoint.host.isEmpty ||
        endpoint.userInfo.isNotEmpty)
      throw ArgumentError('Choose a valid streaming destination.');
  }
}

class BroadcastHealth {
  final String phase;
  final bool active;
  final double? bytesPerSecond, congestion;
  final int? droppedFrames, queuedBytes;
  final String? message;
  const BroadcastHealth({
    required this.phase,
    required this.active,
    this.bytesPerSecond,
    this.congestion,
    this.droppedFrames,
    this.queuedBytes,
    this.message,
  });
  factory BroadcastHealth.fromMap(Map<String, dynamic> m) {
    final phase = (m['phase'] ?? m['streamState'] ?? 'stopped').toString();
    return BroadcastHealth(
      phase: phase,
      active:
          m['active'] == true ||
          m['streaming'] == true ||
          {'live', 'streaming', 'connecting', 'reconnecting'}.contains(phase),
      bytesPerSecond: (m['bytesPerSecond'] as num?)?.toDouble(),
      congestion: (m['congestion'] as num?)?.toDouble(),
      queuedBytes: (m['queuedBytes'] as num?)?.toInt(),
      droppedFrames: (m['skippedFrames'] as num?)?.toInt(),
      message: m['message'] as String?,
    );
  }
}

abstract interface class BroadcastSession {
  Stream<BroadcastHealth> get changes;
  Future<void> configure(BroadcastDestination destination, String streamKey);
  Future<void> restore(String destinationId);
  Future<void> start();
  Future<void> stop();
  Future<BroadcastHealth> snapshot();
  Future<void> dispose();
}

class WindowsBroadcastSession implements BroadcastSession {
  final ObsStreamingController controller;
  BroadcastHealth _last = const BroadcastHealth(
    phase: 'stopped',
    active: false,
  );
  WindowsBroadcastSession(
    ObsClient client,
    Directory secrets, {
    required void Function(Object) onError,
    ObsOverlayManager? composition,
  }) : controller = ObsStreamingController(
         client,
         secrets: WindowsDpapiSecretStore(secrets),
         onError: onError,
         composition: composition,
       );
  @override
  Stream<BroadcastHealth> get changes => controller.states.map(
    (value) => _last = BroadcastHealth.fromMap(value.toJson()),
  );
  @override
  Future<void> configure(BroadcastDestination destination, String key) =>
      controller.configure(
        destination: ObsStreamDestination(
          id: destination.id,
          displayName: destination.name,
          platform: ObsStreamPlatform.values.firstWhere(
            (p) => p.name == destination.platform,
          ),
          endpoint: destination.endpoint,
        ),
        streamKey: key,
      );
  @override
  Future<void> restore(String id) => controller.restore(id);
  @override
  Future<void> start() => controller.start();
  @override
  Future<void> stop() => controller.stop();
  @override
  Future<BroadcastHealth> snapshot() async => controller.health == null
      ? _last
      : BroadcastHealth.fromMap(controller.health!.toJson());
  @override
  Future<void> dispose() => controller.dispose();
  Future<void> monitor() => controller.monitor();
}

class AppleBroadcastSession implements BroadcastSession {
  static const _channel = MethodChannel('media_workspace/apple');
  final Stream<Map<String, dynamic>> nativeEvents;
  AppleBroadcastSession(this.nativeEvents);
  final Map<String, dynamic> _last = {'phase': 'stopped', 'active': false};
  @override
  Stream<BroadcastHealth> get changes => nativeEvents
      .where(
        (e) => {
          'streamState',
          'streamingState',
          'streamingFailure',
          'streamingHealth',
        }.contains(e['type']),
      )
      .map((event) {
        // Pressure is meaningful only for the report that measured it.
        _last.remove('queuedBytes');
        if (event['type'] == 'streamState') _last.clear();
        _last.addAll(event);
        if (event['type'] == 'streamingHealth' && event['health'] != null) {
          _last['congestion'] = event['health'] == 'unstable' ? 1 : 0;
        }
        if (event.containsKey('streamState'))
          _last['phase'] = event['streamState'];
        if (event.containsKey('streaming'))
          _last['active'] = event['streaming'];
        if (event['type'] == 'streamingFailure') {
          _last['phase'] = 'failed';
          _last['active'] = false;
        }
        return BroadcastHealth.fromMap(_last);
      });
  @override
  Future<void> configure(BroadcastDestination destination, String key) =>
      _channel.invokeMethod<void>('configureStream', {
        'destinationId': destination.id,
        'name': destination.name,
        'platform': destination.platform,
        'endpoint': destination.endpoint.toString(),
        'streamKey': key,
      });
  @override
  Future<void> restore(String id) =>
      _channel.invokeMethod<void>('restoreStream', {'destinationId': id});
  @override
  Future<void> start() => _channel.invokeMethod<void>('startStream');
  @override
  Future<void> stop() => _channel.invokeMethod<void>('stopStream');
  @override
  Future<BroadcastHealth> snapshot() async {
    _last.addAll(
      await _channel.invokeMapMethod<String, dynamic>('streamState') ?? {},
    );
    return BroadcastHealth.fromMap(_last);
  }

  @override
  Future<void> dispose() async {}
}
