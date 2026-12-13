import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'obs_client.dart';

enum WindowsSourceKind {
  game,
  window,
  display,
  captureCard,
  microphone,
  applicationAudio,
}

class WindowsSourceChoice {
  final WindowsSourceKind kind;
  final String label;
  final Object value;
  const WindowsSourceChoice(this.kind, this.label, this.value);
  String get stableId => '${kind.name}:$value';
}

class ObsCaptureCardFormat {
  final String sourceId;
  final int index, width, height, frameInterval100ns, videoFormat;
  final String pixelFormat;
  const ObsCaptureCardFormat({
    required this.sourceId,
    required this.index,
    required this.width,
    required this.height,
    required this.frameInterval100ns,
    required this.videoFormat,
    required this.pixelFormat,
  });
  double get fps => 10000000 / frameInterval100ns;
  String get id => '$sourceId:$width:$height:$frameInterval100ns:$videoFormat';
  Map<String, dynamic> toJson() => {
    'id': id,
    'index': index,
    'width': width,
    'height': height,
    'frameInterval100ns': frameInterval100ns,
    'fps': fps,
    'videoFormat': videoFormat,
    'pixelFormat': pixelFormat,
    'capabilityEvidence': 'DirectShow driver properties',
    'hardwareVerified': false,
  };
}

class ObsCaptureCardAudioChoice {
  final String name, value;
  final bool embedded;
  const ObsCaptureCardAudioChoice({
    required this.name,
    required this.value,
    this.embedded = false,
  });
  String get id => embedded ? 'embedded' : value;
}

class ObsCaptureCardAudioState {
  final bool checked, configured, customInput;
  const ObsCaptureCardAudioState({
    required this.checked,
    required this.configured,
    required this.customInput,
  });
  Map<String, dynamic> toJson() => {
    'checked': checked,
    'configured': configured,
    'customInput': customInput,
    'hardwareVerified': false,
    'evidence': 'native libobs audio route; test with the live audio meter',
  };
}

/// Uses source properties from the pinned OBS plugins. Only this app's isolated
/// scene and inputs are touched. Newly enumerated inputs are disabled.
class ObsSourceManager {
  static const sceneName = 'recording-workspace';
  final ObsClient client;
  ObsSourceManager(this.client);
  String _name(WindowsSourceKind kind) => 'recording-workspace-${kind.name}';
  String _kind(WindowsSourceKind kind) => switch (kind) {
    WindowsSourceKind.game => 'game_capture',
    WindowsSourceKind.window => 'window_capture',
    WindowsSourceKind.display => 'monitor_capture',
    WindowsSourceKind.captureCard => 'dshow_input',
    WindowsSourceKind.microphone => 'wasapi_input_capture',
    WindowsSourceKind.applicationAudio => 'wasapi_process_output_capture',
  };
  String _property(WindowsSourceKind kind) => switch (kind) {
    WindowsSourceKind.display => 'monitor_id',
    WindowsSourceKind.captureCard => 'video_device_id',
    WindowsSourceKind.microphone => 'device_id',
    _ => 'window',
  };
  bool _audio(WindowsSourceKind kind) =>
      kind == WindowsSourceKind.microphone ||
      kind == WindowsSourceKind.applicationAudio;

  /// Recovers only the actual enabled app-owned program source. This path is
  /// deliberately read-only and safe while OBS is recording after a UI restart.
  /// Unknown/ambiguous scenes, sources and settings never become a replacement.
  Future<WindowsSourceChoice?> selectedSource() async {
    final program = await client.request('GetCurrentProgramScene');
    if (program['currentProgramSceneName'] != sceneName) return null;
    final response = await client.request('GetSceneItemList', {
      'sceneName': sceneName,
    });
    final items = response['sceneItems'];
    if (items is! List || items.length > 512) return null;
    final videoKinds = WindowsSourceKind.values.where((kind) => !_audio(kind));
    final owned = {for (final kind in videoKinds) _name(kind): kind};
    final enabled = items.whereType<Map>().where(
      (item) => item['sceneItemEnabled'] == true,
    );
    // Do not claim a single safe source when another capture feed is also live.
    if (enabled.any((item) {
      final inputKind = item['inputKind'];
      return inputKind is String &&
          videoKinds.any((kind) => _matchesKind(inputKind, kind)) &&
          !owned.containsKey(item['sourceName']);
    })) {
      return null;
    }
    final selected = enabled
        .where((item) => owned.containsKey(item['sourceName']))
        .toList();
    if (selected.length != 1) return null;
    final row = selected.single;
    final kind = owned[row['sourceName']]!;
    final rowKind = row['inputKind'];
    if (row['isGroup'] == true ||
        (rowKind != null &&
            (rowKind is! String || !_matchesKind(rowKind, kind)))) {
      return null;
    }
    Map<String, dynamic> settings;
    String inputKindForComparison;
    try {
      final input = await client.request('GetInputSettings', {
        'inputName': _name(kind),
      });
      final inputKind = input['inputKind'];
      final raw = input['inputSettings'];
      if (inputKind is! String ||
          !_matchesKind(inputKind, kind) ||
          raw is! Map) {
        return null;
      }
      inputKindForComparison = inputKind;
      settings = Map<String, dynamic>.from(raw);
    } on ObsException catch (error) {
      if (error.code == 600) return null; // Source vanished between reads.
      rethrow;
    }
    final value = settings[_property(kind)];
    if (value is! String ||
        value.isEmpty ||
        value.length > 8192 ||
        value == 'default' ||
        RegExp(r'[\x00-\x1f]').hasMatch(value)) {
      return null;
    }
    if ((kind == WindowsSourceKind.game &&
            settings['capture_mode'] != 'window') ||
        ({WindowsSourceKind.game, WindowsSourceKind.window}.contains(kind) &&
            settings['priority'] != 1)) {
      return null;
    }
    var label = switch (kind) {
      WindowsSourceKind.game => 'Selected game',
      WindowsSourceKind.window => 'Selected window',
      WindowsSourceKind.display => 'Selected display',
      _ => 'Selected capture device',
    };
    try {
      // Direct property metadata read; never discover(), create, activate or set.
      final choices = await client.propertyItems(_name(kind), _property(kind));
      final match = choices.where((item) => item['itemValue'] == value);
      if (match.length == 1) {
        final name = match.single['itemName'];
        if (name is String &&
            name.trim().isNotEmpty &&
            name.length <= 300 &&
            !RegExp(r'[\x00-\x1f]').hasMatch(name)) {
          label = name;
        }
      }
    } on ObsException catch (error) {
      if (error.code != 600) rethrow;
    }
    // A concurrent scene change makes this observation stale, not a selection.
    if ((await client.request(
          'GetCurrentProgramScene',
        ))['currentProgramSceneName'] !=
        sceneName) {
      return null;
    }
    final finalScene = await client.request('GetSceneItemList', {
      'sceneName': sceneName,
    });
    final finalItems = finalScene['sceneItems'];
    if (finalItems is! List || finalItems.length > 512) return null;
    final finalSelected = finalItems
        .whereType<Map>()
        .where(
          (item) =>
              item['sceneItemEnabled'] == true &&
              owned.containsKey(item['sourceName']),
        )
        .toList();
    if (finalSelected.length != 1 ||
        finalSelected.single['sourceName'] != _name(kind) ||
        finalSelected.single['isGroup'] == true ||
        finalItems.whereType<Map>().any((item) {
          final type = item['inputKind'];
          return item['sceneItemEnabled'] == true &&
              type is String &&
              videoKinds.any((kind) => _matchesKind(type, kind)) &&
              !owned.containsKey(item['sourceName']);
        }))
      return null;
    Map<String, dynamic> finalInput;
    try {
      finalInput = await client.request('GetInputSettings', {
        'inputName': _name(kind),
      });
    } on ObsException catch (error) {
      if (error.code == 600) return null;
      rethrow;
    }
    final finalSettings = finalInput['inputSettings'];
    if (finalInput['inputKind'] != inputKindForComparison ||
        finalSettings is! Map ||
        finalSettings[_property(kind)] != value ||
        finalSettings['capture_mode'] != settings['capture_mode'] ||
        finalSettings['priority'] != settings['priority'])
      return null;
    return WindowsSourceChoice(kind, label, value);
  }

  bool _matchesKind(String actual, WindowsSourceKind kind) {
    final expected = _kind(kind);
    return actual == expected ||
        (actual.startsWith(expected) &&
            RegExp(
              r'^_v[1-9][0-9]*$',
            ).hasMatch(actual.substring(expected.length)));
  }

  Future<int> _ensureInput(WindowsSourceKind kind) async {
    final scenes = (await client.request('GetSceneList'))['scenes'] as List;
    if (!scenes.any((scene) => scene['sceneName'] == sceneName)) {
      await client.request('CreateScene', {'sceneName': sceneName});
    }
    final name = _name(kind);
    final inputs = await client.inputs();
    if (!inputs.any((input) => input['inputName'] == name)) {
      final kinds = await client.inputKinds();
      final matching = kinds.where(
        (value) => value == _kind(kind) || value.startsWith('${_kind(kind)}_v'),
      );
      if (matching.isEmpty)
        throw ObsException(
          'This OBS installation does not support ${kind.name} capture.',
        );
      final result = await client.request('CreateInput', {
        'sceneName': sceneName,
        'inputName': name,
        'inputKind': matching.first,
        'sceneItemEnabled': false,
        'inputSettings': {
          _property(kind): '', 'capture_audio': false,
          if (kind == WindowsSourceKind.captureCard) ...{
            'active': false,
            'deactivate_when_not_showing': true,
          },
          if (kind == WindowsSourceKind.game) 'capture_mode': 'window',
          // Match the selected window title; avoid executable/class fallback.
          if ({
            WindowsSourceKind.game,
            WindowsSourceKind.window,
            WindowsSourceKind.applicationAudio,
          }.contains(kind))
            'priority': 1,
        },
      });
      return result['sceneItemId'] as int;
    }
    return (await client.request('GetSceneItemId', {
          'sceneName': sceneName,
          'sourceName': name,
        }))['sceneItemId']
        as int;
  }

  /// OBS may initialise global desktop/mic defaults on a fresh profile. Silence
  /// those; only explicitly selected app-owned inputs may reach recording tracks.
  Future<void> silenceDefaultAudio() async {
    final special = await client.request('GetSpecialInputs');
    for (final name in special.values.whereType<String>()) {
      if (name.isNotEmpty) {
        await client.request('SetInputMute', {
          'inputName': name,
          'inputMuted': true,
        });
      }
    }
  }

  Future<List<WindowsSourceChoice>> discover(WindowsSourceKind kind) async {
    await _ensureInput(kind);
    final items = await client.propertyItems(_name(kind), _property(kind));
    return [
      for (final item in items)
        if (item['itemEnabled'] == true &&
            item['itemValue'] != null &&
            item['itemValue'].toString().isNotEmpty &&
            // A default audio device is unstable and must not replace a lost mic.
            item['itemValue'] != 'default')
          WindowsSourceChoice(
            kind,
            item['itemName'] as String,
            item['itemValue'] as Object,
          ),
    ];
  }

  Future<bool> available(WindowsSourceChoice choice) async {
    final choices = await discover(choice.kind);
    if (!choices.any((item) => item.value == choice.value)) return false;
    if ({
      WindowsSourceKind.game,
      WindowsSourceKind.window,
      WindowsSourceKind.applicationAudio,
    }.contains(choice.kind)) {
      // OBS TITLE priority compares titles, not a stable HWND. Refuse ambiguous
      // identical serialized titles rather than capturing another listed window.
      final title = choice.value.toString().split(':').first;
      if (choices
              .where((item) => item.value.toString().split(':').first == title)
              .length !=
          1) {
        return false;
      }
    }
    return true;
  }

  /// Enumerate only after the user explicitly chooses this device. Never opens
  /// hardware while probing: native DirectShow active=false is enforced. OBS
  /// source_properties applies the current dependent resolution/FPS callbacks.
  /// Returns genuine driver-advertised combinations, not physical qualification.
  Future<List<ObsCaptureCardFormat>> cardFormats(
    WindowsSourceChoice choice,
  ) async {
    if (choice.kind != WindowsSourceKind.captureCard)
      throw ArgumentError('Choose a DirectShow capture device.');
    await client.connect();
    final state = await client.refreshState();
    if (state.recording || state.streaming)
      throw const ObsException(
        'Stop capture before checking capture-card formats.',
      );
    if (!await available(choice))
      throw const ObsException('Your capture device is unavailable.');
    await _ensureInput(choice.kind);
    final name = _name(choice.kind);
    final current = await client.request('GetInputSettings', {
      'inputName': name,
    });
    final saved = Map<String, dynamic>.from(current['inputSettings'] as Map);
    final inputKind = current['inputKind'] as String? ?? 'dshow_input';
    final defaults = Map<String, dynamic>.from(
      (await client.request('GetInputDefaultSettings', {
            'inputKind': inputKind,
          }))['defaultInputSettings']
          as Map,
    );
    final wasActive = saved['active'] ?? defaults['active'] ?? true;
    final automaticFormat = defaults['video_format'];
    if (automaticFormat is! num)
      throw const ObsException(
        'Capture-card video format defaults are unavailable.',
      );
    if (wasActive == true)
      await client.request('PressInputPropertiesButton', {
        'inputName': name,
        'propertyName': 'activate',
      });
    final modes = <Map<String, dynamic>>[];
    try {
      await client.request('SetInputSettings', {
        'inputName': name,
        'overlay': true,
        'inputSettings': {
          'video_device_id': choice.value,
          'active': false,
          'deactivate_when_not_showing': true,
          'res_type': 1,
          'video_format': automaticFormat,
        },
      });
      final resolutions = (await client.propertyItems(name, 'resolution'))
          .where(
            (item) =>
                item['itemEnabled'] == true && item['itemValue'] is String,
          )
          .toList();
      for (final item in resolutions.take(32)) {
        final match = RegExp(
          r'^(\d+)x(\d+)$',
        ).firstMatch(item['itemValue'] as String);
        if (match == null) continue;
        final width = int.parse(match[1]!), height = int.parse(match[2]!);
        if (width < 160 || height < 120 || width > 1920 || height > 1080)
          continue;
        await client.request('SetInputSettings', {
          'inputName': name,
          'overlay': true,
          'inputSettings': {
            'resolution': item['itemValue'],
            'res_type': 1,
            'video_format': automaticFormat,
            'frame_interval': defaults['frame_interval'] ?? 0,
          },
        });
        final intervals = await client.propertyItems(name, 'frame_interval');
        for (final rate in intervals.where(
          (value) => value['itemEnabled'] == true && value['itemValue'] is num,
        )) {
          final interval = (rate['itemValue'] as num).toInt();
          if (interval <= 0 ||
              10000000 / interval < 15 ||
              10000000 / interval > 60.01)
            continue;
          await client.request('SetInputSettings', {
            'inputName': name,
            'overlay': true,
            'inputSettings': {
              'frame_interval': interval,
              'video_format': automaticFormat,
            },
          });
          final pixels = (await client.propertyItems(name, 'video_format'))
              .where(
                (value) =>
                    value['itemEnabled'] == true && value['itemValue'] is num,
              )
              .toList();
          if (pixels.isEmpty) continue;
          const preferred = [
            'MJPEG',
            'NV12',
            'YUY2',
            'I420',
            'H264',
            'ARGB',
            'XRGB',
          ];
          pixels.sort((a, b) {
            final ai = preferred.indexOf(a['itemName'] as String),
                bi = preferred.indexOf(b['itemName'] as String);
            return (ai < 0 ? 100 : ai).compareTo(bi < 0 ? 100 : bi);
          });
          final pixel = pixels.first;
          await client.request('SetInputSettings', {
            'inputName': name,
            'overlay': true,
            'inputSettings': {
              'video_format': pixel['itemValue'],
              'frame_interval': interval,
            },
          });
          if (!(await client.propertyItems(name, 'frame_interval')).any(
            (value) =>
                value['itemEnabled'] == true && value['itemValue'] == interval,
          ))
            continue;
          modes.add({
            'width': width,
            'height': height,
            'interval': interval,
            'format': (pixel['itemValue'] as num).toInt(),
            'pixel': pixel['itemName'] as String,
          });
        }
      }
    } finally {
      await client.request('SetInputSettings', {
        'inputName': name,
        'inputSettings': saved,
        'overlay': false,
      });
      if (wasActive == true)
        await client.request('PressInputPropertiesButton', {
          'inputName': name,
          'propertyName': 'activate',
        });
    }
    modes.sort((a, b) {
      final area = ((b['width'] as int) * (b['height'] as int)).compareTo(
        (a['width'] as int) * (a['height'] as int),
      );
      return area != 0
          ? area
          : (a['interval'] as int).compareTo(b['interval'] as int);
    });
    return [
      for (var i = 0; i < modes.length; i++)
        ObsCaptureCardFormat(
          sourceId: choice.stableId,
          index: i,
          width: modes[i]['width'] as int,
          height: modes[i]['height'] as int,
          frameInterval100ns: modes[i]['interval'] as int,
          videoFormat: modes[i]['format'] as int,
          pixelFormat: modes[i]['pixel'] as String,
        ),
    ];
  }

  Future<void> selectCardFormat(
    WindowsSourceChoice choice,
    ObsCaptureCardFormat format,
  ) => select(choice, cardFormat: format);

  /// Audio devices are enumerated by the actual DirectShow audio_device_id
  /// property. No name matching or default-microphone substitution is performed.
  Future<List<ObsCaptureCardAudioChoice>> cardAudioChoices(
    WindowsSourceChoice choice, {
    File? nativeStateFile,
  }) async {
    if (choice.kind != WindowsSourceKind.captureCard)
      throw ArgumentError('Choose a capture device.');
    final selected =
        (await client.request('GetInputSettings', {
              'inputName': _name(choice.kind),
            }))['inputSettings']
            as Map;
    if (selected['video_device_id'] != choice.value)
      throw const ObsException(
        'Select your capture device before choosing its audio input.',
      );
    final result = <ObsCaptureCardAudioChoice>[];
    if (nativeStateFile != null) {
      final state = await cardAudioState(
        choice,
        nativeStateFile: nativeStateFile,
      );
      if (state.configured && !state.customInput)
        result.add(
          const ObsCaptureCardAudioChoice(
            name: 'Capture device’s own audio',
            value: '',
            embedded: true,
          ),
        );
    }
    try {
      for (final item in await client.propertyItems(
        _name(choice.kind),
        'audio_device_id',
      )) {
        if (item['itemEnabled'] == true &&
            item['itemValue'] is String &&
            (item['itemValue'] as String).isNotEmpty &&
            item['itemValue'] != 'default') {
          result.add(
            ObsCaptureCardAudioChoice(
              name: item['itemName'] as String,
              value: item['itemValue'] as String,
            ),
          );
        }
      }
    } on ObsException catch (error) {
      if (error.code != 600)
        rethrow; // Some video devices expose no audio list.
    }
    return result;
  }

  Future<void> selectCardAudio(
    WindowsSourceChoice choice,
    ObsCaptureCardAudioChoice audio,
  ) async {
    await client.connect();
    final state = await client.refreshState();
    if (state.recording || state.streaming)
      throw const ObsException(
        'Stop capture before changing the capture-device audio route.',
      );
    if (!audio.embedded &&
        !(await cardAudioChoices(
          choice,
        )).any((item) => item.value == audio.value)) {
      throw const ObsException(
        'The selected capture-device audio input is unavailable.',
      );
    }
    await client.request('SetInputSettings', {
      'inputName': _name(choice.kind),
      'overlay': true,
      'inputSettings': {
        'audio_output_mode': 0,
        'use_custom_audio_device': !audio.embedded,
        'audio_device_id': audio.embedded ? '' : audio.value,
      },
    });
  }

  /// Native source_audio_active is read from a local, recent, device-ID-matched
  /// OBS state file. Video support alone NEVER sets this to configured=true.
  /// It establishes accepted routing, not audible content or physical validation.
  Future<ObsCaptureCardAudioState> cardAudioState(
    WindowsSourceChoice choice, {
    required File nativeStateFile,
  }) async {
    const unknown = ObsCaptureCardAudioState(
      checked: false,
      configured: false,
      customInput: false,
    );
    if (!await nativeStateFile.exists()) return unknown;
    if (DateTime.now()
                .difference(await nativeStateFile.lastModified())
                .inMilliseconds
                .abs() >
            3500 ||
        await nativeStateFile.length() > 65536)
      return unknown;
    try {
      final data =
          jsonDecode(await nativeStateFile.readAsString())
              as Map<String, dynamic>;
      final current =
          (await client.request('GetInputSettings', {
                'inputName': _name(choice.kind),
              }))['inputSettings']
              as Map;
      final custom = current['use_custom_audio_device'] == true;
      if (data['schemaVersion'] != 1 ||
          data['videoDeviceId'] != choice.value ||
          current['video_device_id'] != choice.value ||
          data['customAudio'] != custom ||
          (custom && data['audioDeviceId'] != current['audio_device_id']))
        return unknown;
      return ObsCaptureCardAudioState(
        checked: true,
        configured:
            data['audioConfigured'] == true && data['sourceShowing'] == true,
        customInput: custom,
      );
    } on FormatException {
      return unknown;
    }
  }

  /// Explicitly chosen video, mic, and process audio use separate inputs. Game
  /// and window source embedded audio capture is disabled to prevent doubling.
  Future<void> select(
    WindowsSourceChoice choice, {
    Set<int>? audioTracks,
    ObsCaptureCardFormat? cardFormat,
  }) async {
    await client.connect();
    if ((await client.refreshState()).recording || client.state!.streaming) {
      throw const ObsException(
        'Stop recording and streaming before changing sources.',
      );
    }
    if (choice.kind == WindowsSourceKind.captureCard) {
      if (cardFormat == null ||
          !(await cardFormats(
            choice,
          )).any((mode) => mode.id == cardFormat.id)) {
        throw const ObsException(
          'Choose a supported capture-card resolution and frame rate before recording.',
        );
      }
    }
    await silenceDefaultAudio();
    if (!await available(choice))
      throw const ObsException(
        'Your selected source is unavailable. Choose a replacement.',
      );
    final itemId = await _ensureInput(choice.kind);
    if (!_audio(choice.kind)) {
      final items =
          (await client.request('GetSceneItemList', {
                'sceneName': sceneName,
              }))['sceneItems']
              as List;
      for (final item in items) {
        final source = item['sourceName'] as String;
        if (WindowsSourceKind.values
            .where((kind) => !_audio(kind))
            .any((kind) => _name(kind) == source)) {
          await client.request('SetSceneItemEnabled', {
            'sceneName': sceneName,
            'sceneItemId': item['sceneItemId'],
            'sceneItemEnabled': false,
          });
        }
      }
    }
    await client.request('SetInputSettings', {
      'inputName': _name(choice.kind),
      'inputSettings': {
        _property(choice.kind): choice.value,
        if (cardFormat != null) ...{
          'res_type': 1,
          'resolution': '${cardFormat.width}x${cardFormat.height}',
          'frame_interval': cardFormat.frameInterval100ns,
          'video_format': cardFormat.videoFormat,
          'audio_output_mode': 0,
          'use_custom_audio_device': false,
          'audio_device_id': '',
          'deactivate_when_not_showing': true,
        },
      },
      'overlay': true,
    });
    final routedTracks =
        audioTracks ??
        switch (choice.kind) {
          WindowsSourceKind.microphone => {1, 3},
          WindowsSourceKind.applicationAudio => {1, 4},
          WindowsSourceKind.captureCard => {1, 2},
          _ => null,
        };
    if (routedTracks != null) {
      await client.setAudioTracks(_name(choice.kind), routedTracks);
    }
    if (!_audio(choice.kind)) {
      final video = await client.request('GetVideoSettings');
      await client.request('SetSceneItemTransform', {
        'sceneName': sceneName,
        'sceneItemId': itemId,
        'sceneItemTransform': {
          'positionX': 0.0,
          'positionY': 0.0,
          'alignment': 5,
          'boundsType': 'OBS_BOUNDS_SCALE_INNER',
          'boundsAlignment': 0,
          'boundsWidth': video['baseWidth'],
          'boundsHeight': video['baseHeight'],
        },
      });
    }
    await client.request('SetSceneItemEnabled', {
      'sceneName': sceneName,
      'sceneItemId': itemId,
      'sceneItemEnabled': true,
    });
    await client.request('SetCurrentProgramScene', {'sceneName': sceneName});
    if (cardFormat != null) {
      final settings =
          (await client.request('GetInputSettings', {
                'inputName': _name(choice.kind),
              }))['inputSettings']
              as Map;
      if (settings['active'] != true)
        await client.request('PressInputPropertiesButton', {
          'inputName': _name(choice.kind),
          'propertyName': 'activate',
        });
      // Video selection is not consent to an unverified audio route. The mixer
      // explicitly enables it after user selection/native route confirmation.
      await client.request('SetInputMute', {
        'inputName': _name(choice.kind),
        'inputMuted': true,
      });
      var sizeMatched = false;
      for (var attempt = 0; attempt < 20; attempt++) {
        final transform =
            (await client.request('GetSceneItemTransform', {
                  'sceneName': sceneName,
                  'sceneItemId': itemId,
                }))['sceneItemTransform']
                as Map;
        if (transform['sourceWidth'] == cardFormat.width &&
            transform['sourceHeight'] == cardFormat.height) {
          sizeMatched = true;
          break;
        }
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
      if (!sizeMatched) {
        await disable(choice.kind);
        throw const ObsException(
          'Your capture device did not deliver the selected resolution. Check its signal or choose another supported mode.',
        );
      }
    }
  }

  Future<void> disable(WindowsSourceKind kind) async {
    final id = await _ensureInput(kind);
    await client.request('SetSceneItemEnabled', {
      'sceneName': sceneName,
      'sceneItemId': id,
      'sceneItemEnabled': false,
    });
  }
}
