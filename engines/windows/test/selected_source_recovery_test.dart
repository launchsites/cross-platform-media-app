import 'dart:convert';
import 'dart:io';

import 'package:studio_windows/studio_windows.dart';
import 'package:test/test.dart';

/// Real loopback protocol transport; all capture implementation is test-only.
class SourceRecoveryPeer {
  SourceRecoveryPeer(this.server, this.schema);
  final HttpServer server;
  final Map<String, dynamic> schema;
  final sockets = <WebSocket>[];
  final calls = <String>[];
  String scene = ObsSourceManager.sceneName;
  String? sceneAfterRead;
  Map<String, dynamic>? settingsAfterRead;
  String kind = 'game_capture';
  Map<String, dynamic> settings = {
    'capture_mode': 'window',
    'priority': 1,
    'window': 'Game:UnrealWindow:game.exe',
  };
  List<Map<String, dynamic>> items = [
    {
      'sourceName': 'recording-workspace-game',
      'sceneItemEnabled': true,
      'inputKind': 'game_capture',
    },
  ];
  List<Map<String, dynamic>> properties = [
    {
      'itemName': 'Game gameplay',
      'itemValue': 'Game:UnrealWindow:game.exe',
      'itemEnabled': true,
    },
  ];
  Uri get endpoint => Uri.parse('ws://127.0.0.1:${server.port}');
  static Future<SourceRecoveryPeer> start() async {
    var root = Directory.current;
    while (!File(
      '${root.path}/engines/windows/upstream/request_fields.json',
    ).existsSync()) {
      if (root.parent.path == root.path)
        throw StateError('Protocol schema missing');
      root = root.parent;
    }
    final peer = SourceRecoveryPeer(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
      jsonDecode(
            await File(
              '${root.path}/engines/windows/upstream/request_fields.json',
            ).readAsString(),
          )
          as Map<String, dynamic>,
    );
    peer.server.listen((request) async {
      final socket = await WebSocketTransformer.upgrade(request);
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
        final envelope = jsonDecode(message as String) as Map;
        final data = envelope['d'] as Map;
        if (envelope['op'] == 1) {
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
        final fields = data['requestData'] as Map;
        final specification = peer.schema[method] as Map;
        expect(
          method,
          startsWith('Get'),
          reason: 'Recovery must never change capture',
        );
        expect(
          fields.keys,
          everyElement(isIn(specification['allowed'] as List)),
        );
        expect(fields.keys, containsAll(specification['required'] as List));
        peer.calls.add(method);
        final response = switch (method) {
          'GetVersion' => {
            'obsVersion': '33.0.3',
            'obsWebSocketVersion': '5.6.3',
            'availableRequests': peer.schema.keys.toList(),
          },
          'GetRecordStatus' => {
            'outputActive': true,
            'outputPaused': false,
            'outputDuration': 5000,
            'outputBytes': 500,
          },
          'GetStreamStatus' => {'outputActive': false, 'outputCongestion': 0.0},
          'GetCurrentProgramScene' => {'currentProgramSceneName': peer.scene},
          'GetSceneItemList' => {'sceneItems': peer.items},
          'GetInputSettings' => {
            'inputKind': peer.kind,
            'inputSettings': peer.settings,
          },
          'GetInputPropertiesListPropertyItems' => {
            'propertyItems': peer.properties,
          },
          _ => throw StateError('Unexpected recovery request $method'),
        };
        if (method == 'GetInputPropertiesListPropertyItems' &&
            peer.sceneAfterRead != null)
          peer.scene = peer.sceneAfterRead!;
        if (method == 'GetInputPropertiesListPropertyItems' &&
            peer.settingsAfterRead != null)
          peer.settings = peer.settingsAfterRead!;
        socket.add(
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

  Future<void> dispose() async {
    for (final socket in sockets) {
      await socket.close();
    }
    await server.close(force: true);
  }
}

void main() {
  late SourceRecoveryPeer peer;
  late ObsClient client;
  late ObsSourceManager sources;
  setUp(() async {
    peer = await SourceRecoveryPeer.start();
    addTearDown(peer.dispose);
    client = ObsClient(
      endpoint: peer.endpoint,
      password: 'password',
      autoReconnect: false,
    );
    addTearDown(client.dispose);
    sources = ObsSourceManager(client);
  });
  test(
    'active OBS recovers actual selected source without setup or mutations',
    () async {
      final choice = await sources.selectedSource();
      expect(choice!.stableId, 'game:Game:UnrealWindow:game.exe');
      expect(choice.label, 'Game gameplay');
      expect(client.state!.recording, isTrue);
      expect(peer.calls, isNot(contains('GetSceneList')));
      expect(peer.calls, isNot(contains('GetInputList')));
      expect(peer.calls, everyElement(startsWith('Get')));
    },
  );
  test(
    'unowned scene, ambiguous feeds and foreign enabled captures are refused',
    () async {
      peer.scene = 'Personal scene';
      expect(await sources.selectedSource(), isNull);
      peer.scene = ObsSourceManager.sceneName;
      peer.items.add({
        'sourceName': 'recording-workspace-display',
        'sceneItemEnabled': true,
        'inputKind': 'monitor_capture',
      });
      expect(await sources.selectedSource(), isNull);
      peer.items.removeLast();
      peer.items.add({
        'sourceName': 'private-camera',
        'sceneItemEnabled': true,
        'inputKind': 'dshow_input',
      });
      expect(await sources.selectedSource(), isNull);
    },
  );
  test(
    'wrong native class, fullscreen capture mode and nonstrict matching are refused',
    () async {
      peer.kind = 'dshow_input';
      expect(await sources.selectedSource(), isNull);
      peer.kind = 'game_capture';
      peer.settings['capture_mode'] = 'any_fullscreen';
      expect(await sources.selectedSource(), isNull);
      peer.settings['capture_mode'] = 'window';
      peer.settings['priority'] = 0;
      expect(await sources.selectedSource(), isNull);
    },
  );
  test(
    'versioned capture class and disabled disappeared property keep exact selected ID',
    () async {
      peer.kind = 'game_capture_v2';
      peer.items.single['inputKind'] = 'game_capture_v2';
      peer.properties.single['itemEnabled'] = false;
      final recovered = await sources.selectedSource();
      expect(recovered!.value, peer.settings['window']);
      expect(recovered.label, 'Game gameplay');
    },
  );
  test('capture device and display recover actual native IDs', () async {
    peer.kind = 'dshow_input';
    peer.items = [
      {
        'sourceName': 'recording-workspace-captureCard',
        'sceneItemEnabled': true,
        'inputKind': 'dshow_input',
      },
    ];
    peer.settings = {'video_device_id': r'usb:\capture-card-17'};
    peer.properties = [];
    expect(
      (await sources.selectedSource())!.stableId,
      r'captureCard:usb:\capture-card-17',
    );
    peer.kind = 'monitor_capture_v2';
    peer.items = [
      {
        'sourceName': 'recording-workspace-display',
        'sceneItemEnabled': true,
        'inputKind': 'monitor_capture_v2',
      },
    ];
    peer.settings = {'monitor_id': 'stable-display-42'};
    expect(
      (await sources.selectedSource())!.stableId,
      'display:stable-display-42',
    );
  });
  test(
    'scene changes during observation and control characters never become a selection',
    () async {
      peer.sceneAfterRead = 'Another scene';
      expect(await sources.selectedSource(), isNull);
      peer.scene = ObsSourceManager.sceneName;
      peer.sceneAfterRead = null;
      peer.settings['window'] = 'Game\nUnrelated';
      expect(await sources.selectedSource(), isNull);
    },
  );
  test(
    'source identity changing during observation is never restored',
    () async {
      peer.settingsAfterRead = {
        ...peer.settings,
        'window': 'Private:OtherWindow:other.exe',
      };
      expect(await sources.selectedSource(), isNull);
      expect(peer.calls, everyElement(startsWith('Get')));
    },
  );
}
