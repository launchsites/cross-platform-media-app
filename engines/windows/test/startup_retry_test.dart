import 'dart:async';
import 'dart:io';

import 'package:studio_windows/studio_windows.dart';
import 'package:test/test.dart';

import 'support/configuration_peer.dart';

void main() {
  test(
    'cold native startup waits for authenticated server without replaying output commands',
    () async {
      final reservation = await ServerSocket.bind(
        InternetAddress.loopbackIPv4,
        0,
      );
      final port = reservation.port;
      await reservation.close();
      final started = Completer<ConfigurationPeer>();
      final timer = Timer(const Duration(milliseconds: 150), () async {
        try {
          started.complete(await ConfigurationPeer.start(port: port));
        } catch (e, stack) {
          started.completeError(e, stack);
        }
      });
      addTearDown(timer.cancel);
      final client = ObsClient(
        endpoint: Uri.parse('ws://127.0.0.1:$port'),
        password: 'test-only',
        autoReconnect: false,
        initialConnectionTimeout: const Duration(seconds: 3),
        requestTimeout: const Duration(seconds: 3),
      );
      addTearDown(client.dispose);
      await client.connect();
      final peer = await started.future;
      addTearDown(peer.dispose);
      expect(client.connected, isTrue);
      expect(peer.calls.map((c) => c['type']), [
        'GetVersion',
        'GetRecordStatus',
        'GetStreamStatus',
      ]);
      expect(client.state!.recording, isFalse);
    },
  );

  test(
    'managed parser enables bounded startup retry and rejects unreasonable retry policies',
    () async {
      final client = ManagedObs.parseLaunchResponse(
        '{"port":4457,"password":"test-only-long-password"}',
      );
      addTearDown(client.dispose);
      expect(client.initialConnectionTimeout, const Duration(seconds: 45));
      expect(
        () => ObsClient(
          endpoint: Uri.parse('ws://127.0.0.1:4457'),
          password: 'test',
          initialConnectionTimeout: const Duration(minutes: 2),
        ),
        throwsArgumentError,
      );
    },
  );
}
