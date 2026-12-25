part of 'workspace_controller.dart';

/// The channel is shared. Matching controls presentation, never access to the post.
class ChannelGift {
  ChannelGift(this.file, this.tag, this.name);
  final RemoteFile file;
  final GiftTag tag;
  final String name;
  DateTime get unlock => DateTime(tag.year, 12, 25, 6);
  bool due(DateTime now) => !now.isBefore(unlock);
}

/// Optional surprise prompt. The media itself stays accessible to channel members.
class PresentAccess {
  const PresentAccess({
    this.reference = const String.fromEnvironment('STUDIO_PRESENT'),
    this.check = const String.fromEnvironment('STUDIO_PRESENT_CHECK'),
  });
  final String reference, check;
  bool get enabled => reference.length == 64 && check.length == 64;
  static String digest(String text) =>
      sha256.convert(utf8.encode(text)).toString();
  bool matches(ChannelGift gift) =>
      enabled &&
      digest('${gift.file.sha256}|${gift.file.key}|${gift.tag.year}') ==
          reference;
  bool accepts(String code) => enabled && digest('$reference|$code') == check;
}

extension GiftLibrary on WorkspaceController {
  String get _armedKey => workspaceSettingKey(
    'pendingPresent',
    jsonEncode([
      workspace?.id,
      workspace?.storageDestinationId,
      presentAccess.reference,
    ]),
  );

  void retryPresentProfile() => _ensureTelegramProfile();

  // Cover the workspace during startup while Telegram resolves the recipient.
  bool awaitingPresentProfile(DateTime now) {
    if (!presentAccess.enabled || _giftProfile != null || workspace == null) {
      return false;
    }
    final year = database?.readSetting(_armedKey);
    return year is int && !now.isBefore(DateTime(year, 12, 25, 6));
  }

  bool needsPresentCode(DateTime now) {
    if (!presentAccess.enabled || giftOpened) return false;
    final gift = preparedGift;
    return gift != null &&
        presentAccess.matches(gift) &&
        gift.due(now) &&
        database!.readSetting('unlocked.$_giftKey') != presentAccess.reference;
  }

  bool unlockPresent(String code, DateTime now) {
    if (!needsPresentCode(now) || !presentAccess.accepts(code)) return false;
    database!.writeSetting('unlocked.$_giftKey', presentAccess.reference);
    notifyListeners();
    return true;
  }

  bool get giftWorking => _giftWorking;
  bool get giftIdle =>
      !_shuttingDown &&
      !loading &&
      !busy &&
      !recording &&
      !streamingBusy &&
      !broadcastHealth.active &&
      exportPhase == null &&
      phase != CapturePhase.starting;

  bool get _giftSession {
    final account = connections?.telegram;
    return workspace?.storageProviderId == 'telegram' &&
        account?.ready == true &&
        identical(account, _giftProfile?.account);
  }

  String get _giftKey => workspaceSettingKey(
    'preparedGift',
    jsonEncode([
      workspace!.id,
      workspace!.storageDestinationId,
      _giftProfile!.id,
    ]),
  );

  ChannelGift? _match(RemoteFile file) {
    if (!_giftSession ||
        file.providerId != workspace!.id ||
        !file.key.toLowerCase().endsWith('.mp4') ||
        file.bytes < 1 ||
        file.bytes > 1800000000 ||
        file.metadata['kind'] != 'sharedFile') {
      return null;
    }
    final tag = GiftTag.tryParse(file.metadata['studioGift']);
    if (tag == null || !tag.matches(_giftProfile!.id)) return null;
    return ChannelGift(file, tag, _giftProfile!.name);
  }

  ChannelGift? get availableGift {
    if (!_giftSession) return null;
    ChannelGift? newest;
    for (final file in sharedFiles) {
      final gift = _match(file);
      if (gift != null &&
          (newest == null || file.createdUtc.isAfter(newest.file.createdUtc))) {
        newest = gift;
      }
    }
    return newest;
  }

  ChannelGift? get preparedGift {
    if (!_giftSession) return null;
    final state = database?.readSetting(_giftKey);
    if (state is! Map || state['file'] is! Map) return null;
    try {
      return _match(
        RemoteFile.fromJson(Map<String, Object?>.from(state['file'] as Map)),
      );
    } on FormatException {
      return null;
    } on TypeError {
      return null;
    }
  }

  bool get giftOpened {
    final gift = preparedGift;
    return gift != null &&
        database?.readSetting('opened.$_giftKey') == gift.file.sha256;
  }

  Future<void> prepareGift(ChannelGift gift) async {
    if (!giftIdle || giftWorking || _match(gift.file) == null) {
      throw StateError(
        'Finish recording and check the Telegram account first.',
      );
    }
    final key = _giftKey;
    final generation = _profileGeneration;
    _setGiftWorking(true);
    try {
      final path = await downloadSharedFile(gift.file);
      if (Platform.isIOS) await AppleRecordingEngine.validateFile(path);
      if (_shuttingDown ||
          !_giftSession ||
          _giftKey != key ||
          _profileGeneration != generation) {
        return;
      }
      final relative = p.relative(path, from: support.path);
      if (!p.isWithin('shared-files', relative)) {
        throw StateError('Choose a shared video inside Studio.');
      }
      database!.writeSetting(key, {
        'file': gift.file.toJson(),
        'relative': relative,
      });
      if (presentAccess.matches(gift) && !giftOpened) {
        database!.writeSetting(_armedKey, gift.tag.year);
      }
    } finally {
      _setGiftWorking(false);
    }
  }

  /// Replay uses only the verified copy selected in Settings. A channel post
  /// alone can never cause a download or open a player.
  Future<String> _presentDigest(File file) async {
    if (Platform.isIOS) {
      try {
        final result = await const MethodChannel(
          'studio.gift/presentation',
        ).invokeMethod<String>('digest', file.path);
        if (result != null) return result;
      } on MissingPluginException {
        // Older app hosts use the same streaming check in Dart.
      }
    }
    return sha256File(file);
  }

  Future<void> showGift({
    required bool preview,
    required Future<bool> Function(String, String) present,
    DateTime Function()? clock,
  }) async {
    final gift = preparedGift;
    final now = (clock ?? DateTime.now)();
    if (needsPresentCode(now)) return;
    if (gift == null ||
        !giftIdle ||
        giftWorking ||
        (!preview && (giftOpened || !gift.due(now)))) {
      return;
    }
    final generation = _profileGeneration;
    final key = _giftKey;
    bool current() =>
        !_shuttingDown &&
        _giftSession &&
        generation == _profileGeneration &&
        _giftKey == key &&
        preparedGift?.file.sha256 == gift.file.sha256;
    _setGiftWorking(true);
    try {
      final state = database!.readSetting(key) as Map;
      final relative = state['relative'];
      if (relative is! String ||
          p.isAbsolute(relative) ||
          p.split(relative).contains('..') ||
          !p.isWithin('shared-files', relative) ||
          !await _matchesSavedSharedFile(
            p.join(support.path, relative),
            gift.file,
            digest: _presentDigest,
          )) {
        if (current()) {
          database!.writeSetting(key, null);
          if (presentAccess.matches(gift)) {
            database!.writeSetting(_armedKey, null);
          }
        }
        throw StateError('Download your present again in Settings.');
      }
      if (!current() || !giftIdle) return;
      final watched = await present(p.join(support.path, relative), gift.name);
      if (watched && !preview && current()) {
        if (presentAccess.matches(gift)) {
          database!.writeSetting('onboardingComplete', false);
          database!.writeSetting(_armedKey, null);
        }
        database!.writeSetting('opened.$key', gift.file.sha256);
      }
    } finally {
      _setGiftWorking(false);
    }
  }
}
