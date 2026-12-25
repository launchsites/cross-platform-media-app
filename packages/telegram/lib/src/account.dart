import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:studio_storage/studio_storage.dart';

import 'native_transport.dart';
import 'cache_path.dart';

/// Implement with Apple Keychain or Windows user-scoped DPAPI. Values must never
/// be written to plaintext application settings or included in diagnostics.
abstract interface class TelegramSecretStore {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> remove(String key);
}

final class TelegramConfiguration {
  TelegramConfiguration({
    required this.apiId,
    required this.apiHash,
    required this.sessionDirectory,
    required this.deviceModel,
    required this.applicationVersion,
    this.languageCode = 'en',
    this.secretKeyId = 'telegram-session-key-v1',
  }) {
    if (apiId <= 0 ||
        apiId > 2147483647 ||
        !RegExp(r'^[a-fA-F0-9]{32}$').hasMatch(apiHash) ||
        !p.isAbsolute(sessionDirectory.path) ||
        deviceModel.trim().isEmpty ||
        applicationVersion.trim().isEmpty ||
        languageCode.trim().isEmpty ||
        !RegExp(r'^[a-zA-Z0-9_-]{1,80}$').hasMatch(secretKeyId)) {
      throw ArgumentError(
        'Configure the application Telegram API ID and local account storage.',
      );
    }
  }
  final int apiId;
  final String apiHash,
      deviceModel,
      applicationVersion,
      languageCode,
      secretKeyId;
  final Directory sessionDirectory;
  Directory get databaseDirectory =>
      Directory(p.join(sessionDirectory.path, 'database'));
  Directory get filesDirectory =>
      Directory(p.join(sessionDirectory.path, 'files'));
}

enum TelegramAuthorizationStage {
  starting,
  phoneNumber,
  code,
  password,
  emailAddress,
  emailCode,
  otherDeviceConfirmation,
  registration,
  premiumRequired,
  ready,
  loggingOut,
  closing,
  closed,
  unsupported,
}

final class TelegramAuthorization {
  const TelegramAuthorization(
    this.stage, {
    this.passwordHint,
    this.emailPattern,
    this.confirmationLink,
    this.codeLength,
    this.resendAfter,
    this.canResend = false,
    this.termsOfService,
    this.error,
  });
  final TelegramAuthorizationStage stage;
  final String? passwordHint, emailPattern, confirmationLink, error;
  final int? codeLength;
  final Duration? resendAfter;
  final bool canResend;
  final Map<String, Object?>? termsOfService;
}

/// Never exposes raw TDLib errors, phone numbers, codes or credential contents.
final class TelegramException implements Exception {
  const TelegramException(this.code, this.message, {this.retryAfter});
  final int code;
  final String message;
  final Duration? retryAfter;
  bool get retryable => code == 429 || code >= 500 || code == 408;
  @override
  String toString() => message;
  factory TelegramException.fromResponse(Map<String, Object?> response) {
    final code = response['code'] is int ? response['code'] as int : 500;
    // Pinned td_api.tl explicitly forbids processing/displaying 406 messages.
    if (code == 406)
      return const TelegramException(
        406,
        'Telegram could not complete this request.',
      );
    final raw = response['message'] is String
        ? response['message'] as String
        : '';
    final flood = RegExp(
      r'(?:FLOOD_WAIT_|retry after |Retry after )(\d+)',
    ).firstMatch(raw);
    final wait = flood == null
        ? (code == 429 ? const Duration(seconds: 30) : null)
        : Duration(seconds: int.parse(flood.group(1)!).clamp(1, 86400 * 30));
    final message = switch (raw) {
      'PHONE_CODE_INVALID' || 'EMAIL_CODE_INVALID' =>
        'That verification code is incorrect. Try the latest code.',
      'PHONE_CODE_EXPIRED' =>
        'That verification code expired. Request a new code.',
      'PASSWORD_HASH_INVALID' => 'That Telegram password is incorrect.',
      'PHONE_NUMBER_INVALID' =>
        'Enter your phone number with its international country code.',
      'API_ID_INVALID' || 'API_ID_PUBLISHED_FLOOD' =>
        'This application’s Telegram API configuration is not accepted.',
      'SESSION_REVOKED' || 'SESSION_EXPIRED' || 'AUTH_KEY_UNREGISTERED' =>
        'Your Telegram session expired. Sign in again.',
      'CHAT_WRITE_FORBIDDEN' || 'CHAT_ADMIN_REQUIRED' =>
        'You no longer have permission to share in this channel.',
      'MESSAGE_NOT_FOUND' || 'FILE_REFERENCE_EXPIRED' =>
        'This shared file is no longer available. Refresh the library.',
      _ when code == 429 =>
        'Telegram asked this account to wait before trying again.',
      _ when code == 401 => 'Sign in to your Telegram account to continue.',
      _ when code == 404 => 'The selected Telegram item is unavailable.',
      _ =>
        'Telegram could not finish this operation. Check your connection and try again.',
    };
    return TelegramException(code, message, retryAfter: wait);
  }
}

final class TelegramDestination {
  const TelegramDestination({
    required this.chatId,
    required this.title,
    required this.canPost,
  });
  final int chatId;
  final String title;
  final bool canPost;
  String get destinationId => chatId.toString();
}

/// Actual Telegram service content. The UI must show the full text/attribution,
/// label it Sponsored/Recommended, and report a view only after it is visible.
final class TelegramSponsoredMessage {
  const TelegramSponsoredMessage({
    required this.messageId,
    required this.title,
    required this.text,
    required this.buttonText,
    required this.sponsorInfo,
    required this.additionalInfo,
    required this.url,
    required this.isRecommended,
    this.mediaPath,
    this.mediaType,
  });
  final int messageId;
  final String title, text, buttonText, sponsorInfo, additionalInfo;
  final Uri url;
  final bool isRecommended;
  final String? mediaPath, mediaType;
}

/// A single personal-account TDLib client. TDLib owns protocol/session state;
/// the application only handles explicit authentication and selected channels.
final class TelegramAccount {
  TelegramAccount._(
    this.transport,
    this.configuration,
    this.secrets,
    this._owner,
    this._ownerPath,
  ) {
    _subscription = transport.messages.listen(
      _receive,
      onError: (Object _) {
        _failPending(
          const TelegramException(
            503,
            'The Telegram connection closed. Reconnect your account.',
          ),
        );
      },
    );
  }
  static const tdlibVersion = '1.8.71';
  static final Set<String> _owners = {};
  final TdJsonTransport transport;
  final TelegramConfiguration configuration;
  final TelegramSecretStore secrets;
  final RandomAccessFile _owner;
  final String _ownerPath;
  late final StreamSubscription<Map<String, Object?>> _subscription;
  final _updates = StreamController<Map<String, Object?>>.broadcast(sync: true);
  final _authorizationChanges =
      StreamController<TelegramAuthorization>.broadcast(sync: true);
  final _pending = <String, Completer<Map<String, Object?>>>{};
  final _prefix = newTransferId();
  int _requestId = 0;
  bool _closed = false;
  Future<void>? _closeFuture;
  Future<void>? _parameterSetup;
  Future<void>? _qrCancellation;
  TelegramAuthorization authorization = const TelegramAuthorization(
    TelegramAuthorizationStage.starting,
  );
  Stream<TelegramAuthorization> get authorizationChanges =>
      _authorizationChanges.stream;
  Stream<Map<String, Object?>> get updates => _updates.stream;
  bool get ready =>
      !_closed && authorization.stage == TelegramAuthorizationStage.ready;

  static Future<TelegramAccount> open({
    required TdJsonTransport transport,
    required TelegramConfiguration configuration,
    required TelegramSecretStore secrets,
  }) async {
    try {
      return await _openWithOwner(
        transport: transport,
        configuration: configuration,
        secrets: secrets,
      );
    } catch (_) {
      await transport.close();
      rethrow;
    }
  }

  static Future<TelegramAccount> _openWithOwner({
    required TdJsonTransport transport,
    required TelegramConfiguration configuration,
    required TelegramSecretStore secrets,
  }) async {
    final root = configuration.sessionDirectory;
    if (FileSystemEntity.typeSync(root.path, followLinks: false) ==
        FileSystemEntityType.link) {
      throw const FileSystemException(
        'Telegram session storage must not be a symbolic link.',
      );
    }
    await root.create(recursive: true);
    final canonical = await root.resolveSymbolicLinks();
    if (!_owners.add(canonical))
      throw StateError('This Telegram account storage is already open.');
    RandomAccessFile? owner;
    try {
      final lock = File(p.join(canonical, '.owner.lock'));
      if (FileSystemEntity.typeSync(lock.path, followLinks: false) ==
          FileSystemEntityType.link) {
        throw const FileSystemException(
          'Telegram session ownership file is invalid.',
        );
      }
      owner = await lock.open(mode: FileMode.append);
      await owner.lock(FileLock.exclusive);
      final account = TelegramAccount._(
        transport,
        configuration,
        secrets,
        owner,
        canonical,
      );
      try {
        final version = await account.request('getOption', {'name': 'version'});
        if (version['value'] != tdlibVersion) {
          throw StateError(
            'Install the supported TDLib $tdlibVersion library before connecting Telegram.',
          );
        }
        final state = await account.request('getAuthorizationState');
        account._setAuthorization(state);
        if (state['@type'] == 'authorizationStateWaitTdlibParameters')
          await account._configure();
        return account;
      } catch (_) {
        await account.close();
        rethrow;
      }
    } catch (_) {
      if (_owners.remove(canonical)) await owner?.close();
      rethrow;
    }
  }

  Future<Map<String, Object?>> request(
    String method, [
    Map<String, Object?> fields = const {},
    Duration timeout = const Duration(seconds: 30),
  ]) async {
    if (_closed)
      throw const TelegramException(401, 'Reconnect your Telegram account.');
    if (_pending.length >= 256)
      throw const TelegramException(
        429,
        'Finish pending Telegram operations before adding more.',
      );
    final extra = '$_prefix:${_requestId++}';
    final completion = Completer<Map<String, Object?>>();
    _pending[extra] = completion;
    try {
      transport.send({'@type': method, ...fields, '@extra': extra});
      final result = await completion.future.timeout(
        timeout,
        onTimeout: () => throw const TelegramException(
          408,
          'Telegram did not respond in time. Your recordings are safe; retry the operation.',
        ),
      );
      if (result['@type'] == 'error')
        throw TelegramException.fromResponse(result);
      return result;
    } finally {
      _pending.remove(extra);
    }
  }

  void _receive(Map<String, Object?> value) {
    if (_closed) return;
    final extra = value['@extra'];
    final completion = _pending[extra];
    if (completion != null && !completion.isCompleted)
      completion.complete(value);
    if (value['@type'] == 'updateAuthorizationState') {
      final raw = value['authorization_state'];
      if (raw is Map) {
        _setAuthorization(Map<String, Object?>.from(raw));
        if (raw['@type'] == 'authorizationStateWaitTdlibParameters') {
          unawaited(
            _configure().catchError((Object _) {
              _publishAuthorization(
                const TelegramAuthorization(
                  TelegramAuthorizationStage.starting,
                  error:
                      'Telegram account storage could not be opened. Check its secure credentials.',
                ),
              );
            }),
          );
        }
      }
    }
    if (value['@type'] is String &&
        (value['@type'] as String).startsWith('update')) {
      if (value case {
        '@type': 'updateAuthorizationState',
        'authorization_state': final Map raw,
      } when raw.containsKey('link')) {
        final publicState = Map<Object?, Object?>.of(raw)..remove('link');
        _updates.add({...value, 'authorization_state': publicState});
      } else {
        _updates.add(value);
      }
    }
  }

  Future<void> _configure() => _parameterSetup ??= _configureOnce();
  Future<void> _configureOnce() async {
    final c = configuration;
    var encoded = await secrets.read(c.secretKeyId);
    if (encoded == null) {
      if (await c.databaseDirectory.exists() &&
          !(await c.databaseDirectory.list().isEmpty)) {
        throw StateError(
          'The existing Telegram session encryption key is unavailable. Restore the secure credential or explicitly sign out; the session was preserved.',
        );
      }
      encoded = base64Encode(secureRandomBytes(32));
      await secrets.write(c.secretKeyId, encoded);
    }
    if (base64Decode(encoded).length != 32)
      throw StateError('The protected Telegram session key is invalid.');
    for (final directory in [c.databaseDirectory, c.filesDirectory]) {
      final kind = FileSystemEntity.typeSync(
        directory.path,
        followLinks: false,
      );
      if (kind != FileSystemEntityType.directory &&
          kind != FileSystemEntityType.notFound)
        throw const FileSystemException(
          'Telegram session directories are invalid.',
        );
      await directory.create(recursive: true);
    }
    await request('setTdlibParameters', {
      'use_test_dc': false,
      'database_directory': c.databaseDirectory.path,
      'files_directory': c.filesDirectory.path,
      'database_encryption_key': encoded,
      'use_file_database': true,
      'use_chat_info_database': true,
      'use_message_database': true,
      'use_secret_chats': false,
      'api_id': c.apiId,
      'api_hash': c.apiHash,
      'system_language_code': c.languageCode,
      'device_model': c.deviceModel,
      'system_version': Platform.operatingSystemVersion,
      'application_version': c.applicationVersion,
    });
  }

  void _publishAuthorization(TelegramAuthorization state) {
    authorization = state;
    _authorizationChanges.add(state);
  }

  void _setAuthorization(Map<String, Object?> raw) {
    final info = raw['code_info'] is Map
        ? Map<String, Object?>.from(raw['code_info'] as Map)
        : const <String, Object?>{};
    final codeType = info['type'] is Map
        ? Map<String, Object?>.from(info['type'] as Map)
        : const <String, Object?>{};
    final stage = switch (raw['@type']) {
      'authorizationStateWaitTdlibParameters' =>
        TelegramAuthorizationStage.starting,
      'authorizationStateWaitPhoneNumber' =>
        TelegramAuthorizationStage.phoneNumber,
      'authorizationStateWaitCode' => TelegramAuthorizationStage.code,
      'authorizationStateWaitPassword' => TelegramAuthorizationStage.password,
      'authorizationStateWaitEmailAddress' =>
        TelegramAuthorizationStage.emailAddress,
      'authorizationStateWaitEmailCode' => TelegramAuthorizationStage.emailCode,
      'authorizationStateWaitOtherDeviceConfirmation' =>
        TelegramAuthorizationStage.otherDeviceConfirmation,
      'authorizationStateWaitRegistration' =>
        TelegramAuthorizationStage.registration,
      'authorizationStateWaitPremiumPurchase' =>
        TelegramAuthorizationStage.premiumRequired,
      'authorizationStateReady' => TelegramAuthorizationStage.ready,
      'authorizationStateLoggingOut' => TelegramAuthorizationStage.loggingOut,
      'authorizationStateClosing' => TelegramAuthorizationStage.closing,
      'authorizationStateClosed' => TelegramAuthorizationStage.closed,
      _ => TelegramAuthorizationStage.unsupported,
    };
    final email =
        info['email_address_pattern'] ?? raw['recovery_email_address_pattern'];
    _publishAuthorization(
      TelegramAuthorization(
        stage,
        passwordHint: raw['password_hint'] as String?,
        emailPattern: email as String?,
        confirmationLink:
            stage == TelegramAuthorizationStage.otherDeviceConfirmation
            ? _qrConfirmationLink(raw['link'])
            : null,
        codeLength: (info['length'] ?? codeType['length']) as int?,
        resendAfter: info['timeout'] is int
            ? Duration(seconds: info['timeout'] as int)
            : null,
        canResend:
            info['next_type'] != null ||
            stage == TelegramAuthorizationStage.emailCode,
        termsOfService: raw['terms_of_service'] is Map
            ? Map<String, Object?>.unmodifiable(
                Map<String, Object?>.from(raw['terms_of_service'] as Map),
              )
            : null,
      ),
    );
  }

  static String? _qrConfirmationLink(Object? value) {
    if (value is! String || value.length > 512) return null;
    // TDLib constructs this exact URL using an unpadded base64url token.
    final match = RegExp(
      r'^tg://login\?token=[A-Za-z0-9_-]+$',
    ).firstMatch(value);
    return match?.end == value.length ? value : null;
  }

  Future<void> submitPhoneNumber(String number) async {
    if (!RegExp(r'^\+[0-9 ()-]{5,30}$').hasMatch(number))
      throw ArgumentError('Enter an international phone number.');
    await request('setAuthenticationPhoneNumber', {
      'phone_number': number,
      'settings': null,
    });
  }

  Future<void> submitCode(String code) async =>
      request('checkAuthenticationCode', {'code': _boundedSecret(code)});
  Future<void> submitPassword(String password) async => request(
    'checkAuthenticationPassword',
    {'password': _boundedSecret(password)},
  );
  Future<void> submitEmailAddress(String email) async {
    if (email.length > 320 ||
        !email.contains('@') ||
        email.contains(RegExp(r'[\r\n]')))
      throw ArgumentError('Enter a valid email address.');
    await request('setAuthenticationEmailAddress', {'email_address': email});
  }

  Future<void> submitEmailCode(String code) async =>
      request('checkAuthenticationEmailCode', {
        'code': {
          '@type': 'emailAddressAuthenticationCode',
          'code': _boundedSecret(code),
        },
      });
  Future<void> resendCode() async =>
      request('resendAuthenticationCode', {'reason': null});
  Future<void> requestQr() async =>
      request('requestQrCodeAuthentication', {'other_user_ids': <int>[]});

  /// TDLib persists this pending state when simply closed. Wait for its
  /// explicit logout to finish before opening a replacement instance.
  Future<void> cancelQr() {
    final pending = _qrCancellation;
    if (pending != null) return pending;
    if (authorization.stage !=
        TelegramAuthorizationStage.otherDeviceConfirmation) {
      return Future.value();
    }
    return _qrCancellation = _cancelQr().whenComplete(
      () => _qrCancellation = null,
    );
  }

  Future<void> _cancelQr() async {
    final closed = Completer<void>();
    final subscription = authorizationChanges.listen((state) {
      if (state.stage == TelegramAuthorizationStage.closed &&
          !closed.isCompleted) {
        closed.complete();
      }
    });
    try {
      await logOut();
      await closed.future.timeout(
        const Duration(seconds: 20),
        onTimeout: () => throw const TelegramException(
          408,
          'Telegram did not finish cancelling the QR sign-in. Try reconnecting.',
        ),
      );
    } finally {
      await subscription.cancel();
    }
  }

  Future<void> register({
    required String firstName,
    String lastName = '',
    required bool acceptedTerms,
  }) async {
    if (!acceptedTerms ||
        authorization.stage != TelegramAuthorizationStage.registration ||
        firstName.trim().isEmpty ||
        firstName.length > 64 ||
        lastName.length > 64)
      throw ArgumentError(
        'Review and accept Telegram’s registration terms first.',
      );
    await request('registerUser', {
      'first_name': firstName.trim(),
      'last_name': lastName.trim(),
      'disable_notification': true,
    });
  }

  Future<void> requestPasswordRecovery() async =>
      request('requestAuthenticationPasswordRecovery');
  Future<void> recoverPassword(
    String code, {
    String newPassword = '',
    String hint = '',
  }) async => request('recoverAuthenticationPassword', {
    'recovery_code': _boundedSecret(code),
    'new_password': newPassword,
    'new_hint': hint,
  });
  Future<void> logOut() async {
    await request('logOut');
  }

  /// TDLib's documented online/presence option. This is not a background-mode
  /// entitlement or a claim that an already committed send has been cancelled.
  Future<void> setForeground(bool foreground) async {
    await request('setOption', {
      'name': 'online',
      'value': {'@type': 'optionValueBoolean', 'value': foreground},
    });
  }

  Future<TelegramDestination> privateDestination(int chatId) async {
    if (!ready)
      throw const TelegramException(
        401,
        'Sign in to Telegram to choose a private channel.',
      );
    final chat = await request('getChat', {'chat_id': chatId});
    if (chat['has_protected_content'] == true)
      throw const TelegramException(
        403,
        'This channel restricts saving its media. Choose a private channel that permits sharing ordinary files.',
      );
    final type = chat['type'];
    if (type is! Map ||
        type['@type'] != 'chatTypeSupergroup' ||
        type['is_channel'] != true)
      throw const TelegramException(
        403,
        'Choose an existing private Telegram channel.',
      );
    final group = await request('getSupergroup', {
      'supergroup_id': type['supergroup_id'],
    });
    final names = group['usernames'];
    if (names is Map &&
        ((names['active_usernames'] is List &&
                (names['active_usernames'] as List).isNotEmpty) ||
            (names['editable_username'] is String &&
                (names['editable_username'] as String).isNotEmpty)))
      throw const TelegramException(
        403,
        'Choose a private channel without a public username.',
      );
    final status = group['status'];
    final canPost =
        status is Map &&
        (status['@type'] == 'chatMemberStatusCreator' ||
            (status['@type'] == 'chatMemberStatusAdministrator' &&
                status['rights'] is Map &&
                (status['rights'] as Map)['can_post_messages'] == true));
    if (status is! Map ||
        (status['@type'] == 'chatMemberStatusCreator' &&
            status['is_member'] == false) ||
        {
          'chatMemberStatusLeft',
          'chatMemberStatusBanned',
        }.contains(status['@type']))
      throw const TelegramException(
        403,
        'You are no longer a member of this private channel.',
      );
    return TelegramDestination(
      chatId: chatId,
      title: chat['title'] as String? ?? 'Private channel',
      canPost: canPost,
    );
  }

  Future<List<TelegramDestination>> listPrivateDestinations({
    int limit = 200,
  }) async {
    if (limit < 1 || limit > 1000) throw ArgumentError.value(limit, 'limit');
    try {
      await request('loadChats', {
        'chat_list': {'@type': 'chatListMain'},
        'limit': limit,
      });
    } on TelegramException catch (e) {
      if (e.code != 404) rethrow;
    }
    final chats = await request('getChats', {
      'chat_list': {'@type': 'chatListMain'},
      'limit': limit,
    });
    final result = <TelegramDestination>[];
    for (final id
        in (chats['chat_ids'] as List? ?? const []).whereType<int>()) {
      try {
        result.add(await privateDestination(id));
      } on TelegramException catch (e) {
        if (e.code != 403 && e.code != 404) rethrow;
      }
    }
    return List.unmodifiable(result);
  }

  /// Explicit channel reading UI. Index reconstruction never marks unrelated
  /// conversation messages as read and never sends text on a user's behalf.
  Future<List<Map<String, Object?>>> channelMessages(
    int chatId, {
    int beforeMessageId = 0,
    int limit = 50,
  }) async {
    await privateDestination(chatId);
    if (limit < 1 || limit > 100) throw ArgumentError.value(limit, 'limit');
    final result = await request('getChatHistory', {
      'chat_id': chatId,
      'from_message_id': beforeMessageId,
      'offset': 0,
      'limit': limit,
      'only_local': false,
    });
    return List.unmodifiable(
      (result['messages'] as List? ?? const []).whereType<Map>().map(
        (m) => Map<String, Object?>.unmodifiable(Map<String, Object?>.from(m)),
      ),
    );
  }

  Future<void> sendChannelText(int chatId, String text) async {
    final channel = await privateDestination(chatId);
    if (!channel.canPost || text.trim().isEmpty || text.length > 4096)
      throw ArgumentError('Enter a message for a channel where you can post.');
    await request('sendMessage', {
      'chat_id': chatId,
      'topic_id': null,
      'reply_to': null,
      'options': null,
      'reply_markup': null,
      'input_message_content': {
        '@type': 'inputMessageText',
        'text': {
          '@type': 'formattedText',
          'text': text,
          'entities': <Object>[],
        },
        'link_preview_options': null,
        'clear_draft': false,
      },
    });
  }

  Future<List<Map<String, Object?>>> sponsoredMessages(int chatId) async {
    await privateDestination(chatId);
    final result = await request('getChatSponsoredMessages', {
      'chat_id': chatId,
    });
    return List.unmodifiable(
      (result['messages'] as List? ?? const []).whereType<Map>().map(
        (m) => Map<String, Object?>.unmodifiable(Map<String, Object?>.from(m)),
      ),
    );
  }

  Future<List<TelegramSponsoredMessage>> loadSponsoredMessages(
    int chatId,
  ) async {
    final raw = await sponsoredMessages(chatId);
    final result = <TelegramSponsoredMessage>[];
    if (raw.length > 20)
      throw const TelegramException(
        500,
        'Telegram returned too many sponsored messages to display safely.',
      );
    for (final message in raw) {
      final sponsor = message['sponsor'];
      final content = message['content'];
      if (sponsor is! Map || content is! Map || message['message_id'] is! int)
        throw const TelegramException(
          500,
          'Telegram returned unsupported sponsored content.',
        );
      final url = Uri.tryParse(sponsor['url'] as String? ?? '');
      if (url == null ||
          !{'https', 'http', 'tg'}.contains(url.scheme) ||
          (url.scheme != 'tg' && url.host.isEmpty))
        throw const TelegramException(
          500,
          'Telegram returned an unsupported sponsored link.',
        );
      String text = '';
      Map<String, Object?>? media;
      String? mediaType;
      if (content['@type'] == 'messageText') {
        text = _serviceText(
          content['text'] is Map ? (content['text'] as Map)['text'] : '',
          16384,
        );
      } else {
        text = _serviceText(
          content['caption'] is Map ? (content['caption'] as Map)['text'] : '',
          16384,
        );
        final type = content['@type'];
        if (type == 'messagePhoto' && content['photo'] is Map) {
          final sizes = (content['photo'] as Map)['sizes'];
          if (sizes is List &&
              sizes.isNotEmpty &&
              sizes.last is Map &&
              (sizes.last as Map)['photo'] is Map) {
            media = Map<String, Object?>.from(
              (sizes.last as Map)['photo'] as Map,
            );
            mediaType = 'photo';
          }
        } else if (type == 'messageVideo' &&
            content['video'] is Map &&
            (content['video'] as Map)['video'] is Map) {
          media = Map<String, Object?>.from(
            (content['video'] as Map)['video'] as Map,
          );
          mediaType = 'video';
        } else if (type == 'messageAnimation' &&
            content['animation'] is Map &&
            (content['animation'] as Map)['animation'] is Map) {
          media = Map<String, Object?>.from(
            (content['animation'] as Map)['animation'] as Map,
          );
          mediaType = 'animation';
        }
        if (media == null)
          throw const TelegramException(
            500,
            'Telegram returned unsupported sponsored media.',
          );
      }
      final path = media == null ? null : await _sponsoredMedia(media);
      result.add(
        TelegramSponsoredMessage(
          messageId: message['message_id'] as int,
          title: _serviceText(message['title'], 1024),
          text: text,
          buttonText: _serviceText(message['button_text'], 1024),
          sponsorInfo: _serviceText(sponsor['info'], 4096),
          additionalInfo: _serviceText(message['additional_info'], 4096),
          url: url,
          isRecommended: message['is_recommended'] == true,
          mediaPath: path,
          mediaType: mediaType,
        ),
      );
    }
    return List.unmodifiable(result);
  }

  String _serviceText(Object? value, int maximum) {
    if (value == null) return '';
    if (value is! String || value.length > maximum || value.contains('\u0000'))
      throw const TelegramException(
        500,
        'Telegram returned unsupported service text.',
      );
    return value;
  }

  Future<String> _sponsoredMedia(Map<String, Object?> file) async {
    if (file['id'] is! int ||
        file['size'] is! int ||
        (file['size'] as int) > 50 * 1024 * 1024)
      throw const TelegramException(
        500,
        'Telegram sponsored media exceeds the supported display size.',
      );
    final downloaded = await request('downloadFile', {
      'file_id': file['id'],
      'priority': 1,
      'offset': 0,
      'limit': 0,
      'synchronous': true,
    }, const Duration(minutes: 2));
    final local = downloaded['local'];
    if (local is! Map ||
        local['is_downloading_completed'] != true ||
        local['path'] is! String)
      throw const TelegramException(
        503,
        'Telegram sponsored media is still downloading. Retry before displaying it.',
      );
    final String path;
    try {
      path = await checkedTelegramReadPath(
        configuration.filesDirectory,
        local['path'] as String,
      );
    } on TelegramCachePathException {
      throw const TelegramException(
        500,
        'Telegram returned an unsafe sponsored-media file.',
      );
    }
    final source = File(path);
    if (!await source.exists() || await source.length() != file['size'])
      throw const TelegramException(
        503,
        'Telegram sponsored media is incomplete.',
      );
    return path;
  }

  Future<void> markSponsoredMessageVisible(int chatId, int messageId) async {
    await privateDestination(chatId);
    await request('viewMessages', {
      'chat_id': chatId,
      'message_ids': [messageId],
      'source': {'@type': 'messageSourceChatHistory'},
      'force_read': false,
    });
  }

  Future<void> clickSponsoredMessage(
    int chatId,
    int messageId, {
    bool media = false,
    bool fromFullscreen = false,
  }) async {
    await privateDestination(chatId);
    await request('clickChatSponsoredMessage', {
      'chat_id': chatId,
      'message_id': messageId,
      'is_media_click': media,
      'from_fullscreen': fromFullscreen,
    });
  }

  Future<void> markChannelMessagesVisible(
    int chatId,
    List<int> messageIds,
  ) async {
    await privateDestination(chatId);
    if (messageIds.isEmpty || messageIds.length > 100)
      throw ArgumentError('Choose only the visible channel messages.');
    await request('viewMessages', {
      'chat_id': chatId,
      'message_ids': messageIds,
      'source': {'@type': 'messageSourceChatHistory'},
      'force_read': false,
    });
  }

  Future<void> acceptTermsOfService(
    String termsId, {
    required bool accepted,
  }) async {
    if (!accepted || termsId.isEmpty || termsId.length > 1024)
      throw ArgumentError(
        'Review and explicitly accept Telegram’s terms first.',
      );
    await request('acceptTermsOfService', {'terms_of_service_id': termsId});
  }

  String _boundedSecret(String value) {
    if (value.isEmpty || value.length > 1024 || value.contains('\u0000'))
      throw ArgumentError('Enter the requested Telegram verification value.');
    return value;
  }

  void _failPending(Object error) {
    for (final pending in _pending.values.toList()) {
      if (!pending.isCompleted) pending.completeError(error);
    }
  }

  Future<void> close() => _closeFuture ??= _closeOnce();
  Future<void> _closeOnce() async {
    if (_closed) return;
    _closed = true;
    _publishAuthorization(
      const TelegramAuthorization(TelegramAuthorizationStage.closing),
    );
    _failPending(
      const TelegramException(401, 'The Telegram account connection closed.'),
    );
    await _subscription.cancel();
    try {
      await transport.close();
    } finally {
      _publishAuthorization(
        const TelegramAuthorization(TelegramAuthorizationStage.closed),
      );
      await _updates.close();
      await _authorizationChanges.close();
      await _owner.close();
      _owners.remove(_ownerPath);
    }
  }
}
