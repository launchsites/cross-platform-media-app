import 'dart:async';
import 'dart:math' as math;
import 'obs_client.dart';
import 'sources.dart';

enum ObsAudioSlot { game, microphone, voiceChat, additional1, additional2 }

class ObsAudioChoice {
  final ObsAudioSlot slot;
  final String name, value;
  const ObsAudioChoice({
    required this.slot,
    required this.name,
    required this.value,
  });
  String get id => '${slot.name}:$value';
  Map<String, dynamic> toJson() => {
    'slot': slot.name,
    'id': id,
    'name': name,
    'value': value,
  };
}

class ObsAudioLevels {
  final ObsAudioSlot slot;
  final double rms, peak, inputPeak;
  const ObsAudioLevels(this.slot, this.rms, this.peak, this.inputPeak);
  double get peakDb =>
      peak <= 0 ? -120 : math.max(-120, 20 * math.log(peak) / math.ln10);
  bool get clipping => peak >= 1;
  Map<String, dynamic> toJson() => {
    'slot': slot.name,
    'rms': rms,
    'peak': peak,
    'inputPeak': inputPeak,
    'peakDb': peakDb,
    'clipping': clipping,
  };
  static List<ObsAudioLevels> fromEvent(
    ObsEvent event, {
    String? externalGameplaySource,
  }) {
    if (event.type != 'InputVolumeMeters') return const [];
    final result = <ObsAudioSlot, ObsAudioLevels>{};
    for (final raw in (event.data['inputs'] as List? ?? const [])) {
      if (raw is! Map) continue;
      final matching = ObsAudioSlot.values.where(
        (slot) => ObsAudioMixer.sourceName(slot) == raw['inputName'],
      );
      final slot = matching.isEmpty
          ? (raw['inputName'] ==
                    (externalGameplaySource ??
                        'recording-workspace-captureCard')
                ? ObsAudioSlot.game
                : null)
          : matching.first;
      if (slot == null) continue;
      var rms = 0.0, peak = 0.0, inputPeak = 0.0;
      for (final channel in (raw['inputLevelsMul'] as List? ?? const [])) {
        if (channel is! List ||
            channel.length < 3 ||
            channel.take(3).any((v) => v is! num || !v.toDouble().isFinite))
          continue;
        // Pinned OBS callback tuples: RMS after gain, peak after gain, input peak.
        rms = math.max(rms, (channel[0] as num).toDouble());
        peak = math.max(peak, (channel[1] as num).toDouble());
        inputPeak = math.max(inputPeak, (channel[2] as num).toDouble());
      }
      final previous = result[slot];
      result[slot] = ObsAudioLevels(
        slot,
        math.max(rms, previous?.rms ?? 0),
        math.max(peak, previous?.peak ?? 0),
        math.max(inputPeak, previous?.inputPeak ?? 0),
      );
    }
    return result.values.toList();
  }
}

/// Read-only observations from an already configured owned OBS input. Device
/// availability and track routing do not prove that physical audio is arriving.
class ObsRecoveredAudioSource {
  final ObsAudioSlot slot;
  final String inputName;
  final ObsAudioChoice? choice;
  final bool muted, available, external;
  final Set<int> tracks;
  final double? volumeDb;
  ObsRecoveredAudioSource({
    required this.slot,
    required this.inputName,
    required this.choice,
    required this.muted,
    required this.available,
    required this.external,
    required Set<int> tracks,
    this.volumeDb,
  }) : tracks = Set.unmodifiable(tracks);
  Map<String, dynamic> toJson() => {
    'slot': slot.name,
    'inputName': inputName,
    'choice': choice?.toJson(),
    'muted': muted,
    'enabled': !muted,
    'available': available,
    'external': external,
    'tracks': tracks.toList()..sort(),
    'volumeDb': volumeDb,
  };
}

class ObsAudioProcessing {
  final bool noiseSuppression, speechCompression, limiting, duckGame;
  final double microphoneGainDb, voiceGainDb, gameGainDb;
  const ObsAudioProcessing({
    this.noiseSuppression = false,
    this.speechCompression = true,
    this.limiting = true,
    this.duckGame = false,
    this.microphoneGainDb = -3,
    this.voiceGainDb = -3,
    this.gameGainDb = -9,
  });
}

/// Independent OBS application captures, one source per explicit slot. Track1 is
/// the default mixed player track; tracks2..6 preserve the routed source audio.
class ObsAudioMixer {
  final ObsClient client;
  final void Function(Object error) onError;
  final Map<ObsAudioSlot, ObsAudioChoice> _selected = {};
  final _meters = StreamController<List<ObsAudioLevels>>.broadcast();
  final Set<ObsAudioSlot> _missing = {};
  final Set<ObsAudioSlot> _disabled = {};
  String? _externalGameplaySource;
  StreamSubscription<ObsEvent>? _subscription;
  ObsAudioProcessing processing = const ObsAudioProcessing();
  ObsAudioMixer(this.client, {required this.onError});
  static String sourceName(ObsAudioSlot slot) => 'recording-audio-${slot.name}';
  static int isolatedTrack(ObsAudioSlot slot) => slot.index + 2;
  Stream<List<ObsAudioLevels>> get meters => _meters.stream;
  Map<ObsAudioSlot, ObsAudioChoice> get selected => Map.unmodifiable(_selected);
  String _kind(ObsAudioSlot slot) => slot == ObsAudioSlot.microphone
      ? 'wasapi_input_capture'
      : 'wasapi_process_output_capture';
  String _property(ObsAudioSlot slot) =>
      slot == ObsAudioSlot.microphone ? 'device_id' : 'window';

  /// Recover supervision after Flutter relaunch while OBS keeps recording.
  /// Reads exact owned inputs and actual native settings/mute/tracks only. This
  /// must never call _ensure/select/applyProcessing or change the active output.
  /// External gameplay audio is adopted only when the bridge independently
  /// confirms the actual selected DirectShow source in the native program scene.
  Future<List<ObsRecoveredAudioSource>> recoverConfiguredSources({
    String? confirmedExternalGameplaySource,
  }) async {
    final inputs = await client.inputs();
    if (inputs.length > 512)
      throw const ObsException(
        'The recording engine returned too many inputs to recover safely.',
      );
    final selected = <ObsAudioSlot, ObsAudioChoice>{};
    final disabled = <ObsAudioSlot>{};
    final missing = <ObsAudioSlot>{};
    final recovered = <ObsRecoveredAudioSource>[];
    for (final slot in ObsAudioSlot.values) {
      final name = sourceName(slot);
      final matching = inputs
          .where((input) => input['inputName'] == name)
          .toList();
      if (matching.isEmpty) continue;
      if (matching.length != 1 ||
          !_matchesRecoveryKind(matching.single['inputKind'], _kind(slot))) {
        onError(
          ObsException(
            'The owned ${slot.name} audio input has an unexpected native type. Existing recording was preserved.',
          ),
        );
        continue;
      }
      try {
        final native = await client.request('GetInputSettings', {
          'inputName': name,
        });
        if (!_matchesRecoveryKind(native['inputKind'], _kind(slot)))
          throw const ObsException(
            'An owned audio input changed type during recovery.',
          );
        final settings = native['inputSettings'];
        final value = settings is Map ? settings[_property(slot)] : null;
        if (value is! String ||
            value.isEmpty ||
            value == 'default' ||
            value.length > 4096)
          throw const ObsException(
            'An active audio input uses an unknown or system-default selection. Choose a specific input when recording stops.',
          );
        final items = await client.propertyItems(name, _property(slot));
        if (items.length > 4096)
          throw const ObsException(
            'The recording engine returned too many audio choices.',
          );
        final exact = items
            .where(
              (item) =>
                  item['itemValue'] == value && item['itemEnabled'] == true,
            )
            .toList();
        var available = exact.length == 1;
        if (slot != ObsAudioSlot.microphone && available) {
          final title = value.split(':').first;
          available =
              items
                  .where(
                    (item) =>
                        item['itemEnabled'] == true &&
                        item['itemValue'] is String &&
                        (item['itemValue'] as String).split(':').first == title,
                  )
                  .length ==
              1;
        }
        final label =
            exact.length == 1 &&
                exact.single['itemName'] is String &&
                (exact.single['itemName'] as String).trim().isNotEmpty
            ? exact.single['itemName'] as String
            : 'Previously selected ${slot.name}';
        final choice = ObsAudioChoice(slot: slot, name: label, value: value);
        final state = await _readRecoveredState(
          slot,
          name,
          choice: choice,
          available: available,
          external: false,
        );
        selected[slot] = choice;
        if (state.muted) disabled.add(slot);
        if (!available) missing.add(slot);
        recovered.add(state);
        if (!available)
          onError(
            ObsException(
              'Your selected ${slot.name} audio input is unavailable or ambiguous. The active recording was not changed.',
            ),
          );
      } catch (error) {
        if (!client.connected) rethrow;
        onError(
          error is ObsException
              ? error
              : ObsException(
                  'The ${slot.name} audio configuration could not be recovered. Existing recording was preserved.',
                ),
        );
      }
    }
    String? external;
    if (confirmedExternalGameplaySource != null) {
      final matching = inputs
          .where(
            (input) => input['inputName'] == confirmedExternalGameplaySource,
          )
          .toList();
      if (confirmedExternalGameplaySource.isEmpty ||
          confirmedExternalGameplaySource.length > 1024 ||
          matching.length != 1 ||
          !_matchesRecoveryKind(matching.single['inputKind'], 'dshow_input')) {
        onError(
          const ObsException(
            'The confirmed gameplay audio input is unavailable or has a different native type. Existing recording was preserved.',
          ),
        );
      } else {
        try {
          final native = await client.request('GetInputSettings', {
            'inputName': confirmedExternalGameplaySource,
          });
          if (!_matchesRecoveryKind(native['inputKind'], 'dshow_input'))
            throw const ObsException(
              'The gameplay capture input changed during recovery.',
            );
          final state = await _readRecoveredState(
            ObsAudioSlot.game,
            confirmedExternalGameplaySource,
            choice: null,
            available: true,
            external: true,
          );
          final processGame = recovered
              .where((item) => item.slot == ObsAudioSlot.game)
              .firstOrNull;
          if (processGame != null && !processGame.muted && !state.muted)
            onError(
              const ObsException(
                'Both gameplay audio routes are active. Existing recording was preserved; review audio setup when recording stops.',
              ),
            );
          external = confirmedExternalGameplaySource;
          recovered.removeWhere((item) => item.slot == ObsAudioSlot.game);
          recovered.add(state);
          if (state.muted) {
            disabled.add(ObsAudioSlot.game);
          } else {
            disabled.remove(ObsAudioSlot.game);
          }
          missing.remove(ObsAudioSlot.game);
        } catch (error) {
          if (!client.connected) rethrow;
          onError(
            error is ObsException
                ? error
                : const ObsException(
                    'Gameplay audio could not be inspected. External video alone does not establish HDMI audio compatibility.',
                  ),
          );
        }
      }
    }
    _selected
      ..clear()
      ..addAll(selected);
    _disabled
      ..clear()
      ..addAll(disabled);
    _missing
      ..clear()
      ..addAll(missing);
    _externalGameplaySource = external;
    _listenMeters();
    recovered.sort((a, b) => a.slot.index.compareTo(b.slot.index));
    return List.unmodifiable(recovered);
  }

  bool _matchesRecoveryKind(Object? actual, String expected) =>
      actual is String &&
      RegExp('^${RegExp.escape(expected)}(?:_v[0-9]+)?\$').hasMatch(actual);
  Future<ObsRecoveredAudioSource> _readRecoveredState(
    ObsAudioSlot slot,
    String name, {
    required ObsAudioChoice? choice,
    required bool available,
    required bool external,
  }) async {
    final muted = (await client.request('GetInputMute', {
      'inputName': name,
    }))['inputMuted'];
    final rawTracks = (await client.request('GetInputAudioTracks', {
      'inputName': name,
    }))['inputAudioTracks'];
    if (muted is! bool ||
        rawTracks is! Map ||
        rawTracks.entries.any(
          (entry) =>
              !{'1', '2', '3', '4', '5', '6'}.contains(entry.key) ||
              entry.value is! bool,
        ))
      throw const ObsException(
        'The recording engine returned invalid audio mute or track state.',
      );
    final tracks = <int>{
      for (final entry in rawTracks.entries)
        if (entry.value == true) int.parse(entry.key as String),
    };
    double? volume;
    if (client.capabilities?.requests.contains('GetInputVolume') ?? false) {
      final value = (await client.request('GetInputVolume', {
        'inputName': name,
      }))['inputVolumeDb'];
      if (value is num &&
          value.toDouble().isFinite &&
          value >= -120 &&
          value <= 60)
        volume = value.toDouble();
    }
    return ObsRecoveredAudioSource(
      slot: slot,
      inputName: name,
      choice: choice,
      muted: muted,
      available: available,
      external: external,
      tracks: tracks,
      volumeDb: volume,
    );
  }

  Future<int> _ensure(ObsAudioSlot slot) async {
    final scenes = (await client.request('GetSceneList'))['scenes'] as List;
    if (!scenes.any(
      (scene) => scene['sceneName'] == ObsSourceManager.sceneName,
    )) {
      await client.request('CreateScene', {
        'sceneName': ObsSourceManager.sceneName,
      });
    }
    final name = sourceName(slot);
    if (!(await client.inputs()).any((input) => input['inputName'] == name)) {
      final kinds = await client.inputKinds();
      final matches = kinds.where(
        (kind) => kind == _kind(slot) || kind.startsWith('${_kind(slot)}_v'),
      );
      if (matches.isEmpty)
        throw ObsException(
          'This engine does not support ${slot.name} audio capture.',
        );
      return (await client.request('CreateInput', {
            'sceneName': ObsSourceManager.sceneName,
            'inputName': name,
            'inputKind': matches.first,
            'sceneItemEnabled': false,
            'inputSettings': {
              _property(slot): '',
              if (slot != ObsAudioSlot.microphone) 'priority': 1,
            },
          }))['sceneItemId']
          as int;
    }
    return (await client.request('GetSceneItemId', {
          'sceneName': ObsSourceManager.sceneName,
          'sourceName': name,
        }))['sceneItemId']
        as int;
  }

  Future<List<ObsAudioChoice>> choices(ObsAudioSlot slot) async {
    await _ensure(slot);
    final items = await client.propertyItems(sourceName(slot), _property(slot));
    return [
      for (final item in items)
        if (item['itemEnabled'] == true &&
            item['itemValue'] is String &&
            (item['itemValue'] as String).isNotEmpty &&
            item['itemValue'] != 'default')
          ObsAudioChoice(
            slot: slot,
            name: item['itemName'] as String,
            value: item['itemValue'] as String,
          ),
    ];
  }

  Future<bool> available(ObsAudioChoice choice) async {
    final available = await choices(choice.slot);
    if (!available.any((item) => item.value == choice.value)) return false;
    if (choice.slot != ObsAudioSlot.microphone) {
      final title = choice.value.split(':').first;
      if (available
              .where((item) => item.value.split(':').first == title)
              .length !=
          1)
        return false;
    }
    return true;
  }

  Future<void> select(ObsAudioChoice choice, {bool muted = false}) async {
    await client.connect();
    final state = await client.refreshState();
    if (state.recording || state.streaming)
      throw const ObsException(
        'Stop recording and streaming before changing audio sources.',
      );
    if (!await available(choice))
      throw const ObsException(
        'Your selected audio source is unavailable or ambiguous. Choose it again.',
      );
    if (choice.slot != ObsAudioSlot.microphone) {
      final executable = choice.value.split(':').last.toLowerCase();
      if (_selected.entries.any(
        (item) =>
            item.key != choice.slot &&
            item.key != ObsAudioSlot.microphone &&
            item.value.value.split(':').last.toLowerCase() == executable,
      )) {
        throw const ObsException(
          'This application is already captured in another audio source. Choose a different application to avoid doubled audio.',
        );
      }
    }
    if (choice.slot == ObsAudioSlot.game && _externalGameplaySource != null) {
      await client.request('SetInputMute', {
        'inputName': _externalGameplaySource,
        'inputMuted': true,
      });
      _externalGameplaySource = null;
    }
    await ObsSourceManager(client).silenceDefaultAudio();
    final item = await _ensure(choice.slot);
    final legacy = choice.slot == ObsAudioSlot.microphone
        ? 'recording-workspace-microphone'
        : 'recording-workspace-applicationAudio';
    if ((await client.inputs()).any((input) => input['inputName'] == legacy)) {
      await client.request('SetInputMute', {
        'inputName': legacy,
        'inputMuted': true,
      });
    }
    await client.request('SetInputSettings', {
      'inputName': sourceName(choice.slot),
      'inputSettings': {_property(choice.slot): choice.value},
      'overlay': true,
    });
    await client.setAudioTracks(sourceName(choice.slot), {
      1,
      isolatedTrack(choice.slot),
    });
    await client.request('SetInputMute', {
      'inputName': sourceName(choice.slot),
      'inputMuted': muted,
    });
    await client.request('SetSceneItemEnabled', {
      'sceneName': ObsSourceManager.sceneName,
      'sceneItemId': item,
      'sceneItemEnabled': true,
    });
    _selected[choice.slot] = choice;
    _missing.remove(choice.slot);
    if (muted) {
      _disabled.add(choice.slot);
    } else {
      _disabled.remove(choice.slot);
    }
    await syncTrackMask();
    await applyProcessing(processing);
    _listenMeters();
  }

  void _listenMeters() {
    _subscription ??= client.events.listen((event) {
      if (event.type == 'InputVolumeMeters')
        _meters.add(
          ObsAudioLevels.fromEvent(
                event,
                externalGameplaySource: _externalGameplaySource,
              )
              .where(
                (level) =>
                    _selected.containsKey(level.slot) ||
                    (level.slot == ObsAudioSlot.game &&
                        _externalGameplaySource != null),
              )
              .toList(),
        );
    });
  }

  /// Routing intent for a selected DirectShow HDMI audio source. This proves
  /// OBS exposes audio tracks, not that physical HDMI audio is arriving: show
  /// real meters and require hardware validation. Selecting process game audio
  /// mutes this source's audio to avoid a duplicate gameplay mix.
  Future<void> setExternalGameplayAudio(
    bool enabled, {
    String sourceName = 'recording-workspace-captureCard',
  }) async {
    await client.connect();
    final state = await client.refreshState();
    if (state.recording || state.streaming)
      throw const ObsException(
        'Stop recording and streaming before changing the gameplay audio route.',
      );
    if (enabled) {
      await client.request('GetInputAudioTracks', {'inputName': sourceName});
      await client.setAudioTracks(sourceName, {1, 2});
      await client.request('SetInputMute', {
        'inputName': sourceName,
        'inputMuted': false,
      });
      if (_selected.containsKey(ObsAudioSlot.game)) {
        await client.request('SetInputMute', {
          'inputName': ObsAudioMixer.sourceName(ObsAudioSlot.game),
          'inputMuted': true,
        });
      }
      _externalGameplaySource = sourceName;
      _disabled.remove(ObsAudioSlot.game);
    } else {
      final previous = _externalGameplaySource ?? sourceName;
      if ((await client.inputs()).any(
        (input) => input['inputName'] == previous,
      )) {
        await client.request('SetInputMute', {
          'inputName': previous,
          'inputMuted': true,
        });
      }
      _externalGameplaySource = null;
    }
    _listenMeters();
    await syncTrackMask();
    await applyProcessing(processing);
  }

  /// Reapply after an idle quality/profile switch so explicitly configured
  /// tracks5/6 remain included. Source DSP/routing itself is scene-persistent.
  Future<void> syncTrackMask() async {
    final mask = _selected.keys
        .where((slot) => !_disabled.contains(slot))
        .fold<int>(
          _externalGameplaySource == null ||
                  _disabled.contains(ObsAudioSlot.game)
              ? 1
              : 3,
          (value, slot) => value | (1 << (isolatedTrack(slot) - 1)),
        );
    await client.request('SetProfileParameter', {
      'parameterCategory': 'AdvOut',
      'parameterName': 'RecTracks',
      'parameterValue': '$mask',
    });
  }

  Future<void> enabled(ObsAudioSlot slot, bool enabled) async {
    final external = slot == ObsAudioSlot.game ? _externalGameplaySource : null;
    if (!_selected.containsKey(slot) && external == null)
      throw const ObsException('Choose an audio source first.');
    if (enabled && external == null && !await available(_selected[slot]!)) {
      throw const ObsException(
        'Your selected audio source is disconnected. Choose a replacement.',
      );
    }
    await client.request('SetInputMute', {
      'inputName': external ?? sourceName(slot),
      'inputMuted': !enabled,
    });
    if (enabled) {
      _disabled.remove(slot);
    } else {
      _disabled.add(slot);
    }
    final state = await client.refreshState();
    if (!state.recording && !state.streaming) await syncTrackMask();
  }

  Future<void> forget(ObsAudioSlot slot) async {
    if (_selected.containsKey(slot) ||
        (slot == ObsAudioSlot.game && _externalGameplaySource != null))
      await enabled(slot, false);
    _selected.remove(slot);
    if (slot == ObsAudioSlot.game) _externalGameplaySource = null;
    _disabled.remove(slot);
    await syncTrackMask();
  }

  Future<void> applyProcessing(ObsAudioProcessing settings) async {
    for (final gain in [
      settings.microphoneGainDb,
      settings.voiceGainDb,
      settings.gameGainDb,
    ]) {
      if (!gain.isFinite || gain < -60 || gain > 6)
        throw ArgumentError('Audio gain must be between -60 and +6dB.');
    }
    processing = settings;
    final kinds =
        ((await client.request('GetSourceFilterKindList'))['sourceFilterKinds']
                as List)
            .cast<String>();
    var noiseMethod = 'speex';
    if (settings.noiseSuppression &&
        _selected.containsKey(ObsAudioSlot.microphone)) {
      final noiseKind = kinds.contains('noise_suppress_filter_v2')
          ? 'noise_suppress_filter_v2'
          : 'noise_suppress_filter';
      if (!kinds.contains(noiseKind))
        throw const ObsException(
          'Noise suppression is unavailable in this engine.',
        );
      final defaults = await client.request('GetSourceFilterDefaultSettings', {
        'filterKind': noiseKind,
      });
      final method = (defaults['defaultFilterSettings'] as Map)['method'];
      if (method == 'rnnoise' || method == 'speex')
        noiseMethod = method as String;
      else
        throw const ObsException(
          'This engine has no supported noise suppression method.',
        );
    }
    for (final slot in {
      ..._selected.keys,
      if (_externalGameplaySource != null) ObsAudioSlot.game,
    }) {
      final speech =
          slot == ObsAudioSlot.microphone || slot == ObsAudioSlot.voiceChat;
      final gain = switch (slot) {
        ObsAudioSlot.microphone => settings.microphoneGainDb,
        ObsAudioSlot.voiceChat => settings.voiceGainDb,
        ObsAudioSlot.game => settings.gameGainDb,
        _ => -12.0,
      };
      await client.request('SetInputVolume', {
        'inputName': _processingSource(slot),
        'inputVolumeDb': gain,
      });
      await _filter(
        slot,
        'noise',
        kinds.contains('noise_suppress_filter_v2')
            ? 'noise_suppress_filter_v2'
            : 'noise_suppress_filter',
        {'method': noiseMethod, 'suppress_level': -18},
        settings.noiseSuppression && slot == ObsAudioSlot.microphone,
        kinds,
      );
      await _filter(
        slot,
        'speech',
        'compressor_filter',
        {
          'ratio': 3.0,
          'threshold': -18.0,
          'attack_time': 6,
          'release_time': 120,
          'output_gain': 0.0,
          'sidechain_source': 'none',
        },
        settings.speechCompression && speech,
        kinds,
      );
      // Conservative per-source limits leave summed headroom for all five slots:
      // microphone/voice -9dB, game -18dB, extra inputs -24dB each (<0dB total).
      final ceiling = speech
          ? -9.0
          : slot == ObsAudioSlot.game
          ? -18.0
          : -24.0;
      await _filter(
        slot,
        'limit',
        'limiter_filter',
        {'threshold': ceiling, 'release_time': 60},
        settings.limiting,
        kinds,
      );
      if (slot == ObsAudioSlot.game) {
        for (final side in [ObsAudioSlot.microphone, ObsAudioSlot.voiceChat]) {
          await _filter(
            slot,
            'duck-${side.name}',
            'compressor_filter',
            {
              'ratio': 4.0,
              'threshold': -24.0,
              'attack_time': 12,
              'release_time': 300,
              'output_gain': 0.0,
              'sidechain_source': sourceName(side),
            },
            settings.duckGame && _selected.containsKey(side),
            kinds,
          );
        }
      }
    }
  }

  String _processingSource(ObsAudioSlot slot) =>
      slot == ObsAudioSlot.game && _externalGameplaySource != null
      ? _externalGameplaySource!
      : sourceName(slot);

  Future<void> _filter(
    ObsAudioSlot slot,
    String suffix,
    String kind,
    Map<String, dynamic> settings,
    bool enabled,
    List<String> kinds,
  ) async {
    final source = _processingSource(slot),
        name = 'recording-processing-$suffix';
    final existing =
        ((await client.request('GetSourceFilterList', {
                  'sourceName': source,
                }))['filters']
                as List)
            .any((filter) => filter['filterName'] == name);
    if (!existing) {
      if (!enabled) return;
      if (!kinds.contains(kind))
        throw ObsException(
          'The selected audio filter $kind is unavailable in this engine.',
        );
      await client.request('CreateSourceFilter', {
        'sourceName': source,
        'filterName': name,
        'filterKind': kind,
        'filterSettings': settings,
      });
    } else {
      await client.request('SetSourceFilterSettings', {
        'sourceName': source,
        'filterName': name,
        'filterSettings': settings,
        'overlay': true,
      });
    }
    await client.request('SetSourceFilterEnabled', {
      'sourceName': source,
      'filterName': name,
      'filterEnabled': enabled,
    });
  }

  /// Call before StartRecord. Missing remembered inputs require an explicit
  /// choice; disabled inputs do not block local gameplay recording.
  Future<void> validateEnabledSources() async {
    for (final entry in _selected.entries) {
      if (_disabled.contains(entry.key) ||
          (entry.key == ObsAudioSlot.game && _externalGameplaySource != null))
        continue;
      if (!await available(entry.value))
        throw ObsException(
          'Your selected ${entry.key.name} audio source is unavailable. Choose it again or turn it off.',
        );
    }
  }

  /// Call during the app's health tick. Never silently changes a disappeared input.
  Future<void> checkSources() async {
    for (final entry in _selected.entries) {
      if (entry.key == ObsAudioSlot.game && _externalGameplaySource != null)
        continue;
      if (!await available(entry.value) && _missing.add(entry.key)) {
        await client.request('SetInputMute', {
          'inputName': sourceName(entry.key),
          'inputMuted': true,
        });
        onError(
          ObsException(
            'Your ${entry.key.name} audio source disconnected. Recording continues without it. Choose the source again.',
          ),
        );
      }
    }
  }

  Future<void> dispose() async {
    await _subscription?.cancel();
    await _meters.close();
  }
}
