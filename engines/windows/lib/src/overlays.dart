import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'native_policy.dart';
import 'obs_client.dart';
import 'sources.dart';

enum ObsOverlayKind { text, image, video, browser }

class ObsOverlay {
  final String id, content;
  final ObsOverlayKind kind;
  final double x, y, width, height;
  const ObsOverlay({
    required this.id,
    required this.kind,
    required this.content,
    this.x = 0,
    this.y = 0,
    this.width = 400,
    this.height = 100,
  });
  Map<String, dynamic> toJson() => {
    'id': id,
    'kind': kind.name,
    'content': content,
    'x': x,
    'y': y,
    'width': width,
    'height': height,
  };
}

class ObsOverlayLayer {
  final ObsOverlay overlay;
  final bool includeInRecording, visible;
  final int order;
  const ObsOverlayLayer(
    this.overlay, {
    this.includeInRecording = false,
    this.visible = true,
    this.order = 0,
  });
}

class ObsChatLine {
  final String author, message;
  const ObsChatLine({required this.author, required this.message});
}

/// The clean program feeds the ordinary recording encoder. A second native
/// obs_view renders streamScene into only the distinct streaming encoder.
/// Native binding occurs before encoder initialization and verifies pointers.
class ObsOverlayManager {
  static const streamScene = 'recording-workspace-stream',
      _prefix = 'recording-overlay-';
  final ObsClient client;
  final File? nativePolicyFile;
  final Duration readinessTimeout;
  final Map<String, _TextUpdate> _updates = {};
  bool _independentReady = false, _disposed = false;
  bool _requested = false, _startUsesView = false;
  String? _generation;
  int? _beforeStartSequence;
  String? _beforeStartSessionNonce;
  ObsOverlayManager(
    this.client, {
    this.nativePolicyFile,
    this.readinessTimeout = const Duration(seconds: 4),
  });
  bool get supportsIndependentCleanRecording => _independentReady;
  Future<Map<String, dynamic>?> _nativeState() async {
    final policy = nativePolicyFile;
    if (policy == null) return null;
    final file = File('${policy.path}.stream-view.json');
    try {
      final stat = await file.stat();
      final age = DateTime.now().difference(stat.modified);
      if (stat.type != FileSystemEntityType.file ||
          stat.size > 16384 ||
          age.isNegative ||
          age > const Duration(seconds: 5))
        return null;
      final value = jsonDecode(await file.readAsString());
      if (value is! Map<String, dynamic> ||
          value['schemaVersion'] != 1 ||
          value['supportVersion'] != 1 ||
          value['sequence'] is! int ||
          (value['sequence'] as int) <= 0 ||
          value['obsSessionNonce'] is! String ||
          (value['obsSessionNonce'] as String).isEmpty ||
          (value['obsSessionNonce'] as String).length > 128 ||
          value['sceneName'] != streamScene ||
          value['generation'] != _generation ||
          value['enabled'] != true)
        return null;
      return value;
    } on FileSystemException {
      return null;
    } on FormatException {
      return null;
    }
  }

  Future<void> _waitNative({required bool bound}) async {
    final deadline = Stopwatch()..start();
    while (deadline.elapsed < readinessTimeout) {
      final state = await _nativeState();
      if (state != null) {
        final advanced =
            _beforeStartSequence != null &&
            state['obsSessionNonce'] == _beforeStartSessionNonce &&
            (state['sequence'] as int) > _beforeStartSequence!;
        if (bound && advanced && (state['error'] as String? ?? '').isNotEmpty)
          throw const ObsException(
            'The livestream could not use its separate overlay canvas. Local recording is unchanged.',
          );
        if (state['ready'] == true &&
            (!bound ||
                (advanced &&
                    state['bound'] == true &&
                    state['boundGeneration'] == _generation))) {
          _independentReady = true;
          return;
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    _independentReady = false;
    throw const ObsException(
      'The separate livestream canvas is not ready. Prepare the recording engine again. Local footage has been kept.',
    );
  }

  Future<List<Map<String, dynamic>>> _items(String scene) async =>
      ((await client.request('GetSceneItemList', {
                'sceneName': scene,
              }))['sceneItems']
              as List)
          .map((e) => Map<String, dynamic>.from(e as Map))
          .toList();
  Future<int> _item(String scene, String source) async {
    final matching = (await _items(
      scene,
    )).where((i) => i['sourceName'] == source).toList();
    if (matching.length > 1)
      throw const ObsException(
        'The overlay scene contains duplicate inputs. Prepare the equipment again.',
      );
    if (matching.isNotEmpty) return matching.single['sceneItemId'] as int;
    return (await client.request('CreateSceneItem', {
          'sceneName': scene,
          'sourceName': source,
          'sceneItemEnabled': false,
        }))['sceneItemId']
        as int;
  }

  /// Adds a stream-only scene while leaving the actual program untouched.
  /// An active encoder is never rebound. A pre-existing main-canvas stream must
  /// stop before this separate view can be adopted.
  Future<void> prepareIndependentStream() async {
    if (_disposed) throw StateError('Overlay manager is disposed.');
    final policy = nativePolicyFile;
    if (policy == null)
      throw UnsupportedError(
        'The managed native stream compositor is unavailable.',
      );
    var wasRequested = _requested;
    if (await policy.exists()) {
      if (await policy.length() > 65536)
        throw const FormatException('Invalid native stream policy.');
      wasRequested =
          wasRequested ||
          (jsonDecode(await policy.readAsString())
                  as Map)['streamViewEnabled'] ==
              true;
    }
    final actual = await client.refreshState();
    if (actual.streaming) {
      if (_generation == null && await policy.exists()) {
        if (await policy.length() > 65536)
          throw const FormatException('Invalid native stream policy.');
        _generation =
            (jsonDecode(await policy.readAsString())
                    as Map)['streamViewGeneration']
                as String?;
      }
      final status = await _nativeState();
      if (status?['bound'] != true || status?['boundGeneration'] != _generation)
        throw const ObsException(
          'Stop streaming before enabling its separate overlay canvas. Your recording can continue.',
        );
      _independentReady = true;
      _requested = true;
      return;
    }
    final scenes = (await client.request('GetSceneList'))['scenes'] as List;
    if (!scenes.any((s) => s['sceneName'] == ObsSourceManager.sceneName))
      throw const ObsException(
        'Choose your gameplay source before preparing overlays.',
      );
    if (!scenes.any((s) => s['sceneName'] == streamScene))
      await client.request('CreateScene', {'sceneName': streamScene});
    if ((await _items(streamScene)).any(
      (i) =>
          i['sourceName'] != ObsSourceManager.sceneName &&
          !(i['sourceName'] as String).startsWith(_prefix),
    ))
      throw const ObsException(
        'The livestream scene contains an unrecognised input. Prepare the equipment again before streaming.',
      );
    final base = await _item(streamScene, ObsSourceManager.sceneName);
    await client.request('SetSceneItemEnabled', {
      'sceneName': streamScene,
      'sceneItemId': base,
      'sceneItemEnabled': true,
    });
    await client.request('SetSceneItemIndex', {
      'sceneName': streamScene,
      'sceneItemId': base,
      'sceneItemIndex': 0,
    });
    final encoder = (await client.request('GetProfileParameter', {
      'parameterCategory': 'AdvOut',
      'parameterName': 'RecEncoder',
    }))['parameterValue'];
    if (encoder is! String || encoder.isEmpty || encoder == 'none')
      throw const ObsException(
        'Choose a managed recording quality before using independent stream overlays.',
      );
    _generation ??= List.generate(
      16,
      (_) => Random.secure().nextInt(256),
    ).map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    await NativeRecordingPolicy.update(policy, {
      'streamViewEnabled': true,
      'streamSceneName': streamScene,
      'streamViewGeneration': _generation,
    });
    try {
      await _waitNative(bound: false);
      _requested = true;
    } catch (_) {
      // A failed first-time optional setup must not disable ordinary streaming.
      // Existing requested layers remain fail-closed rather than silently lost.
      if (!wasRequested) {
        await NativeRecordingPolicy.update(policy, {
          'streamViewEnabled': false,
        });
      }
      _requested = wasRequested;
      rethrow;
    }
  }

  Future<void> beforeStreamStart() async {
    _startUsesView = false;
    _beforeStartSequence = null;
    _beforeStartSessionNonce = null;
    final policy = nativePolicyFile;
    if (!_requested && policy != null && await policy.exists()) {
      if (await policy.length() > 65536)
        throw const FormatException('Invalid native stream policy.');
      final saved = jsonDecode(await policy.readAsString()) as Map;
      _requested = saved['streamViewEnabled'] == true;
      _generation = saved['streamViewGeneration'] as String?;
    }
    // Ordinary RTMP remains independent of the optional extra GPU render view.
    if (!_requested) return;
    await prepareIndependentStream();
    final baseline = await _nativeState();
    if (baseline == null || baseline['ready'] != true) {
      _independentReady = false;
      throw const ObsException(
        'The separate livestream canvas is not ready. Prepare the recording engine again. Local footage has been kept.',
      );
    }
    _beforeStartSequence = baseline['sequence'] as int;
    _beforeStartSessionNonce = baseline['obsSessionNonce'] as String;
    _startUsesView = true;
  }

  Future<void> afterStreamStart() async {
    if (_startUsesView) await _waitNative(bound: true);
  }

  void _validate(ObsOverlay o) {
    if (!RegExp(r'^[a-zA-Z0-9_-]{1,64}$').hasMatch(o.id) ||
        o.content.isEmpty ||
        o.content.length > 8192 ||
        o.content.contains('\u0000') ||
        [o.x, o.y, o.width, o.height].any((v) => !v.isFinite) ||
        o.x < 0 ||
        o.y < 0 ||
        o.width < 8 ||
        o.height < 8 ||
        o.width > 4096 ||
        o.height > 4096)
      throw ArgumentError('Invalid overlay content, size or identity.');
    if (o.kind == ObsOverlayKind.browser) {
      final url = Uri.tryParse(o.content);
      if (url == null ||
          !{'http', 'https'}.contains(url.scheme) ||
          url.host.isEmpty ||
          url.userInfo.isNotEmpty)
        throw ArgumentError('Enter an explicit HTTP/HTTPS overlay address.');
    }
  }

  Future<void> apply(
    ObsOverlay overlay, {
    bool includeInRecording = false,
    bool visible = true,
  }) async {
    _validate(overlay);
    if (!includeInRecording) await prepareIndependentStream();
    if ({ObsOverlayKind.image, ObsOverlayKind.video}.contains(overlay.kind) &&
        !await File(overlay.content).exists())
      throw const ObsException(
        'The overlay file is unavailable. Choose it again.',
      );
    final base = switch (overlay.kind) {
      ObsOverlayKind.text => 'text_gdiplus',
      ObsOverlayKind.image => 'image_source',
      ObsOverlayKind.video => 'ffmpeg_source',
      ObsOverlayKind.browser => 'browser_source',
    };
    final kinds = (await client.inputKinds()).where(
      (k) => k == base || k.startsWith('${base}_v'),
    );
    if (kinds.isEmpty)
      throw ObsException(
        'This engine does not support ${overlay.kind.name} overlays.',
      );
    final settings = switch (overlay.kind) {
      ObsOverlayKind.text => <String, dynamic>{
        'text': overlay.content,
        'read_from_file': false,
        'font': {'face': 'Segoe UI', 'size': 32, 'style': 'Regular'},
        'color': 0xffffffff,
      },
      ObsOverlayKind.image => <String, dynamic>{
        'file': File(overlay.content).absolute.path,
      },
      ObsOverlayKind.video => <String, dynamic>{
        'local_file': File(overlay.content).absolute.path,
        'is_local_file': true,
        'looping': true,
        'clear_on_media_end': false,
      },
      ObsOverlayKind.browser => <String, dynamic>{
        'url': overlay.content,
        'width': overlay.width.round(),
        'height': overlay.height.round(),
        'reroute_audio': true,
      },
    };
    final scene = includeInRecording ? ObsSourceManager.sceneName : streamScene,
        name = '$_prefix${overlay.id}';
    final inputs = (await client.inputs())
        .where((i) => i['inputName'] == name)
        .toList();
    int item;
    if (inputs.isNotEmpty) {
      if (!kinds.contains(inputs.single['inputKind']))
        throw const ObsException(
          'Remove this overlay before changing its media type.',
        );
      if ({
        ObsOverlayKind.video,
        ObsOverlayKind.browser,
      }.contains(overlay.kind)) {
        await client.request('SetInputMute', {
          'inputName': name,
          'inputMuted': true,
        });
      }
      item = await _item(scene, name);
    } else {
      item =
          (await client.request('CreateInput', {
                'sceneName': scene,
                'inputName': name,
                'inputKind': kinds.last,
                'inputSettings': settings,
                'sceneItemEnabled': false,
              }))['sceneItemId']
              as int;
    }
    // Create the destination reference before removing the previous scope; the
    // final scene reference owns the native source's lifetime.
    final other = includeInRecording ? streamScene : ObsSourceManager.sceneName;
    if (((await client.request('GetSceneList'))['scenes'] as List).any(
      (s) => s['sceneName'] == other,
    )) {
      for (final old in (await _items(
        other,
      )).where((i) => i['sourceName'] == name)) {
        await client.request('RemoveSceneItem', {
          'sceneName': other,
          'sceneItemId': old['sceneItemId'],
        });
      }
    }
    // Scope migration precedes content changes, so new stream-only text cannot
    // appear briefly on a previously shared recording layer.
    if (inputs.isNotEmpty) {
      await client.request('SetInputSettings', {
        'inputName': name,
        'inputSettings': settings,
        'overlay': false,
      });
    }
    if ({ObsOverlayKind.video, ObsOverlayKind.browser}.contains(overlay.kind))
      await client.request('SetInputMute', {
        'inputName': name,
        'inputMuted': true,
      });
    await client.request('SetSceneItemTransform', {
      'sceneName': scene,
      'sceneItemId': item,
      'sceneItemTransform': {
        'positionX': overlay.x,
        'positionY': overlay.y,
        'alignment': 5,
        'boundsType': 'OBS_BOUNDS_SCALE_INNER',
        'boundsWidth': overlay.width,
        'boundsHeight': overlay.height,
      },
    });
    await client.request('SetSceneItemEnabled', {
      'sceneName': scene,
      'sceneItemId': item,
      'sceneItemEnabled': visible,
    });
  }

  /// Complete bounded composition, bottom-to-top by order. Only names owned by
  /// this manager are pruned. Program scene selection is never changed.
  Future<void> setLayers(List<ObsOverlayLayer> layers) async {
    if (layers.length > 16 ||
        layers.map((l) => l.overlay.id).toSet().length != layers.length)
      throw ArgumentError('Use at most 16 uniquely named overlay layers.');
    for (final layer in layers) {
      _validate(layer.overlay);
    }
    if (layers.any((l) => !l.includeInRecording))
      await prepareIndependentStream();
    final ordered = [...layers]..sort((a, b) => a.order.compareTo(b.order));
    for (final layer in ordered) {
      await apply(
        layer.overlay,
        includeInRecording: layer.includeInRecording,
        visible: layer.visible,
      );
      final scene = layer.includeInRecording
              ? ObsSourceManager.sceneName
              : streamScene,
          item = await _item(
            layer.includeInRecording ? ObsSourceManager.sceneName : streamScene,
            '$_prefix${layer.overlay.id}',
          );
      await client.request('SetSceneItemEnabled', {
        'sceneName': scene,
        'sceneItemId': item,
        'sceneItemEnabled': layer.visible,
      });
      await client.request('SetSceneItemIndex', {
        'sceneName': scene,
        'sceneItemId': item,
        'sceneItemIndex': (await _items(scene)).length - 1,
      });
    }
    final retained = layers.map((l) => '$_prefix${l.overlay.id}').toSet();
    for (final input in await client.inputs()) {
      final name = input['inputName'] as String;
      if (name.startsWith(_prefix) && !retained.contains(name))
        await remove(name.substring(_prefix.length));
    }
    if (layers.isEmpty &&
        nativePolicyFile != null &&
        !(await client.refreshState()).streaming &&
        await nativePolicyFile!.exists()) {
      await NativeRecordingPolicy.update(nativePolicyFile!, {
        'streamViewEnabled': false,
      });
      _requested = _startUsesView = _independentReady = false;
    }
  }

  /// Coalesces bursts into actual OBS mutations at <=4 updates/sec per layer.
  /// Each future resolves only after the latest queued value has been applied.
  Future<void> updateText(String id, String text) {
    if (_disposed ||
        !RegExp(r'^[a-zA-Z0-9_-]{1,64}$').hasMatch(id) ||
        text.length > 8192 ||
        text.contains('\u0000'))
      throw ArgumentError('Invalid dynamic overlay text.');
    final existing = _updates[id];
    if (existing != null) {
      existing.text = text;
      return existing.done.future;
    }
    if (_updates.length >= 16)
      throw const ObsException('Too many dynamic overlay updates are pending.');
    final update = _TextUpdate(text);
    _updates[id] = update;
    unawaited(_drainText(id, update));
    return update.done.future;
  }

  Future<void> _drainText(String id, _TextUpdate update) async {
    try {
      while (!_disposed) {
        final text = update.text,
            input = (await client.inputs())
                .where((i) => i['inputName'] == '$_prefix$id')
                .firstOrNull;
        if (input == null ||
            !(input['inputKind'] as String).startsWith('text_gdiplus'))
          throw const ObsException(
            'Create a text overlay before attaching a counter or chat feed.',
          );
        await client.request('SetInputSettings', {
          'inputName': '$_prefix$id',
          'inputSettings': {'text': text, 'read_from_file': false},
          'overlay': true,
        });
        await Future<void>.delayed(const Duration(milliseconds: 250));
        if (text == update.text) break;
      }
      if (_disposed)
        throw const ObsException('Overlay updates stopped with the interface.');
      update.done.complete();
    } catch (e, stack) {
      update.done.completeError(e, stack);
    } finally {
      _updates.remove(id);
    }
  }

  Future<void> updateCounter(String id, int count, {String label = ''}) {
    if (count < 0 || label.length > 128)
      throw ArgumentError('Invalid counter value.');
    return updateText(id, '${label.isEmpty ? '' : '$label '}$count');
  }

  Future<void> replaceChatMessages(
    String id,
    List<ObsChatLine> messages, {
    int maximumLines = 8,
  }) {
    if (maximumLines < 1 || maximumLines > 20 || messages.length > 100)
      throw ArgumentError('Invalid chat window size.');
    String plain(String value, int limit) {
      final clean = value.replaceAll(RegExp(r'[\x00-\x1f\x7f]'), ' ').trim();
      return clean.length <= limit ? clean : clean.substring(0, limit);
    }

    return updateText(
      id,
      messages
          .skip(max(0, messages.length - maximumLines))
          .map((m) => '${plain(m.author, 80)}: ${plain(m.message, 300)}')
          .join('\n'),
    );
  }

  Future<void> remove(String id) async {
    if (!RegExp(r'^[a-zA-Z0-9_-]{1,64}$').hasMatch(id))
      throw ArgumentError('Invalid overlay identity.');
    await client.request('RemoveInput', {'inputName': '$_prefix$id'});
  }

  void dispose() {
    _disposed = true;
  }
}

class _TextUpdate {
  String text;
  final Completer<void> done = Completer<void>();
  _TextUpdate(this.text);
}
