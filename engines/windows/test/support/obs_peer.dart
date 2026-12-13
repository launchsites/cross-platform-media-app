import 'dart:convert';
import 'dart:io';

// A protocol peer used only by automated tests. Production always uses OBS.
class Peer {
  final HttpServer server;
  final bool authentication;
  final bool splitAvailable;
  final List<String> requests = [];
  final List<WebSocket> sockets = [];
  bool recording = false;
  bool streaming = false;
  bool validAuth = false;
  String? ignore;
  Peer(this.server, {this.authentication = true, this.splitAvailable = true});
  Uri get endpoint => Uri.parse('ws://127.0.0.1:${server.port}');
  static Future<Peer> start({
    bool authentication = true,
    bool splitAvailable = true,
  }) async {
    final peer = Peer(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
      authentication: authentication,
      splitAvailable: splitAvailable,
    );
    peer.server.listen((request) async {
      final ws = await WebSocketTransformer.upgrade(
        request,
        protocolSelector: (_) => 'obswebsocket.json',
      );
      peer.sockets.add(ws);
      ws.add(
        jsonEncode({
          'op': 0,
          'd': {
            'rpcVersion': 1,
            if (authentication)
              'authentication': {'salt': 'salt', 'challenge': 'challenge'},
          },
        }),
      );
      ws.listen((message) {
        final frame = jsonDecode(message as String) as Map<String, dynamic>;
        final data = frame['d'] as Map<String, dynamic>;
        if (frame['op'] == 1) {
          peer.validAuth =
              data['authentication'] ==
              'zTM5ki6L2vVvBQiTG9ckH1Lh64AbnCf6XZ226UmnkIA=';
          ws.add(
            jsonEncode({
              'op': 2,
              'd': {'negotiatedRpcVersion': 1},
            }),
          );
          return;
        }
        final method = data['requestType'] as String;
        peer.requests.add(method);
        if (peer.ignore == method) return;
        Map<String, dynamic> response = {};
        if (method == 'GetVersion') {
          response = {
            'obsVersion': '33.0.3',
            'obsWebSocketVersion': '5.6.3',
            'availableRequests': [
              'GetRecordStatus',
              'GetStreamStatus',
              'StartRecord',
              'StopRecord',
              'StartStream',
              'StopStream',
              'GetInputList',
              'SetRecordDirectory',
              'SetInputAudioTracks',
              'SetStreamServiceSettings',
              if (splitAvailable) 'SplitRecordFile',
            ],
          };
        } else if (method == 'GetRecordStatus') {
          response = {
            'outputActive': peer.recording,
            'outputPaused': false,
            'outputDuration': 1000,
            'outputBytes': 100,
          };
        } else if (method == 'GetStreamStatus') {
          response = {'outputActive': peer.streaming, 'outputCongestion': 0.25};
        } else if (method == 'StartRecord') {
          peer.recording = true;
        } else if (method == 'StopRecord') {
          peer.recording = false;
          response = {'outputPath': r'C:\footage\part.mkv'};
        } else if (method == 'StartStream') {
          peer.streaming = true;
        } else if (method == 'StopStream') {
          peer.streaming = false;
        } else if (method == 'GetInputList') {
          response = {'inputs': []};
        }
        ws.add(
          jsonEncode({
            'op': 7,
            'd': {
              'requestId': data['requestId'],
              'requestType': method,
              'requestStatus': {'result': true, 'code': 100},
              'responseData': response,
            },
          }),
        );
      });
    });
    return peer;
  }

  void emit(String type, Map<String, dynamic> data) {
    for (final socket in sockets) {
      socket.add(
        jsonEncode({
          'op': 5,
          'd': {'eventType': type, 'eventData': data},
        }),
      );
    }
  }

  Future<void> dispose() async {
    for (final socket in sockets) {
      await socket.close();
    }
    await server.close(force: true);
  }
}
