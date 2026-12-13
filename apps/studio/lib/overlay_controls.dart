part of 'workspace_controller.dart';

extension WorkspaceOverlayFeatures on WorkspaceController {
  List<Map<String, Object?>> get overlayLayers {
    final saved = database?.readSetting('overlayLayers');
    if (saved is List && saved.length <= 8 && saved.every((v) => v is Map)) {
      return [
        for (final value in saved)
          {
            ...Map<String, Object?>.from(value as Map),
            if (value['kind'] == 'browser' &&
                value['contentReference'] is String)
              'content': _browserOverlayUrls[value['id']] ?? '',
            if (overlaySourceStates[value['id']] != null)
              'runtimeStatus': overlaySourceStates[value['id']],
          },
      ];
    }
    final legacy = database?.readSetting('overlay');
    return legacy is Map
        ? [
            {'id': 'workspace-overlay', ...Map<String, Object?>.from(legacy)},
          ]
        : [];
  }

  ApplicationSecrets get _overlaySecrets =>
      connections?.secrets ?? accountSecrets ?? ApplicationSecrets(support);

  Future<void> _restoreOverlaySecrets() async {
    final saved = database?.readSetting('overlayLayers');
    final legacy = database?.readSetting('overlay');
    if (saved == null && legacy == null) return;
    final raw =
        saved ??
        (legacy is Map
            ? [
                {
                  'id': 'workspace-overlay',
                  ...Map<String, Object?>.from(legacy),
                },
              ]
            : null);
    if (raw is! List || raw.length > 8 || raw.any((v) => v is! Map)) {
      throw const FormatException(
        'Your saved overlay setup could not be read. Review it before streaming.',
      );
    }
    var migrated = false;
    final protected = <Map<String, Object?>>[];
    for (final value in raw) {
      final layer = Map<String, Object?>.from(value as Map)
        ..remove('runtimeStatus');
      if (layer['kind'] == 'browser') {
        final reference = layer['contentReference'];
        String? url;
        if (reference is String &&
            RegExp(r'^[0-9a-f-]{36}$').hasMatch(reference)) {
          url = await _overlaySecrets.read('browser-overlay.$reference');
        } else {
          url = layer['content'] as String?;
          if (url != null && url.isNotEmpty) {
            final next = const Uuid().v4();
            await _overlaySecrets.write('browser-overlay.$next', url);
            layer['contentReference'] = next;
            layer['content'] = '';
            migrated = true;
          }
        }
        if (url == null || url.isEmpty) {
          throw StateError(
            'Reconnect a browser overlay’s protected configuration before streaming.',
          );
        }
        _browserOverlayUrls[layer['id'] as String] = url;
      }
      protected.add(layer);
    }
    if (migrated) {
      database!.writeSetting('overlayLayers', protected);
      database!.writeSetting('overlay', null);
    }
    _notifyOverlays();
  }

  Future<void> applyOverlay(
    String kind,
    String content, {
    required bool includeInRecording,
    double x = .03,
    double y = .03,
    double width = .35,
    double height = .18,
    String? layerId,
    String? servicePlatform,
  }) async {
    final id = layerId ?? const Uuid().v4();
    var savedContent = content;
    if (Platform.isIOS && {'image', 'video'}.contains(kind)) {
      final source = File(content);
      final limit = kind == 'image' ? 20 * 1024 * 1024 : 512 * 1024 * 1024;
      if (!await source.exists() || await source.length() > limit) {
        throw ArgumentError(
          'Choose an available ${kind == 'image' ? 'image smaller than 20 MB' : 'video smaller than 512 MB'}.',
        );
      }
      final folder = Directory(p.join(support.path, 'overlays'));
      await folder.create(recursive: true);
      if (!p.isWithin(folder.path, source.absolute.path)) {
        savedContent = p.join(
          folder.path,
          '${const Uuid().v4()}${p.extension(content)}',
        );
        await source.copy(savedContent);
      }
    }
    final layers = overlayLayers;
    final next = <String, Object?>{
      'id': id,
      'kind': kind,
      'content': savedContent,
      'includeInRecording': includeInRecording,
      'x': x,
      'y': y,
      'width': width,
      'height': height,
      'servicePlatform': ?servicePlatform,
      'visible': true,
    };
    final previous = layers.indexWhere((l) => l['id'] == id);
    if (previous < 0) {
      layers.add(next);
    } else {
      layers[previous] = next;
    }
    await _applyOverlayLayers(layers);
  }

  Future<void> _applyOverlayLayers(
    List<Map<String, Object?>> layers, {
    bool persist = true,
  }) async {
    if (layers.length > 8) {
      throw ArgumentError('Use up to eight overlay layers.');
    }
    final ids = <String>{};
    for (final layer in layers) {
      final id = layer['id'], kind = layer['kind'], content = layer['content'];
      if (id is! String ||
          !RegExp(r'^[a-zA-Z0-9_-]{1,64}$').hasMatch(id) ||
          !ids.add(id) ||
          !{
            'text',
            'image',
            'video',
            'browser',
            'chat',
            'counter',
          }.contains(kind) ||
          content is! String ||
          content.length > 8192 ||
          content.contains('\u0000')) {
        throw ArgumentError('Choose valid, uniquely named overlay layers.');
      }
      final x = (layer['x'] as num?)?.toDouble() ?? .03,
          y = (layer['y'] as num?)?.toDouble() ?? .03;
      final width = (layer['width'] as num?)?.toDouble() ?? .35,
          height = (layer['height'] as num?)?.toDouble() ?? .18;
      if ([x, y, width, height].any((v) => !v.isFinite) ||
          x < 0 ||
          y < 0 ||
          width <= 0 ||
          height <= 0 ||
          x + width > 1.000001 ||
          y + height > 1.000001) {
        throw ArgumentError('Keep the overlay inside the picture.');
      }
      layer.addAll({'x': x, 'y': y, 'width': width, 'height': height});
      if ({'chat', 'counter'}.contains(kind) &&
          !StreamPlatform.values.any(
            (p) => p.name == layer['servicePlatform'],
          )) {
        throw ArgumentError('Choose the connected account for this overlay.');
      }
      if (kind == 'browser') {
        final uri = Uri.tryParse(content);
        if (uri == null ||
            uri.scheme != 'https' ||
            uri.host.isEmpty ||
            uri.userInfo.isNotEmpty) {
          throw ArgumentError(
            'Choose an explicit HTTPS browser-overlay address.',
          );
        }
      }
      if (Platform.isIOS && layer['includeInRecording'] == true) {
        throw UnsupportedError(
          'iPad overlays are applied to the livestream while saved gameplay stays clean.',
        );
      }
    }
    final stored = <Map<String, Object?>>[];
    for (final layer in layers) {
      final copy = Map<String, Object?>.from(layer)..remove('runtimeStatus');
      if (layer['kind'] == 'browser' && persist) {
        final reference = const Uuid().v4();
        await _overlaySecrets.write(
          'browser-overlay.$reference',
          layer['content'] as String,
        );
        copy['contentReference'] = reference;
        copy['content'] = '';
      }
      stored.add(copy);
    }
    await _overlayFeeds?.close();
    _overlayFeeds = null;
    final engine = recorder?.engine;
    if (engine is WindowsRecordingEngine) {
      await engine.setOverlayLayers(layers);
    } else if (engine is AppleRecordingEngine) {
      await engine.setStreamOverlayLayers([
        for (final l in layers)
          {
            ...l,
            if ({'text', 'chat', 'counter'}.contains(l['kind']))
              'text': (l['content'] as String).isEmpty
                  ? 'Connecting…'
                  : l['content'],
            if (l['kind'] == 'image') 'imagePath': l['content'],
            if (l['kind'] == 'video') 'videoPath': l['content'],
            if (l['kind'] == 'browser') 'url': l['content'],
          },
      ]);
    } else {
      throw UnsupportedError(
        'Connect your recording equipment before configuring overlays.',
      );
    }
    if (persist) {
      database!.writeSetting('overlayLayers', stored);
      _browserOverlayUrls.removeWhere(
        (id, _) => !layers.any((l) => l['id'] == id),
      );
      for (final layer in layers.where((l) => l['kind'] == 'browser')) {
        _browserOverlayUrls[layer['id'] as String] = layer['content'] as String;
      }
      database!.writeSetting('overlay', null);
    }
    if (broadcastHealth.active) await _restartOverlayFeeds();
    _notifyOverlays();
  }

  Future<void> _restartOverlayFeeds() async {
    await _overlayFeeds?.close();
    final accounts = connections;
    if (accounts == null || _shuttingDown) return;
    _overlayFeeds = OverlayFeeds(
      accounts: accounts,
      broadcastId: (p) =>
          database?.readSetting('streamBroadcast.${p.name}') as String?,
      onError: (message) {
        notice = message;
        _notifyOverlays();
      },
      update: (id, text) async {
        if (_shuttingDown) return;
        final engine = recorder?.engine;
        if (engine is WindowsRecordingEngine) {
          await engine.updateOverlayText(id, text);
        }
        if (engine is AppleRecordingEngine) {
          await engine.updateStreamOverlayText(id, text);
        }
      },
    );
    _overlayFeeds!.start(overlayLayers);
  }

  Future<void> removeOverlayLayer(String id) =>
      _applyOverlayLayers(overlayLayers.where((l) => l['id'] != id).toList());
  Future<void> moveOverlayLayer(String id, int delta) async {
    final layers = overlayLayers, old = layersIndex(id);
    final next = old + delta;
    if (old < 0 || next < 0 || next >= layers.length) return;
    final layer = layers.removeAt(old);
    layers.insert(next, layer);
    await _applyOverlayLayers(layers);
  }

  int layersIndex(String id) => overlayLayers.indexWhere((l) => l['id'] == id);
  Future<void> removeOverlay() => _applyOverlayLayers([]);
}
