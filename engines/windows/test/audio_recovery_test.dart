import 'dart:convert';
import 'dart:io';

import 'package:studio_windows/studio_windows.dart';
import 'package:test/test.dart';

/// Test-only OBS peer over a real authenticated loopback WebSocket. Every
/// request is checked against the pinned upstream request-field schema and all
/// mutation attempts are recorded and rejected.
class AudioRecoveryPeer {
  AudioRecoveryPeer(this.server, this.schema);
  final HttpServer server;
  final Map<String, dynamic> schema;
  final sockets = <WebSocket>[];
  final calls = <Map<String, dynamic>>[];
  final mutations = <String>[];
  final inputs = <String, Map<String, dynamic>>{};
  final rejectedAudio = <String>{};
  Uri get endpoint => Uri.parse('ws://127.0.0.1:${server.port}');
  static Future<AudioRecoveryPeer> start() async {
    var root = Directory.current;
    while (!File(
      '${root.path}/engines/windows/upstream/request_fields.json',
    ).existsSync()) {
      if (root.parent.path == root.path)
        throw StateError('Pinned OBS schema is unavailable.');
      root = root.parent;
    }
    final peer = AudioRecoveryPeer(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
      jsonDecode(
            await File(
              '${root.path}/engines/windows/upstream/request_fields.json',
            ).readAsString(),
          )
          as Map<String, dynamic>,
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
        final fields = Map<String, dynamic>.from(data['requestData'] as Map);
        final specification = peer.schema[method] as Map;
        expect(
          fields.keys,
          everyElement(isIn(specification['allowed'] as List)),
        );
        expect(fields.keys, containsAll(specification['required'] as List));
        peer.calls.add({'method': method, 'fields': fields});
        final mutation = !method.startsWith('Get');
        if (mutation) peer.mutations.add(method);
        final unsupported =
            method == 'GetInputAudioTracks' &&
            peer.rejectedAudio.contains(fields['inputName']);
        socket.add(
          jsonEncode({
            'op': 7,
            'd': {
              'requestId': data['requestId'],
              'requestType': method,
              'requestStatus': {
                'result': !mutation && !unsupported,
                'code': mutation
                    ? 400
                    : unsupported
                    ? 604
                    : 100,
              },
              'responseData': mutation || unsupported
                  ? {}
                  : peer.response(method, fields),
            },
          }),
        );
      });
    });
    return peer;
  }

  void add(
    ObsAudioSlot slot,
    String value, {
    bool muted = false,
    String? kind,
    List<Map<String, dynamic>>? items,
  }) {
    inputs[ObsAudioMixer.sourceName(slot)] = {
      'kind':
          kind ??
          (slot == ObsAudioSlot.microphone
              ? 'wasapi_input_capture'
              : 'wasapi_process_output_capture'),
      'settings': {
        slot == ObsAudioSlot.microphone ? 'device_id' : 'window': value,
      },
      'muted': muted,
      'volume': -9.0,
      'items':
          items ??
          [
            {
              'itemName': 'Configured ${slot.name}',
              'itemValue': value,
              'itemEnabled': true,
            },
          ],
      'tracks': {
        '1': true,
        '2': slot == ObsAudioSlot.game,
        '3': slot == ObsAudioSlot.microphone,
        '4': slot == ObsAudioSlot.voiceChat,
        '5': false,
        '6': false,
      },
    };
  }

  void card(String name, {bool muted = false, String kind = 'dshow_input'}) {
    inputs[name] = {
      'kind': kind,
      'settings': {'video_device_id': 'uvc-stable'},
      'muted': muted,
      'volume': -12.0,
      'tracks': {
        '1': true,
        '2': true,
        '3': false,
        '4': false,
        '5': false,
        '6': false,
      },
      'items': <Map<String, dynamic>>[],
    };
  }

  Map<String, dynamic> response(String method, Map<String, dynamic> fields) {
    final input = inputs[fields['inputName']];
    return switch (method) {
      'GetVersion' => {
        'obsVersion': '33.0.3',
        'obsWebSocketVersion': '5.7.0',
        'availableRequests': schema.keys.toList(),
      },
      'GetRecordStatus' => {
        'outputActive': true,
        'outputPaused': false,
        'outputDuration': 12000,
        'outputBytes': 100000,
      },
      'GetStreamStatus' => {'outputActive': false, 'outputCongestion': 0},
      'GetInputList' => {
        'inputs': [
          for (final entry in inputs.entries)
            {'inputName': entry.key, 'inputKind': entry.value['kind']},
        ],
      },
      'GetInputSettings' => {
        'inputKind': input?['settingsKind'] ?? input?['kind'],
        'inputSettings': input?['settings'] ?? {},
      },
      'GetInputMute' => {'inputMuted': input?['muted']},
      'GetInputAudioTracks' => {'inputAudioTracks': input?['tracks']},
      'GetInputVolume' => {
        'inputVolumeDb': input?['volume'],
        'inputVolumeMul': 0.25,
      },
      'GetInputPropertiesListPropertyItems' => {
        'propertyItems': input?['items'] ?? [],
      },
      'GetSceneList' => {
        'scenes': [
          {'sceneName': ObsSourceManager.sceneName},
        ],
      },
      'GetSceneItemId' => {'sceneItemId': 1},
      _ => throw StateError('Unexpected audio recovery request $method'),
    };
  }

  void meters(String name) => sockets.last.add(
    jsonEncode({
      'op': 5,
      'd': {
        'eventType': 'InputVolumeMeters',
        'eventData': {
          'inputs': [
            {
              'inputName': name,
              'inputLevelsMul': [
                [0.12, 0.25, 0.5],
              ],
            },
          ],
        },
      },
    }),
  );
  Future<void> close() async {
    for (final socket in sockets) {
      await socket.close();
    }
    await server.close(force: true);
  }
}

void main() {
  late AudioRecoveryPeer peer;
  late ObsClient client;
  late ObsAudioMixer mixer;
  late List<Object> warnings;
  setUp(() async {
    peer = await AudioRecoveryPeer.start();
    client = ObsClient(
      endpoint: peer.endpoint,
      password: 'password',
      autoReconnect: false,
      requestTimeout: const Duration(seconds: 1),
    );
    warnings = [];
    mixer = ObsAudioMixer(client, onError: warnings.add);
  });
  tearDown(() async {
    await mixer.dispose();
    await client.dispose();
    await peer.close();
  });

  test(
    'active recording restores exact owned microphone and application state without mutations',
    () async {
      peer.add(ObsAudioSlot.microphone, 'mic-stable', muted: true);
      peer.add(ObsAudioSlot.game, 'Game:UnrealWindow:game.exe');
      peer.add(ObsAudioSlot.voiceChat, 'Voice:Discord:discord.exe');
      peer.inputs['private-microphone'] = {
        'kind': 'wasapi_input_capture',
        'settings': {'device_id': 'private-device'},
        'muted': false,
      };
      final state = await mixer.recoverConfiguredSources();
      expect(state, hasLength(3));
      expect(client.state!.recording, isTrue);
      final mic = state.singleWhere((s) => s.slot == ObsAudioSlot.microphone);
      expect(mic.choice!.value, 'mic-stable');
      expect(mic.choice!.name, 'Configured microphone');
      expect(mic.muted, isTrue);
      expect(mic.available, isTrue);
      expect(mic.tracks, {1, 3});
      expect(mic.volumeDb, -9.0);
      expect(
        mixer.selected[ObsAudioSlot.voiceChat]!.value,
        'Voice:Discord:discord.exe',
      );
      expect(warnings, isEmpty);
      expect(
        peer.calls.every(
          (call) => (call['method'] as String).startsWith('Get'),
        ),
        isTrue,
      );
      expect(peer.mutations, isEmpty);
      expect(
        peer.calls.where(
          (call) =>
              (call['fields'] as Map)['inputName'] == 'private-microphone',
        ),
        isEmpty,
      );
    },
  );
  test(
    'muted unavailable remembered input remains disabled without selecting a replacement',
    () async {
      peer.add(
        ObsAudioSlot.microphone,
        'disconnected-stable-id',
        muted: true,
        items: [],
      );
      final state = await mixer.recoverConfiguredSources();
      expect(state.single.available, isFalse);
      expect(state.single.muted, isTrue);
      expect(
        mixer.selected[ObsAudioSlot.microphone]!.value,
        'disconnected-stable-id',
      );
      expect(warnings, hasLength(1));
      final count = peer.calls.length;
      await mixer.validateEnabledSources();
      expect(peer.calls.length, count);
      expect(peer.mutations, isEmpty);
    },
  );
  test(
    'unowned names wrong native kinds and default selections are never adopted',
    () async {
      peer.add(
        ObsAudioSlot.microphone,
        'wrong',
        kind: 'wasapi_process_output_capture',
      );
      peer.add(ObsAudioSlot.game, 'default');
      peer.card('private-camera');
      expect(await mixer.recoverConfiguredSources(), isEmpty);
      expect(mixer.selected, isEmpty);
      expect(warnings, hasLength(2));
      expect(
        peer.calls.where(
          (call) => (call['fields'] as Map)['inputName'] == 'private-camera',
        ),
        isEmpty,
      );
      expect(peer.mutations, isEmpty);
    },
  );
  test(
    'HDMI audio is ignored until the bridge confirms the actual native DirectShow source',
    () async {
      const card = 'recording-workspace-captureCard';
      peer.card(card, muted: true);
      expect(await mixer.recoverConfiguredSources(), isEmpty);
      expect(
        peer.calls.where(
          (call) => (call['fields'] as Map)['inputName'] == card,
        ),
        isEmpty,
      );
      final state = await mixer.recoverConfiguredSources(
        confirmedExternalGameplaySource: card,
      );
      expect(state.single.external, isTrue);
      expect(state.single.choice, isNull);
      expect(state.single.muted, isTrue);
      expect(state.single.tracks, {1, 2});
      expect(peer.mutations, isEmpty);
      expect(peer.inputs[card]!['muted'], isTrue);
    },
  );
  test(
    'confirmed video without an audio-capable input does not invent HDMI audio',
    () async {
      const card = 'recording-workspace-captureCard';
      peer.card(card);
      peer.rejectedAudio.add(card);
      expect(
        await mixer.recoverConfiguredSources(
          confirmedExternalGameplaySource: card,
        ),
        isEmpty,
      );
      expect(warnings, hasLength(1));
      expect(peer.mutations, isEmpty);
    },
  );
  test(
    'confirmed alternate DirectShow name emits real gameplay meter values once after repeated recovery',
    () async {
      const card = 'explicitly-confirmed-capture';
      peer.card(card);
      await mixer.recoverConfiguredSources(
        confirmedExternalGameplaySource: card,
      );
      await mixer.recoverConfiguredSources(
        confirmedExternalGameplaySource: card,
      );
      final event = mixer.meters.first.timeout(const Duration(seconds: 1));
      peer.meters(card);
      final values = await event;
      expect(values.single.slot, ObsAudioSlot.game);
      expect(values.single.rms, 0.12);
      expect(values.single.peak, 0.25);
      expect(values.single.inputPeak, 0.5);
      expect(peer.mutations, isEmpty);
    },
  );
  test(
    'versioned kinds are accepted only for the matching slot and process ambiguity is reported',
    () async {
      peer.add(
        ObsAudioSlot.voiceChat,
        'Voice:Class:voice.exe',
        kind: 'wasapi_process_output_capture_v2',
        items: [
          {
            'itemName': 'Voice first',
            'itemValue': 'Voice:Class:voice.exe',
            'itemEnabled': true,
          },
          {
            'itemName': 'Voice second',
            'itemValue': 'Voice:Other:another.exe',
            'itemEnabled': true,
          },
        ],
      );
      final state = await mixer.recoverConfiguredSources();
      expect(state.single.choice!.value, 'Voice:Class:voice.exe');
      expect(state.single.available, isFalse);
      expect(warnings, hasLength(1));
      expect(peer.mutations, isEmpty);
    },
  );
  test(
    'native kind disagreement during recovery preserves the active engine without adoption',
    () async {
      peer.add(ObsAudioSlot.microphone, 'mic-stable');
      peer.inputs[ObsAudioMixer.sourceName(
            ObsAudioSlot.microphone,
          )]!['settingsKind'] =
          'wasapi_process_output_capture';
      expect(await mixer.recoverConfiguredSources(), isEmpty);
      expect(mixer.selected, isEmpty);
      expect(warnings, hasLength(1));
      expect(client.state!.recording, isTrue);
      expect(peer.mutations, isEmpty);
    },
  );
}
