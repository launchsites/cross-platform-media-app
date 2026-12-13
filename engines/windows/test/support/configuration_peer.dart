import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;

/// Test-only OBS v5 peer. Every request is checked against a compact snapshot of
/// required/allowed field names from the pinned upstream protocol, not guessed.
class ConfigurationPeer {
  final HttpServer server;
  final Map<String, dynamic> schema;
  final List<Map<String, dynamic>> calls = [];
  final List<WebSocket> sockets = [];
  final Map<String, Map<String, dynamic>> inputs = {};
  final Map<String, Map<String, Map<String, dynamic>>> filters = {};
  final Map<String, String> profileParameters = {};
  final Map<String, dynamic> streamSettings = {};
  final Set<String> scenes = {'recording-workspace'};
  final Map<String, List<Map<String, dynamic>>> sceneReferences = {};
  bool recording = false, streaming = false;
  bool startStreamActivates = true;
  bool startRecordActivates = true, stopRecordDeactivates = true;
  String profile = 'capture-standard';
  int nextItem = 1;
  ConfigurationPeer(this.server, this.schema);
  Uri get endpoint => Uri.parse('ws://127.0.0.1:${server.port}');
  static Future<ConfigurationPeer> start({int port = 0}) async {
    var directory = Directory.current;
    while (!File(
      p.join(directory.path, 'engines/windows/upstream/request_fields.json'),
    ).existsSync()) {
      if (directory.parent.path == directory.path)
        throw StateError('Protocol schema not found');
      directory = directory.parent;
    }
    final peer = ConfigurationPeer(
      await HttpServer.bind(InternetAddress.loopbackIPv4, port),
      jsonDecode(
            await File(
              p.join(
                directory.path,
                'engines/windows/upstream/request_fields.json',
              ),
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
        final envelope = jsonDecode(message as String) as Map<String, dynamic>;
        final data = envelope['d'] as Map<String, dynamic>;
        if (envelope['op'] == 1) {
          socket.add(
            jsonEncode({
              'op': 2,
              'd': {'negotiatedRpcVersion': 1},
            }),
          );
          return;
        }
        final type = data['requestType'] as String;
        final fields = data['requestData'] as Map<String, dynamic>;
        final specification = peer.schema[type] as Map<String, dynamic>?;
        if (specification == null ||
            fields.keys.any(
              (key) => !(specification['allowed'] as List).contains(key),
            ) ||
            (specification['required'] as List).any(
              (key) => !fields.containsKey(key),
            )) {
          throw StateError('Invalid protocol request: $type ${fields.keys}');
        }
        peer.calls.add({'type': type, 'data': fields});
        final response = peer.handle(type, fields);
        socket.add(
          jsonEncode({
            'op': 7,
            'd': {
              'requestType': type,
              'requestId': data['requestId'],
              'requestStatus': {'result': true, 'code': 100},
              'responseData': response,
            },
          }),
        );
      });
    });
    return peer;
  }

  Map<String, dynamic> handle(String type, Map<String, dynamic> data) {
    switch (type) {
      case 'GetVersion':
        return {
          'obsVersion': '33.0.3',
          'obsWebSocketVersion': '5.7.0',
          'availableRequests': schema.keys.toList(),
        };
      case 'GetRecordStatus':
        return {
          'outputActive': recording,
          'outputPaused': false,
          'outputDuration': 10000,
          'outputBytes': 1000000,
        };
      case 'GetStreamStatus':
        return {
          'outputActive': streaming,
          'outputReconnecting': false,
          'outputDuration': 12000,
          'outputBytes': 2000000,
          'outputCongestion': 0.3,
          'outputSkippedFrames': 2,
          'outputTotalFrames': 720,
        };
      case 'StartRecord':
        recording = startRecordActivates;
        return {};
      case 'StopRecord':
        if (stopRecordDeactivates) recording = false;
        return {'outputPath': r'C:\recordings\part.mkv'};
      case 'StartStream':
        streaming = startStreamActivates;
        return {};
      case 'StopStream':
        streaming = false;
        return {};
      case 'SetStreamServiceSettings':
        streamSettings.addAll(data);
        return {};
      case 'GetSceneList':
        return {
          'scenes': [
            for (final scene in scenes) {'sceneName': scene},
          ],
        };
      case 'CreateScene':
        scenes.add(data['sceneName'] as String);
        return {};
      case 'GetInputList':
        return {
          'inputs': [
            for (final entry in inputs.entries)
              {'inputName': entry.key, 'inputKind': entry.value['kind']},
          ],
        };
      case 'GetInputKindList':
        return {
          'inputKinds': [
            'dshow_input',
            'wasapi_input_capture',
            'wasapi_process_output_capture',
            'text_gdiplus_v3',
            'image_source',
            'ffmpeg_source',
            'browser_source',
          ],
        };
      case 'CreateInput':
        final item = nextItem++;
        inputs[data['inputName'] as String] = {
          'kind': data['inputKind'],
          'settings': Map<String, dynamic>.from(data['inputSettings'] as Map),
          'item': item,
          'scene': data['sceneName'],
        };
        return {'sceneItemId': item, 'inputUuid': 'test-$item'};
      case 'CreateSceneItem':
        final item = nextItem++;
        (sceneReferences[data['sceneName']] ??= []).add({
          'sceneItemId': item,
          'sourceName': data['sourceName'],
          'sceneItemEnabled': data['sceneItemEnabled'] ?? true,
        });
        return {'sceneItemId': item};
      case 'RemoveSceneItem':
        sceneReferences[data['sceneName']]?.removeWhere(
          (i) => i['sceneItemId'] == data['sceneItemId'],
        );
        for (final input in inputs.values) {
          if (input['item'] == data['sceneItemId']) input['scene'] = '';
        }
        return {};
      case 'RemoveInput':
        inputs.remove(data['inputName']);
        for (final references in sceneReferences.values) {
          references.removeWhere((i) => i['sourceName'] == data['inputName']);
        }
        return {};
      case 'GetSceneItemId':
        return {'sceneItemId': inputs[data['sourceName']]?['item'] ?? 1};
      case 'GetInputSettings':
        return {'inputSettings': inputs[data['inputName']]?['settings'] ?? {}};
      case 'SetInputSettings':
        if (data['overlay'] == false) {
          inputs[data['inputName']]!['settings'] = Map<String, dynamic>.from(
            data['inputSettings'] as Map,
          );
        } else {
          (inputs[data['inputName']]!['settings'] as Map).addAll(
            data['inputSettings'] as Map,
          );
        }
        return {};
      case 'GetInputDefaultSettings':
        return {
          'defaultInputSettings': {
            'active': true,
            'res_type': 0,
            'video_format': 0,
            'frame_interval': 0,
            'audio_output_mode': 0,
            'use_custom_audio_device': false,
          },
        };
      case 'PressInputPropertiesButton':
        final settings = inputs[data['inputName']]!['settings'] as Map;
        settings['active'] = settings['active'] != true;
        return {};
      case 'GetSceneItemList':
        return {
          'sceneItems': [
            for (final entry in inputs.entries)
              if ((entry.value['scene'] ?? 'recording-workspace') ==
                  data['sceneName'])
                {'sceneItemId': entry.value['item'], 'sourceName': entry.key},
            ...?sceneReferences[data['sceneName']],
          ],
        };
      case 'SetSceneItemEnabled':
        for (final item in inputs.values) {
          if (item['item'] == data['sceneItemId'])
            item['enabled'] = data['sceneItemEnabled'];
        }
        return {};
      case 'GetSceneItemTransform':
        final item = inputs.values.firstWhere(
          (item) => item['item'] == data['sceneItemId'],
        );
        final resolution = (item['settings']['resolution'] as String? ?? '0x0')
            .split('x');
        return {
          'sceneItemTransform': {
            'sourceWidth': int.parse(resolution[0]),
            'sourceHeight': int.parse(resolution[1]),
          },
        };
      case 'GetInputAudioTracks':
        return {
          'inputAudioTracks': {
            '1': true,
            '2': true,
            '3': false,
            '4': false,
            '5': false,
            '6': false,
          },
        };
      case 'SetInputAudioTracks':
        inputs[data['inputName']]!['tracks'] = data['inputAudioTracks'];
        return {};
      case 'SetInputMute':
        if (inputs.containsKey(data['inputName']))
          inputs[data['inputName']]!['muted'] = data['inputMuted'];
        return {};
      case 'GetSpecialInputs':
        return {'desktop1': 'Default desktop', 'mic1': 'Default mic'};
      case 'GetInputPropertiesListPropertyItems':
        if (data['propertyName'] == 'video_device_id')
          return {
            'propertyItems': [
              {
                'itemName': 'Capture device',
                'itemValue': 'card-device-1',
                'itemEnabled': true,
              },
            ],
          };
        if (data['propertyName'] == 'audio_device_id')
          return {
            'propertyItems': [
              {
                'itemName': 'Capture audio USB',
                'itemValue': 'capture-audio-1',
                'itemEnabled': true,
              },
              {
                'itemName': 'Default',
                'itemValue': 'default',
                'itemEnabled': true,
              },
            ],
          };
        if (data['propertyName'] == 'resolution')
          return {
            'propertyItems': [
              {
                'itemName': '1920x1080',
                'itemValue': '1920x1080',
                'itemEnabled': true,
              },
              {
                'itemName': '1280x720',
                'itemValue': '1280x720',
                'itemEnabled': true,
              },
              {
                'itemName': '3840x2160',
                'itemValue': '3840x2160',
                'itemEnabled': true,
              },
            ],
          };
        if (data['propertyName'] == 'frame_interval')
          return {
            'propertyItems': [
              {'itemName': 'Match output', 'itemValue': 0, 'itemEnabled': true},
              {'itemName': '30', 'itemValue': 333333, 'itemEnabled': true},
              {
                'itemName': '60',
                'itemValue': 166667,
                'itemEnabled':
                    inputs[data['inputName']]!['settings']['resolution'] ==
                    '1280x720',
              },
            ],
          };
        if (data['propertyName'] == 'video_format')
          return {
            'propertyItems': [
              {'itemName': 'Any', 'itemValue': 0, 'itemEnabled': true},
              {'itemName': 'MJPEG', 'itemValue': 11, 'itemEnabled': true},
            ],
          };
        final mic = data['propertyName'] == 'device_id';
        return {
          'propertyItems': [
            if (mic) ...[
              {
                'itemName': 'Default',
                'itemValue': 'default',
                'itemEnabled': true,
              },
              {
                'itemName': 'USB microphone',
                'itemValue': 'mic-device-1',
                'itemEnabled': true,
              },
            ] else ...[
              {
                'itemName': 'Game',
                'itemValue': 'Game:game-class:game.exe',
                'itemEnabled': true,
              },
              {
                'itemName': 'Voice chat',
                'itemValue': 'Voice:chat-class:chat.exe',
                'itemEnabled': true,
              },
              {
                'itemName': 'Music',
                'itemValue': 'Music:music-class:music.exe',
                'itemEnabled': true,
              },
            ],
          ],
        };
      case 'GetSourceFilterKindList':
        return {
          'sourceFilterKinds': [
            'compressor_filter',
            'limiter_filter',
            'noise_suppress_filter_v2',
          ],
        };
      case 'GetSourceFilterDefaultSettings':
        return {
          'defaultFilterSettings': {'method': 'rnnoise'},
        };
      case 'GetSourceFilterList':
        return {
          'filters': [
            for (final name in (filters[data['sourceName']] ?? {}).keys)
              {'filterName': name},
          ],
        };
      case 'CreateSourceFilter':
        (filters[data['sourceName'] as String] ??= {})[data['filterName']
            as String] = {
          'kind': data['filterKind'],
          'settings': data['filterSettings'],
        };
        return {};
      case 'SetSourceFilterSettings':
        filters[data['sourceName']]![data['filterName']]!['settings'] =
            data['filterSettings'];
        return {};
      case 'SetSourceFilterEnabled':
        filters[data['sourceName']]![data['filterName']]!['enabled'] =
            data['filterEnabled'];
        return {};
      case 'SetProfileParameter':
        profileParameters[data['parameterName'] as String] =
            data['parameterValue'] as String;
        return {};
      case 'GetProfileParameter':
        return {
          'parameterValue': data['parameterName'] == 'RecEncoder'
              ? 'obs_nvenc_h264_tex'
              : profileParameters[data['parameterName']],
        };
      case 'GetProfileList':
        return {
          'profiles': ['capture-standard', 'capture-high', 'capture-best'],
          'currentProfileName': profile,
        };
      case 'SetCurrentProfile':
        profile = data['profileName'] as String;
        return {};
      case 'GetVideoSettings':
        return {
          'baseWidth': 1920,
          'baseHeight': 1080,
          'outputWidth': 1920,
          'outputHeight': 1080,
          'fpsNumerator': 60,
          'fpsDenominator': 1,
        };
      case 'GetStats':
        return {
          'cpuUsage': 12.5,
          'memoryUsage': 240,
          'activeFps': 60,
          'averageFrameRenderTime': 1.5,
          'renderSkippedFrames': 0,
          'renderTotalFrames': 600,
          'outputSkippedFrames': 0,
          'outputTotalFrames': 600,
        };
      case 'GetSourceScreenshot':
        return {'imageData': 'data:image/png;base64,AQID'};
      default:
        return {};
    }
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
