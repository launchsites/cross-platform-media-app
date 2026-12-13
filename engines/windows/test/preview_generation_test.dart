import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:studio_windows/studio_windows.dart';
import 'package:test/test.dart';

/// A real loopback WebSocket with independently gated state/screenshot replies.
/// Image bytes are protocol fixtures, not a native capture compatibility test.
class PreviewGatePeer {
  PreviewGatePeer(this.server);
  final HttpServer server;
  final sockets = <WebSocket>[];
  final requests = <String>[];
  final screenshotRequested = Completer<void>();
  final stateRequested = Completer<void>();
  Map? pendingScreenshot, pendingState;
  WebSocket? screenshotSocket, stateSocket;
  bool holdState = false, automaticScreenshot = false;
  Uri get endpoint => Uri.parse('ws://127.0.0.1:${server.port}');
  static Future<PreviewGatePeer> start() async {
    final peer = PreviewGatePeer(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    peer.server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(
        request,
        protocolSelector: (_) => 'obswebsocket.json',
      );
      peer.sockets.add(socket);
      socket.add(
        jsonEncode({
          'op': 0,
          'd': {
            'rpcVersion': 1,
            'authentication': {'salt': 'salt', 'challenge': 'challenge'},
          },
        }),
      );
      socket.listen((message) {
        final frame = jsonDecode(message as String) as Map;
        final data = frame['d'] as Map;
        if (frame['op'] == 1) {
          expect(
            data['authentication'],
            obsAuthentication('password', 'salt', 'challenge'),
          );
          socket.add(
            jsonEncode({
              'op': 2,
              'd': {'negotiatedRpcVersion': 1},
            }),
          );
          return;
        }
        final method = data['requestType'] as String;
        peer.requests.add(method);
        expect(
          method,
          startsWith('Get'),
          reason: 'Preview invalidation must never alter capture outputs.',
        );
        if (method == 'GetSourceScreenshot' && !peer.automaticScreenshot) {
          peer.pendingScreenshot = data;
          peer.screenshotSocket = socket;
          if (!peer.screenshotRequested.isCompleted)
            peer.screenshotRequested.complete();
          return;
        }
        if (method == 'GetRecordStatus' && peer.holdState) {
          peer.pendingState = data;
          peer.stateSocket = socket;
          if (!peer.stateRequested.isCompleted) peer.stateRequested.complete();
          return;
        }
        final response = switch (method) {
          'GetVersion' => {
            'obsVersion': '33.0.3',
            'obsWebSocketVersion': '5.7.0',
            'availableRequests': [
              'GetVersion',
              'GetRecordStatus',
              'GetStreamStatus',
              'GetSourceScreenshot',
            ],
          },
          'GetRecordStatus' => {
            'outputActive': false,
            'outputPaused': false,
            'outputDuration': 0,
            'outputBytes': 0,
          },
          'GetStreamStatus' => {'outputActive': false, 'outputCongestion': 0},
          'GetSourceScreenshot' => {
            'imageData': 'data:image/png;base64,${base64Encode([4, 5, 6])}',
          },
          _ => throw StateError('Unexpected preview request $method'),
        };
        peer.reply(socket, data, response);
      });
    });
    return peer;
  }

  void reply(WebSocket socket, Map request, Map response) => socket.add(
    jsonEncode({
      'op': 7,
      'd': {
        'requestType': request['requestType'],
        'requestId': request['requestId'],
        'requestStatus': {'result': true, 'code': 100},
        'responseData': response,
      },
    }),
  );
  void releaseScreenshot() {
    reply(screenshotSocket!, pendingScreenshot!, {
      'imageData': 'data:image/png;base64,${base64Encode([1, 2, 3])}',
    });
    pendingScreenshot = null;
  }

  void releaseState() {
    holdState = false;
    reply(stateSocket!, pendingState!, {
      'outputActive': false,
      'outputPaused': false,
      'outputDuration': 0,
      'outputBytes': 0,
    });
    pendingState = null;
  }

  Future<void> close() async {
    for (final socket in sockets) {
      await socket.close();
    }
    await server.close(force: true);
  }
}

void main() {
  late PreviewGatePeer peer;
  late ObsClient client;
  late ObsSourcePreview preview;
  setUp(() async {
    peer = await PreviewGatePeer.start();
    client = ObsClient(
      endpoint: peer.endpoint,
      password: 'password',
      autoReconnect: false,
      requestTimeout: const Duration(seconds: 3),
    );
    await client.connect();
    preview = ObsSourcePreview(client, onError: (e) => fail('$e'));
  });
  tearDown(() async {
    await preview.dispose();
    await client.dispose();
    await peer.close();
  });
  test(
    'old gated screenshot is discarded and a fresh request can return immediately',
    () async {
      final pending = preview.capture();
      await peer.screenshotRequested.future.timeout(const Duration(seconds: 1));
      preview.discardPendingFrames();
      peer.releaseScreenshot();
      expect(await pending, isNull);
      peer.automaticScreenshot = true;
      expect(await preview.capture(), [4, 5, 6]);
      expect(
        peer.requests.where((v) => v == 'GetSourceScreenshot'),
        hasLength(2),
      );
    },
  );
  test(
    'periodic preview never emits the old frame but emits the next source generation',
    () async {
      final frames = <List<int>>[];
      final listener = preview.frames.listen(frames.add);
      addTearDown(listener.cancel);
      preview.start();
      await peer.screenshotRequested.future.timeout(const Duration(seconds: 2));
      preview.discardPendingFrames();
      peer.automaticScreenshot = true;
      peer.releaseScreenshot();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(frames, isEmpty);
      final next = await preview.frames.first.timeout(
        const Duration(seconds: 2),
      );
      expect(next, [4, 5, 6]);
      expect(frames, [
        [4, 5, 6],
      ]);
      preview.stop();
    },
  );
  test(
    'discarding while native state is pending prevents even the stale screenshot request',
    () async {
      peer.holdState = true;
      final pending = preview.capture();
      await peer.stateRequested.future.timeout(const Duration(seconds: 1));
      preview.discardPendingFrames();
      peer.releaseState();
      expect(await pending, isNull);
      expect(peer.requests.where((v) => v == 'GetSourceScreenshot'), isEmpty);
    },
  );
}
