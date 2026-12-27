import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:studio_storage/studio_storage.dart';
import 'package:studio_stream_services/studio_stream_services.dart';
import 'package:studio_telegram/studio_telegram.dart';

import 'application_secrets.dart';
import 'application_version.dart';
import 'oauth_browser.dart';

class _TelegramSecrets implements TelegramSecretStore {
  _TelegramSecrets(this.secrets);
  final ApplicationSecrets secrets;
  @override
  Future<String?> read(String key) => secrets.read(key);
  @override
  Future<void> write(String key, String value) => secrets.write(key, value);
  @override
  Future<void> remove(String key) => secrets.delete(key);
}

class _StreamSecrets implements StreamTokenStore {
  _StreamSecrets(this.secrets);
  final ApplicationSecrets secrets;
  @override
  Future<String?> read(String key) => secrets.read(key);
  @override
  Future<void> write(String key, String value) => secrets.write(key, value);
  @override
  Future<void> delete(String key) => secrets.delete(key);
}

/// Explicit account connections, independent of recording and transfer state.
/// Optional factories are dependency boundaries for protocol/lifecycle tests;
/// ordinary builds use the actual browser, official service client and TDLib.
class AccountConnections extends ChangeNotifier {
  AccountConnections({
    required this.support,
    required this.readSetting,
    required this.writeSetting,
    ApplicationSecrets? secretStore,
    Map<StreamPlatform, String>? publicClientIds,
    StreamServiceClient Function(StreamServiceConfig, StreamTokenStore)?
    streamClientFactory,
    Future<OAuthBrowserSession> Function({
      required String provider,
      String? iosCallbackScheme,
    })?
    browserOpener,
    Future<TdJsonTransport> Function()? telegramTransportOpener,
    this._telegramConfigurationFactory,
  }) : secrets = secretStore ?? ApplicationSecrets(support),
       _publicClientIds = publicClientIds == null
           ? null
           : Map.unmodifiable(publicClientIds),
       _streamClientFactory =
           streamClientFactory ??
           ((config, store) =>
               StreamServiceClient(config: config, tokenStore: store)),
       _browserOpener = browserOpener ?? OAuthBrowserSession.open,
       _telegramTransportOpener =
           telegramTransportOpener ?? (() => NativeTdJsonTransport.open());
  final Directory support;
  final Object? Function(String key) readSetting;
  final void Function(String key, Object? value) writeSetting;
  final ApplicationSecrets secrets;
  final Map<StreamPlatform, String>? _publicClientIds;
  final StreamServiceClient Function(StreamServiceConfig, StreamTokenStore)
  _streamClientFactory;
  final Future<OAuthBrowserSession> Function({
    required String provider,
    String? iosCallbackScheme,
  })
  _browserOpener;
  final Future<TdJsonTransport> Function() _telegramTransportOpener;
  final TelegramConfiguration Function(Directory)?
  _telegramConfigurationFactory;
  TelegramAccount? telegram;
  StreamSubscription<TelegramAuthorization>? _telegramChanges;
  final Map<StreamPlatform, StreamServiceClient> _services = {};
  final Map<StreamPlatform, StreamSubscription<ServiceAccount?>>
  _serviceChanges = {};
  final Map<StreamPlatform, String> serviceErrors = {};
  _StreamAuthorization? _authorization;
  _TelegramOpening? _telegramOpening;
  Future<void>? _initializing, _validationWork, _closeFuture;
  bool _disposed = false;
  bool get authorizing => _authorization != null;
  bool get telegramConnecting => _telegramOpening != null;
  String? telegramError;
  static const _telegramId = int.fromEnvironment('TELEGRAM_API_ID');
  static const _telegramHash = String.fromEnvironment('TELEGRAM_API_HASH');
  static final _packagedTelegram = WindowsTelegramRegistration.load();
  bool get telegramConfigured =>
      _telegramConfigurationFactory != null ||
      (_telegramId > 0 && _telegramHash.isNotEmpty) ||
      _packagedTelegram != null;

  String clientId(StreamPlatform platform) =>
      _publicClientIds?[platform] ??
      (platform == StreamPlatform.twitch
          ? const String.fromEnvironment('TWITCH_CLIENT_ID')
          : Platform.isIOS
          ? const String.fromEnvironment('GOOGLE_CLIENT_ID_IOS')
          : const String.fromEnvironment('GOOGLE_CLIENT_ID_WINDOWS'));
  bool configured(StreamPlatform platform) => clientId(platform).isNotEmpty;
  StreamServiceClient? service(StreamPlatform platform) => _services[platform];
  ServiceAccount? account(StreamPlatform platform) =>
      service(platform)?.account;

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  void _open() {
    if (_disposed) throw StateError('The account connections have closed.');
  }

  void _write(String key, Object? value) {
    if (!_disposed) writeSetting(key, value);
  }

  bool _current(StreamPlatform platform, StreamServiceClient client) =>
      !_disposed && identical(_services[platform], client);
  bool _active(_StreamAuthorization operation) =>
      !_disposed &&
      identical(_authorization, operation) &&
      !operation.cancellation.cancelled;
  bool _opening(_TelegramOpening operation) =>
      !_disposed &&
      identical(_telegramOpening, operation) &&
      !operation.stopped;

  Future<void> initialize() {
    _open();
    return _initializing ??= _initialize();
  }

  Future<void> _initialize() async {
    // A bundled client ID does not authorize contacting a user's accounts.
    for (final platform in StreamPlatform.values) {
      if (_disposed) return;
      if (configured(platform) &&
          readSetting('connected.${platform.name}') == true) {
        final client = _client(platform);
        try {
          await client.restore();
        } catch (error) {
          if (_current(platform, client)) {
            serviceErrors[platform] = _safeServiceError(error);
          }
        }
      }
    }
    if (_disposed) return;
    if (telegramConfigured && readSetting('connected.telegram') == true) {
      try {
        await connectTelegram();
      } catch (_) {
        if (!_disposed) {
          telegramError =
              'Telegram could not reconnect. Recordings remain on this device.';
        }
      }
    }
    _changed();
  }

  StreamServiceClient _client(StreamPlatform platform) {
    _open();
    return _services.putIfAbsent(platform, () {
      if (!configured(platform)) {
        throw StateError(
          'Account connections are unavailable in this build. Install a build configured by its distributor.',
        );
      }
      final client = _streamClientFactory(
        StreamServiceConfig(
          platform: platform,
          clientId: clientId(platform),
          clientPlatform: Platform.isIOS
              ? OAuthClientPlatform.ios
              : OAuthClientPlatform.desktop,
          manageBroadcasts: true,
          readChat: readSetting('stream.readChat.${platform.name}') == true,
          readSubscribers:
              readSetting('stream.readSubscribers.${platform.name}') == true,
          readStreamKey: readSetting('stream.readKey.${platform.name}') == true,
        ),
        _StreamSecrets(secrets),
      );
      _serviceChanges[platform] = client.accountChanges.listen(
        (account) {
          if (!_current(platform, client)) return;
          serviceErrors.remove(platform);
          if (account == null) _write('connected.${platform.name}', false);
          _changed();
        },
        onError: (Object error) {
          if (!_current(platform, client)) return;
          serviceErrors[platform] = _safeServiceError(error);
          _changed();
        },
      );
      return client;
    });
  }

  Future<void> connectStream(StreamPlatform platform) async {
    _open();
    if (authorizing) {
      throw StateError('Finish the current account sign-in first.');
    }
    if (!configured(platform)) {
      throw StateError(
        'Account connections are unavailable in this build. Install a build configured by its distributor.',
      );
    }
    final operation = _StreamAuthorization(platform);
    _authorization =
        operation; // Cancellation is available before browser.open.
    _changed();
    try {
      final client = operation.client = _client(platform);
      String? scheme;
      if (Platform.isIOS) {
        if (platform == StreamPlatform.youtube) {
          const suffix = '.apps.googleusercontent.com';
          final id = clientId(platform);
          if (!id.endsWith(suffix)) {
            throw StateError('Account sign-in is unavailable in this build.');
          }
          scheme =
              'com.googleusercontent.apps.${id.substring(0, id.length - suffix.length)}';
        } else {
          scheme = 'com.mediaworkspace.accounts';
        }
      }
      final browser = await _authorizationStep<OAuthBrowserSession>(
        operation,
        _browserOpener(provider: platform.name, iosCallbackScheme: scheme),
        closeLate: (late) => late.close(),
      );
      operation.browser = browser;
      if (!_active(operation)) {
        throw StateError('Account sign-in was cancelled.');
      }
      final attempt = operation.attempt = client.beginAuthorization(
        browser.redirectUri,
      );
      final callback = await _authorizationStep(
        operation,
        browser.authorize(attempt.authorizationUri),
      );
      if (!_active(operation)) {
        throw StateError('Account sign-in was cancelled.');
      }
      await _authorizationStep(
        operation,
        client.completeAuthorization(
          attempt,
          callback,
          cancellation: operation.cancellation,
        ),
      );
      if (!_active(operation)) {
        throw StateError('Account sign-in was cancelled.');
      }
      _write('connected.${platform.name}', true);
      serviceErrors.remove(platform);
    } on StreamServiceException {
      if (!_active(operation)) {
        throw StateError('Account sign-in was cancelled.');
      }
      rethrow;
    } catch (_) {
      if (!_active(operation)) {
        throw StateError('Account sign-in was cancelled.');
      }
      throw StateError(
        'Account sign-in could not be completed. Try again or check this build’s account setup.',
      );
    } finally {
      operation.client?.cancelAuthorizationIfPresent(operation.attempt);
      try {
        await operation.closeBrowser();
      } catch (_) {
        if (_active(operation)) {
          serviceErrors[platform] =
              'The account browser could not be closed. Close its sign-in window before trying again.';
        }
      }
      if (identical(_authorization, operation)) _authorization = null;
      _changed();
    }
  }

  Future<T> _authorizationStep<T>(
    _StreamAuthorization operation,
    Future<T> work, {
    Future<void> Function(T)? closeLate,
  }) {
    if (closeLate != null) {
      unawaited(
        work
            .then<void>((value) async {
              if (!_active(operation)) await closeLate(value);
            }, onError: (Object _) {})
            .catchError((Object _) {
              if (!_disposed) {
                serviceErrors[operation.platform] =
                    'An earlier account browser could not close cleanly. Its response will be ignored.';
                _changed();
              }
            }),
      );
    }
    return Future.any([
      work,
      operation.cancelled.future.then<T>(
        (_) => throw StateError('Account sign-in was cancelled.'),
      ),
    ]);
  }

  Future<void> cancelAuthorization() async {
    final operation = _authorization;
    _authorization = null;
    if (operation == null) return;
    operation.cancel();
    _changed();
    try {
      await operation.closeBrowser();
    } catch (_) {
      if (!_disposed) {
        serviceErrors[operation.platform] =
            'The account browser could not be closed. Its response will be ignored; close the sign-in window.';
        _changed();
      }
    }
  }

  Future<void> _releaseService(
    StreamPlatform platform,
    StreamServiceClient client, {
    required bool revoke,
  }) async {
    StreamSubscription<ServiceAccount?>? subscription;
    if (identical(_services[platform], client)) {
      _services.remove(platform);
      subscription = _serviceChanges.remove(platform);
    }
    await subscription?.cancel(); // Cancel before dispose closes its stream.
    try {
      if (revoke) await client.logout();
    } finally {
      await client.dispose();
    }
  }

  Future<void> disconnectStream(StreamPlatform platform) async {
    _open();
    if (_authorization?.platform == platform) await cancelAuthorization();
    if (_disposed) return;
    final client =
        _services[platform] ??
        (configured(platform) ? _client(platform) : null);
    _write('connected.${platform.name}', false);
    try {
      if (client != null) await _releaseService(platform, client, revoke: true);
    } finally {
      _changed();
    }
  }

  Future<void> setStreamPermissions(
    StreamPlatform platform, {
    required bool chat,
    required bool subscribers,
    required bool ingest,
  }) async {
    _open();
    if (_authorization?.platform == platform) await cancelAuthorization();
    if (_disposed) return;
    // Scopes change only after explicit browser reauthorization. Old saved grants
    // remain in secure storage, but the old live client is detached immediately.
    _write('stream.readChat.${platform.name}', chat);
    _write('stream.readSubscribers.${platform.name}', subscribers);
    _write('stream.readKey.${platform.name}', ingest);
    final client = _services[platform];
    try {
      if (client != null) {
        await _releaseService(platform, client, revoke: false);
      }
    } finally {
      _changed();
    }
  }

  Future<void> connectTelegram() {
    _open();
    if (_telegramOpening != null) return _telegramOpening!.work!;
    if (telegram != null &&
        telegram!.authorization.stage != TelegramAuthorizationStage.closed) {
      return Future.value();
    }
    if (!telegramConfigured) {
      throw StateError(
        'Telegram sharing is unavailable in this build. Install a build configured by its distributor.',
      );
    }
    final operation = _TelegramOpening();
    _telegramOpening = operation;
    final work = operation.work = _connectTelegram(operation);
    _changed();
    return work;
  }

  Future<T> _telegramStep<T>(
    _TelegramOpening operation,
    Future<T> future,
    Future<void> Function(T) closeLate,
  ) {
    // The underlying native open cannot be forcibly cancelled. Resolve the UI
    // promptly, then close any late result without assigning it or touching DB.
    unawaited(
      future
          .then<void>((value) async {
            if (!_opening(operation)) await closeLate(value);
          }, onError: (Object _) {})
          .catchError((Object _) {
            if (!_disposed && telegram == null) {
              telegramError =
                  'An earlier Telegram connection could not close cleanly. Try reconnecting.';
              _changed();
            }
          }),
    );
    return Future.any([
      future,
      operation.cancelled.future.then<T>(
        (_) => throw StateError('Telegram sign-in was cancelled.'),
      ),
    ]);
  }

  Future<void> _connectTelegram(_TelegramOpening operation) async {
    TdJsonTransport? transport;
    TelegramAccount? account;
    try {
      final old = telegram;
      telegram = null;
      await _telegramChanges?.cancel();
      _telegramChanges = null;
      await old?.close();
      if (!_opening(operation)) {
        throw StateError('Telegram sign-in was cancelled.');
      }
      final openedTransport = await _telegramStep<TdJsonTransport>(
        operation,
        _telegramTransportOpener(),
        (late) => late.close(),
      );
      transport = openedTransport;
      operation.transport = transport;
      if (!_opening(operation)) {
        throw StateError('Telegram sign-in was cancelled.');
      }
      final configuration =
          _telegramConfigurationFactory?.call(support) ??
          TelegramConfiguration(
            apiId: _packagedTelegram?.apiId ?? _telegramId,
            apiHash: _packagedTelegram?.apiHash ?? _telegramHash,
            sessionDirectory: Directory(
              p.join(support.path, 'telegram-account'),
            ),
            deviceModel: Platform.isIOS ? 'iPad' : 'Windows',
            applicationVersion: applicationVersion,
          );
      final openedAccount = await _telegramStep<TelegramAccount>(
        operation,
        TelegramAccount.open(
          transport: openedTransport,
          configuration: configuration,
          secrets: _TelegramSecrets(secrets),
        ),
        (late) => late.close(),
      );
      account = openedAccount;
      if (!_opening(operation)) {
        throw StateError('Telegram sign-in was cancelled.');
      }
      telegram = openedAccount;
      _telegramChanges = openedAccount.authorizationChanges.listen(
        (state) {
          if (!_disposed && identical(telegram, openedAccount)) {
            if (state.stage == TelegramAuthorizationStage.ready) {
              _write('connected.telegram', true);
            }
            _changed();
          }
        },
        onError: (Object _) {
          if (!_disposed && identical(telegram, openedAccount)) {
            telegramError =
                'Telegram needs to reconnect. Existing recordings have been kept.';
            _changed();
          }
        },
      );
      if (openedAccount.ready) _write('connected.telegram', true);
      telegramError = null;
      _changed();
    } catch (_) {
      if (account != null) {
        await account.close();
      } else {
        await transport?.close();
      }
      if (!_opening(operation)) {
        throw StateError('Telegram sign-in was cancelled.');
      }
      throw StateError(
        'Telegram could not connect. Check your connection and this build’s account setup.',
      );
    } finally {
      if (identical(_telegramOpening, operation)) _telegramOpening = null;
      _changed();
    }
  }

  Future<void> _cancelTelegramOpening() async {
    final operation = _telegramOpening;
    _telegramOpening = null;
    if (operation == null) return;
    operation.stop();
    await operation.transport?.close();
  }

  Future<void> switchTelegramToPhone() async {
    _open();
    final account = telegram;
    if (account == null ||
        account.authorization.stage !=
            TelegramAuthorizationStage.otherDeviceConfirmation) {
      return;
    }
    await account.cancelQr();
    if (_disposed || !identical(telegram, account)) return;
    await connectTelegram();
  }

  Future<void> disconnectTelegram() async {
    _open();
    await _cancelTelegramOpening();
    if (_disposed) return;
    final account = telegram;
    telegram = null;
    final subscription = _telegramChanges;
    _telegramChanges = null;
    await subscription?.cancel();
    _write('connected.telegram', false);
    _changed();
    try {
      if (account?.ready == true) {
        await account!.logOut();
      } else {
        await account?.cancelQr();
      }
    } finally {
      await account?.close();
      _changed();
    }
  }

  Future<void> validateSessions() {
    if (_disposed) return Future.value();
    return _validationWork ??= _validateSessions().whenComplete(
      () => _validationWork = null,
    );
  }

  Future<void> _validateSessions() async {
    final entries = _services.entries.toList();
    for (final entry in entries) {
      if (!_current(entry.key, entry.value)) continue;
      try {
        await entry.value.validateSession();
        if (_current(entry.key, entry.value)) serviceErrors.remove(entry.key);
      } catch (error) {
        if (_current(entry.key, entry.value)) {
          serviceErrors[entry.key] = _safeServiceError(error);
        }
      }
    }
    _changed();
  }

  StorageProvider telegramProvider(
    String id,
    int chatId, {
    TelegramSegmentProbe? segmentProbe,
  }) => _ConnectedTelegramProvider(
    id: id,
    account: () => telegram,
    segmentProbe: segmentProbe,
    chatId: chatId,
    work: Directory(p.join(support.path, 'telegram-work', id)),
  );

  Future<void> close() => _closeFuture ??= _close();
  Future<void> _close() async {
    _disposed =
        true; // Every async continuation checks this before SQLite/state.
    await cancelAuthorization();
    try {
      await _cancelTelegramOpening();
    } catch (_) {
      /* Native close is already cancelling. */
    }
    final telegramSubscription = _telegramChanges;
    _telegramChanges = null;
    await telegramSubscription?.cancel();
    final account = telegram;
    telegram = null;
    final subscriptions = _serviceChanges.values.toList();
    _serviceChanges.clear();
    final clients = _services.values.toList();
    _services.clear();
    for (final subscription in subscriptions) {
      await subscription.cancel();
    }
    try {
      await account?.close();
      for (final client in clients) {
        await client.dispose();
      }
    } finally {
      // Tokens remain protected on device. Closing does not revoke grants or
      // stop independent native recording/streaming output.
      super.dispose();
    }
  }
}

String _safeServiceError(Object error) {
  if (error is StreamServiceException &&
      {'connection', 'timeout', 'serviceUnavailable'}.contains(error.code)) {
    return 'The streaming service could not be reached. Check your connection and try again. Local recordings are safe.';
  }
  if (error is StreamServiceException && error.code == 'rateLimited') {
    return 'The streaming service asked us to wait before trying again.';
  }
  return 'Reconnect this account to restore its streaming controls. Local recordings are safe.';
}

extension on StreamServiceClient {
  void cancelAuthorizationIfPresent(OAuthAttempt? attempt) {
    if (attempt != null) cancelAuthorization(attempt);
  }
}

class _StreamAuthorization {
  _StreamAuthorization(this.platform);
  final StreamPlatform platform;
  final cancellation = ServiceCancellation();
  final cancelled = Completer<void>();
  StreamServiceClient? client;
  OAuthAttempt? attempt;
  OAuthBrowserSession? browser;
  Future<void>? _closing;
  void cancel() {
    cancellation.cancel();
    if (!cancelled.isCompleted) cancelled.complete();
    client?.cancelAuthorizationIfPresent(attempt);
  }

  Future<void> closeBrowser() {
    final current = browser;
    if (current == null) return Future.value();
    return _closing ??= current.close().timeout(
      const Duration(seconds: 5),
      onTimeout: () =>
          throw StateError('The account browser did not close in time.'),
    );
  }
}

class _TelegramOpening {
  final cancelled = Completer<void>();
  bool stopped = false;
  TdJsonTransport? transport;
  Future<void>? work;
  void stop() {
    if (stopped) return;
    stopped = true;
    cancelled.complete();
  }
}

bool usesTelegramStorage(StorageProvider provider) =>
    provider is TelegramStorageProvider ||
    provider is _ConnectedTelegramProvider;

/// Keeps durable jobs attached to their configured account while it reconnects.
class _ConnectedTelegramProvider
    implements StorageProvider, RelocatedUploadProvider {
  _ConnectedTelegramProvider({
    required this.id,
    required this.account,
    required this.chatId,
    required this.work,
    required this.segmentProbe,
  });
  @override
  final String id;
  final TelegramAccount? Function() account;
  final int chatId;
  final Directory work;
  final TelegramSegmentProbe? segmentProbe;
  @override
  ProviderCapabilities get capabilities => const ProviderCapabilities(
    resumable: true,
    independentIntegrityVerification: false,
    maximumFileBytes: 1800000000,
  );
  TelegramStorageProvider get _provider {
    final current = account();
    if (current == null || !current.ready) {
      throw const ProviderFailure(
        'Sign in to Telegram to finish sharing.',
        retryable: true,
        requiresAuthentication: true,
      );
    }
    return TelegramStorageProvider(
      id: id,
      account: current,
      chatId: chatId,
      workDirectory: work,
      segmentProbe: segmentProbe,
    );
  }

  @override
  Future<void> checkAvailable() async => _provider.checkAvailable();
  @override
  Future<RemoteFile?> metadata(String key) async => _provider.metadata(key);
  @override
  Stream<RemoteFile> list({String prefix = ''}) async* {
    yield* _provider.list(prefix: prefix);
  }

  @override
  Future<RemoteFile> upload({
    required String sourcePath,
    required String key,
    required CancellationToken cancellation,
    required ProgressCallback onProgress,
    Map<String, Object?> metadata = const {},
  }) async => _provider.upload(
    sourcePath: sourcePath,
    key: key,
    cancellation: cancellation,
    onProgress: onProgress,
    metadata: metadata,
  );
  @override
  Future<RemoteFile> uploadRelocated({
    required String sourcePath,
    required String key,
    required CancellationToken cancellation,
    required ProgressCallback onProgress,
    Map<String, Object?> metadata = const {},
  }) async => _provider.uploadRelocated(
    sourcePath: sourcePath,
    key: key,
    cancellation: cancellation,
    onProgress: onProgress,
    metadata: metadata,
  );
  @override
  Future<RemoteFile> download({
    required String key,
    required String destinationPath,
    required CancellationToken cancellation,
    required ProgressCallback onProgress,
  }) async => _provider.download(
    key: key,
    destinationPath: destinationPath,
    cancellation: cancellation,
    onProgress: onProgress,
  );
}
