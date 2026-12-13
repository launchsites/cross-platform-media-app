import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';

import 'http.dart';
import 'models.dart';

part 'services.dart';
part 'chat.dart';

/// Short-lived, single-use authorization attempt. The verifier stays private in
/// memory. Do not persist attempts or print the callback URL/authorization code.
final class OAuthAttempt {
  OAuthAttempt._(
    this.provider,
    this.authorizationUri,
    this.redirectUri,
    this.createdUtc,
    this._state,
    this._verifier,
  );
  final StreamPlatform provider;
  final Uri authorizationUri, redirectUri;
  final DateTime createdUtc;
  final String _state, _verifier;
  @override
  String toString() => '${provider.name} authorization attempt';
}

/// Performs no networking at construction. Authentication, account APIs, and
/// chat start only after an explicit app action. Existing native RTMP output is
/// independent: disposing/logging out this client never stops a recording.
final class StreamServiceClient {
  StreamServiceClient({
    required this.config,
    required this.tokenStore,
    StreamHttpTransport? transport,
    Future<WebSocket> Function(Uri)? chatSocketConnector,
  }) : _transport = transport ?? IoStreamHttpTransport(),
       _chatSocketConnector =
           chatSocketConnector ?? ((uri) => WebSocket.connect(uri.toString()));
  final StreamServiceConfig config;
  final StreamTokenStore tokenStore;
  final StreamHttpTransport _transport;
  final Future<WebSocket> Function(Uri) _chatSocketConnector;
  final _lifetime = ServiceCancellation();
  ServiceCancellation _sessionCancellation = ServiceCancellation();
  int _sessionVersion = 0;
  Future<void> _storeWork = Future.value();
  final _accounts = StreamController<ServiceAccount?>.broadcast();
  OAuthAttempt? _attempt;
  _Tokens? _tokens;
  ServiceAccount? _account;
  Timer? _validationTimer;
  Future<void>? _refreshing;
  DateTime? _retryNotBefore;
  bool _disposed = false, _authBusy = false;
  final Map<String, DateTime> _chatPollAfter = {};
  final Set<String> _chatPolling = {};
  final Set<ServiceCancellation> _chatSessions = {};
  final Set<Future<void>> _chatWork = {};
  ServiceAccount? get account => _account;

  /// Hourly Twitch validation failures are reported here; callers must install
  /// an onError handler and show the safe connection/account message.
  Stream<ServiceAccount?> get accountChanges => _accounts.stream;
  String get _storeKey =>
      'stream-session-v1-${config.platform.name}-${sha256.convert(utf8.encode('${config.clientPlatform.name}:${config.clientId}'))}';
  Uri get _tokenEndpoint => Uri.parse(
    config.platform == StreamPlatform.twitch
        ? 'https://id.twitch.tv/oauth2/token'
        : 'https://oauth2.googleapis.com/token',
  );

  void _ready() {
    if (_disposed)
      throw const StreamServiceException(
        'disposed',
        'This service connection has been closed.',
      );
  }

  OAuthAttempt beginAuthorization(Uri redirectUri) {
    _ready();
    if (_authBusy)
      throw const StreamServiceException(
        'busy',
        'Account connection is already finishing.',
      );
    _validateRedirect(redirectUri);
    final verifier = _randomString(64), state = _randomString(32);
    final query = <String, String>{
      'client_id': config.clientId,
      'redirect_uri': redirectUri.toString(),
      'response_type': 'code',
      'scope': config.scopes.join(' '),
      'state': state,
      'code_challenge': base64UrlEncode(
        sha256.convert(ascii.encode(verifier)).bytes,
      ).replaceAll('=', ''),
      'code_challenge_method': 'S256',
      if (config.platform == StreamPlatform.youtube) 'access_type': 'offline',
      if (config.platform == StreamPlatform.youtube) 'prompt': 'consent',
    };
    return _attempt = OAuthAttempt._(
      config.platform,
      Uri.https(
        config.platform == StreamPlatform.twitch
            ? 'id.twitch.tv'
            : 'accounts.google.com',
        config.platform == StreamPlatform.twitch
            ? '/oauth2/authorize'
            : '/o/oauth2/v2/auth',
        query,
      ),
      redirectUri,
      DateTime.now().toUtc(),
      state,
      verifier,
    );
  }

  void cancelAuthorization(OAuthAttempt attempt) {
    if (identical(_attempt, attempt)) _attempt = null;
  }

  void _validateRedirect(Uri uri) {
    if (uri.toString().length > 2048 ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment) {
      throw ArgumentError('Use the exact registered OAuth callback URL.');
    }
    if (config.clientPlatform == OAuthClientPlatform.desktop) {
      if (uri.scheme != 'http' ||
          !{'127.0.0.1', '::1'}.contains(uri.host) ||
          !uri.hasPort ||
          uri.port < 1024 ||
          uri.port > 65535) {
        throw ArgumentError(
          'Desktop sign-in requires an explicit loopback IP callback and port.',
        );
      }
    } else if (!RegExp(
          r'^[a-z][a-z0-9+.-]*\.[a-z0-9+.-]+$',
        ).hasMatch(uri.scheme) ||
        {'http', 'https', 'file'}.contains(uri.scheme) ||
        uri.hasAuthority ||
        !uri.path.startsWith('/') ||
        uri.path.startsWith('//')) {
      throw ArgumentError(
        'iPad sign-in requires the registered application callback scheme.',
      );
    }
  }

  Future<ServiceAccount> completeAuthorization(
    OAuthAttempt attempt,
    Uri callbackUri, {
    ServiceCancellation? cancellation,
  }) async {
    _ready();
    if (_authBusy || !identical(_attempt, attempt)) {
      throw const StreamServiceException(
        'invalidCallback',
        'Start a new account connection and try again.',
      );
    }
    _attempt =
        null; // Every callback consumes the attempt, including rejection.
    final age = DateTime.now().toUtc().difference(attempt.createdUtc);
    final parameters = callbackUri.queryParametersAll;
    if (age.isNegative ||
        age > const Duration(minutes: 10) ||
        callbackUri.toString().length > 16384 ||
        callbackUri.hasFragment ||
        !_sameRedirect(callbackUri, attempt.redirectUri) ||
        parameters['state']?.length != 1 ||
        !_constantEqual(parameters['state']!.single, attempt._state) ||
        parameters['code'] != null && parameters['code']!.length != 1 ||
        parameters['error'] != null && parameters['error']!.length != 1) {
      throw const StreamServiceException(
        'invalidCallback',
        'The sign-in response could not be verified. Start a new connection.',
      );
    }
    if (parameters.containsKey('error')) {
      throw const StreamServiceException(
        'accessDenied',
        'Account access was not approved. You can try connecting again.',
      );
    }
    final code = _safeString(parameters['code']?.single, 8192);
    final sessionVersion = _sessionVersion;
    _authBusy = true;
    try {
      final response = await _send(
        'POST',
        _tokenEndpoint,
        headers: {'Content-Type': 'application/x-www-form-urlencoded'},
        body: _form({
          'client_id': config.clientId,
          'code': code,
          'code_verifier': attempt._verifier,
          'grant_type': 'authorization_code',
          'redirect_uri': attempt.redirectUri.toString(),
        }),
        cancellation: cancellation,
      );
      _check(response, oauth: true);
      final tokens = _Tokens.fromResponse(
        response.data,
        fallbackScopes: config.scopes,
      );
      final account = await _loadAccount(tokens, cancellation: cancellation);
      _checkSession(sessionVersion, cancellation);
      await _save(tokens, sessionVersion);
      _checkSession(sessionVersion, cancellation);
      _tokens = tokens;
      _account = account;
      _accounts.add(account);
      _startValidation();
      return account;
    } finally {
      _authBusy = false;
    }
  }

  Future<ServiceAccount?> restore({ServiceCancellation? cancellation}) async {
    _ready();
    if (_authBusy)
      throw const StreamServiceException(
        'busy',
        'Account connection is already finishing.',
      );
    _authBusy = true;
    final sessionVersion = _sessionVersion;
    try {
      final raw = await _read();
      _checkSession(sessionVersion, cancellation);
      if (raw == null) return null;
      try {
        if (raw.length > 65536) throw const FormatException();
        final value = jsonDecode(raw);
        if (value is! Map<String, dynamic> ||
            value['schemaVersion'] != 1 ||
            value['provider'] != config.platform.name ||
            value['clientId'] != config.clientId) {
          throw const FormatException();
        }
        _tokens = _Tokens.fromStored(value);
      } catch (_) {
        await _forget();
        throw const StreamServiceException(
          'storedSession',
          'The saved account session could not be read. Connect the account again.',
        );
      }
      // Google token lifetimes are authoritative for refresh; Twitch requires
      // validation at startup and refreshes reactively on a 401 response.
      if (config.platform == StreamPlatform.youtube && _tokens!.expired) {
        await refresh(cancellation: cancellation);
      }
      try {
        _account = await _loadAccount(_tokens!, cancellation: cancellation);
      } on StreamServiceException catch (e) {
        if (e.statusCode != 401) rethrow;
        await refresh(cancellation: cancellation);
        _account = await _loadAccount(_tokens!, cancellation: cancellation);
      }
      _checkSession(sessionVersion, cancellation);
      _accounts.add(_account);
      _startValidation();
      return _account;
    } finally {
      _authBusy = false;
    }
  }

  Future<void> refresh({ServiceCancellation? cancellation}) {
    _ready();
    return _refreshing ??= _refresh(
      cancellation,
    ).whenComplete(() => _refreshing = null);
  }

  Future<void> _refresh(ServiceCancellation? cancellation) async {
    final previous = _tokens;
    final previousAccount = _account;
    final sessionVersion = _sessionVersion;
    if (previous?.refreshToken == null) {
      await _forget();
      throw const StreamServiceException(
        'reauthenticate',
        'Connect your account again to continue.',
      );
    }
    final response = await _send(
      'POST',
      _tokenEndpoint,
      headers: {'Content-Type': 'application/x-www-form-urlencoded'},
      body: _form({
        'client_id': config.clientId,
        'refresh_token': previous!.refreshToken!,
        'grant_type': 'refresh_token',
      }),
      cancellation: cancellation,
    );
    if (response.statusCode == 400 || response.statusCode == 401) {
      await _forget();
      throw const StreamServiceException(
        'reauthenticate',
        'Your account session expired or was disconnected. Connect it again.',
        statusCode: 401,
      );
    }
    _check(response, oauth: true);
    final next = _Tokens.fromResponse(
      response.data,
      fallbackScopes: previous.scopes,
      previousRefresh: previous.refreshToken,
    );
    _checkSession(sessionVersion, cancellation);
    await _save(next, sessionVersion); // Persist rotation before using it.
    _checkSession(sessionVersion, cancellation);
    _tokens = next;
    try {
      final fresh = await _loadAccount(next, cancellation: cancellation);
      _checkSession(sessionVersion, cancellation);
      if (previousAccount != null && fresh.id != previousAccount.id) {
        await _forget();
        throw const StreamServiceException(
          'identityChanged',
          'The connected account changed. Connect again before continuing.',
        );
      }
      _account = fresh;
      _accounts.add(fresh);
    } on StreamServiceException catch (error) {
      if (error.statusCode == 401 || error.code == 'clientMismatch')
        await _forget();
      rethrow;
    }
  }

  Future<void> logout({
    bool revoke = true,
    ServiceCancellation? cancellation,
  }) async {
    _ready();
    final tokens = _tokens;
    // Cancel account work immediately, rather than waiting for revocation's
    // network deadline. A late exchange/refresh cannot restore this session.
    _sessionVersion++;
    _sessionCancellation.cancel();
    _sessionCancellation = ServiceCancellation();
    for (final session in _chatSessions.toList()) {
      session.cancel();
    }
    _tokens = null;
    _account = null;
    _accounts.add(null);
    try {
      if (revoke && tokens != null) {
        final response = await _send(
          'POST',
          Uri.parse(
            config.platform == StreamPlatform.twitch
                ? 'https://id.twitch.tv/oauth2/revoke'
                : 'https://oauth2.googleapis.com/revoke',
          ),
          headers: {'Content-Type': 'application/x-www-form-urlencoded'},
          body: _form(
            config.platform == StreamPlatform.twitch
                ? {'client_id': config.clientId, 'token': tokens.accessToken}
                : {'token': tokens.refreshToken ?? tokens.accessToken},
          ),
          cancellation: cancellation,
        );
        // An already-revoked token still means the device can sign out safely.
        if (response.statusCode != 400) _check(response, oauth: true);
      }
    } finally {
      await _forget();
    }
  }

  Future<void> _forget() async {
    _sessionVersion++;
    _sessionCancellation.cancel();
    _sessionCancellation = ServiceCancellation();
    _tokens = null;
    _account = null;
    _attempt = null;
    _validationTimer?.cancel();
    _validationTimer = null;
    for (final session in _chatSessions.toList()) {
      session.cancel();
    }
    if (!_accounts.isClosed) _accounts.add(null);
    try {
      _storeWork = _storeWork
          .catchError((Object _) {})
          .then((_) => tokenStore.delete(_storeKey));
      await _storeWork;
    } catch (_) {
      throw const StreamServiceException(
        'secureStorage',
        'The account session could not be removed from secure storage.',
      );
    }
  }

  Future<String?> _read() async {
    try {
      await _storeWork;
      return await tokenStore.read(_storeKey);
    } catch (_) {
      throw const StreamServiceException(
        'secureStorage',
        'The account session could not be read from secure storage.',
      );
    }
  }

  void _checkSession(int version, ServiceCancellation? cancellation) {
    _ready();
    cancellation?.throwIfCancelled();
    if (version != _sessionVersion)
      throw const StreamServiceException(
        'cancelled',
        'The account operation was cancelled.',
      );
  }

  Future<void> _save(_Tokens tokens, int version) async {
    final value = jsonEncode({
      'schemaVersion': 1,
      'provider': config.platform.name,
      'clientId': config.clientId,
      'accessToken': tokens.accessToken,
      'refreshToken': tokens.refreshToken,
      'expiresUtc': tokens.expiresUtc.toIso8601String(),
      'scopes': tokens.scopes.toList(),
    });
    try {
      _storeWork = _storeWork.catchError((Object _) {}).then((_) {
        _checkSession(version, null);
        return tokenStore.write(_storeKey, value);
      });
      await _storeWork;
    } on StreamServiceException {
      rethrow;
    } catch (_) {
      throw const StreamServiceException(
        'secureStorage',
        'The account session could not be saved securely. Connect again after checking device storage.',
      );
    }
  }

  void _startValidation() {
    _validationTimer?.cancel();
    if (config.platform != StreamPlatform.twitch) return;
    _validationTimer = Timer.periodic(const Duration(hours: 1), (_) {
      unawaited(
        validateSession().catchError((Object error) {
          if (!_disposed) _accounts.addError(error);
        }),
      );
    });
  }

  /// Call after foreground resumption as well, because iPad timers may suspend.
  Future<void> validateSession({ServiceCancellation? cancellation}) async {
    _ready();
    final tokens = _tokens;
    final sessionVersion = _sessionVersion;
    if (tokens == null) return;
    try {
      final fresh = await _loadAccount(tokens, cancellation: cancellation);
      _checkSession(sessionVersion, cancellation);
      if (_account != null && fresh.id != _account!.id) {
        await _forget();
        throw const StreamServiceException(
          'identityChanged',
          'The connected account changed. Connect again before continuing.',
        );
      }
      _account = fresh;
      _accounts.add(fresh);
    } on StreamServiceException catch (e) {
      if (e.statusCode == 401) {
        await refresh(cancellation: cancellation);
        _account = await _loadAccount(_tokens!, cancellation: cancellation);
        _accounts.add(_account);
      } else {
        if (e.code == 'clientMismatch') await _forget();
        rethrow;
      }
    }
  }

  Future<ServiceAccount> _loadAccount(
    _Tokens tokens, {
    ServiceCancellation? cancellation,
  }) async {
    if (config.platform == StreamPlatform.twitch) {
      final validation = await _send(
        'GET',
        Uri.parse('https://id.twitch.tv/oauth2/validate'),
        headers: {'Authorization': 'OAuth ${tokens.accessToken}'},
        cancellation: cancellation,
      );
      _check(validation, oauth: true);
      if (validation.data['client_id'] != config.clientId) {
        throw const StreamServiceException(
          'clientMismatch',
          'This account session belongs to a different application. Connect again.',
        );
      }
      final id = _safeString(validation.data['user_id'], 256);
      final scopes = _scopeSet(validation.data['scopes']);
      final users = await _send(
        'GET',
        Uri.parse('https://api.twitch.tv/helix/users'),
        headers: {
          'Authorization': 'Bearer ${tokens.accessToken}',
          'Client-Id': config.clientId,
        },
        cancellation: cancellation,
      );
      _check(users);
      final user = _items(users.data, 'data').single;
      if (user['id'] != id)
        throw const StreamServiceException(
          'identityChanged',
          'The service returned an unexpected account. Connect again.',
        );
      return ServiceAccount(
        platform: config.platform,
        id: id,
        displayName: _safeString(user['display_name'], 256),
        login: _safeString(user['login'], 256),
        grantedScopes: scopes,
        broadcasterType: user['broadcaster_type'] == null
            ? null
            : _safeString(user['broadcaster_type'], 64, allowEmpty: true),
      );
    }
    final response = await _send(
      'GET',
      _youtube('channels', {'part': 'id,snippet', 'mine': 'true'}),
      headers: {'Authorization': 'Bearer ${tokens.accessToken}'},
      cancellation: cancellation,
    );
    _check(response);
    final items = _items(response.data);
    if (items.isEmpty)
      throw const StreamServiceException(
        'channelRequired',
        'Create a YouTube channel in YouTube before connecting it for streaming.',
      );
    if (items.length != 1)
      throw const StreamServiceException(
        'accountSelection',
        'Select a single YouTube channel before connecting.',
      );
    final user = items.single, snippet = _map(items.single['snippet']);
    return ServiceAccount(
      platform: config.platform,
      id: _safeString(user['id'], 256),
      displayName: _safeString(snippet['title'], 256),
      login: _safeString(user['id'], 256),
      grantedScopes: tokens.scopes,
    );
  }

  Future<ServiceHttpResponse> _authorized(
    String method,
    Uri uri, {
    Map<String, Object?>? body,
    ServiceCancellation? cancellation,
  }) async {
    _ready();
    if (_tokens == null || _account == null)
      throw const StreamServiceException(
        'notConnected',
        'Connect your streaming account first.',
      );
    final sessionVersion = _sessionVersion;
    if (config.platform == StreamPlatform.youtube && _tokens!.expired)
      await refresh(cancellation: cancellation);
    Future<ServiceHttpResponse> request() {
      final tokens = _tokens;
      if (tokens == null)
        throw const StreamServiceException(
          'notConnected',
          'Connect your streaming account first.',
        );
      return _send(
        method,
        uri,
        headers: {
          'Authorization': 'Bearer ${tokens.accessToken}',
          if (config.platform == StreamPlatform.twitch)
            'Client-Id': config.clientId,
          if (body != null) 'Content-Type': 'application/json',
        },
        body: body == null ? null : jsonEncode(body),
        cancellation: cancellation,
      );
    }

    var response = await request();
    if (response.statusCode == 401) {
      await refresh(cancellation: cancellation);
      response = await request(); // One bounded refresh/retry; no request loop.
      if (response.statusCode == 401) await _forget();
    }
    _check(response);
    _checkSession(sessionVersion, cancellation);
    return response;
  }

  Future<ServiceHttpResponse> _send(
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
    String? body,
    ServiceCancellation? cancellation,
  }) async {
    _ready();
    cancellation?.throwIfCancelled();
    final retry = _retryNotBefore?.difference(DateTime.now().toUtc());
    if (retry != null && retry > Duration.zero)
      throw StreamServiceException(
        'rateLimited',
        'The service asked us to wait. Try again after its retry interval.',
        retryAfter: retry,
        statusCode: 429,
      );
    final combined = ServiceCancellation();
    final removeLifetime = _lifetime.listen(combined.cancel);
    final removeSession = _sessionCancellation.listen(combined.cancel);
    final remove = cancellation?.listen(combined.cancel);
    try {
      return await _transport.send(
        method,
        uri,
        headers: headers,
        body: body,
        cancellation: combined,
      );
    } on StreamServiceException {
      rethrow;
    } catch (_) {
      // Transport implementations and system HTTP errors may include request
      // URLs/headers. No raw exception is allowed into UI/diagnostics.
      throw const StreamServiceException(
        'connection',
        'The service request failed. Check your connection and try again.',
      );
    } finally {
      removeLifetime();
      removeSession();
      remove?.call();
    }
  }

  void _check(ServiceHttpResponse response, {bool oauth = false}) {
    final code = response.statusCode;
    if (code >= 200 && code < 300) return;
    final reason = _errorReason(response.data);
    final delay = serviceRetryAfter(response.headers, DateTime.now().toUtc());
    if (delay != null && delay > Duration.zero)
      _retryNotBefore = DateTime.now().toUtc().add(delay);
    if (code == 429 ||
        reason == 'rateLimitExceeded' ||
        reason == 'userRateLimitExceeded') {
      final retry = delay ?? const Duration(minutes: 1);
      _retryNotBefore = DateTime.now().toUtc().add(retry);
      throw StreamServiceException(
        'rateLimited',
        'The service asked us to wait before making another request.',
        statusCode: code,
        retryAfter: retry,
      );
    }
    if (reason == 'quotaExceeded' || reason == 'dailyLimitExceeded')
      throw StreamServiceException(
        'quotaExceeded',
        'The YouTube API quota is exhausted. Try again after the quota resets.',
        statusCode: code,
        retryAfter: delay,
      );
    if ({
      'liveStreamingNotEnabled',
      'insufficientLivePermissions',
      'livePermissionBlocked',
    }.contains(reason))
      throw StreamServiceException(
        'streamingNotEnabled',
        'Live streaming is unavailable for this account. Check live-streaming eligibility in YouTube Studio.',
        statusCode: code,
      );
    if ({
      'liveChatDisabled',
      'liveChatEnded',
      'liveChatNotFound',
    }.contains(reason))
      throw StreamServiceException(
        'chatUnavailable',
        'This broadcast chat is unavailable or has ended.',
        statusCode: code,
      );
    if (code == 401)
      throw const StreamServiceException(
        'reauthenticate',
        'Your streaming account needs to be connected again.',
        statusCode: 401,
      );
    if (code == 403)
      throw StreamServiceException(
        'permissionDenied',
        'The service did not allow this action. Check the account permissions and streaming eligibility.',
        statusCode: code,
      );
    if (code == 404)
      throw const StreamServiceException(
        'notFound',
        'The selected broadcast or account is no longer available.',
        statusCode: 404,
      );
    if (code == 400 && oauth)
      throw const StreamServiceException(
        'authorizationFailed',
        'The account authorization was rejected. Check the registered client ID and callback URL, then connect again.',
        statusCode: 400,
      );
    if (code >= 500)
      throw StreamServiceException(
        'serviceUnavailable',
        'The streaming service is temporarily unavailable. Try again later.',
        statusCode: code,
        retryAfter: delay,
      );
    throw StreamServiceException(
      'requestRejected',
      'The streaming service rejected this request. Check the selected broadcast and settings.',
      statusCode: code,
    );
  }

  void _scope(String scope) {
    if (_account?.grantedScopes.contains(scope) != true)
      throw const StreamServiceException(
        'scopeRequired',
        'Reconnect your account and approve permission for this feature.',
      );
  }

  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _sessionVersion++;
    _sessionCancellation.cancel();
    _validationTimer?.cancel();
    _lifetime.cancel();
    for (final session in _chatSessions.toList()) {
      session.cancel();
    }
    await Future.wait(_chatWork.toList());
    _attempt = null;
    _tokens = null;
    _account = null;
    await _accounts.close();
  }
}

final class _Tokens {
  _Tokens(this.accessToken, this.refreshToken, this.expiresUtc, this.scopes);
  final String accessToken;
  final String? refreshToken;
  final DateTime expiresUtc;
  final Set<String> scopes;
  bool get expired => !expiresUtc.isAfter(
    DateTime.now().toUtc().add(const Duration(seconds: 30)),
  );
  factory _Tokens.fromResponse(
    Map<String, Object?> data, {
    required Set<String> fallbackScopes,
    String? previousRefresh,
  }) {
    final tokenType = data['token_type'];
    if (tokenType is! String || tokenType.toLowerCase() != 'bearer')
      throw const StreamServiceException(
        'invalidResponse',
        'The service returned an unsupported account token.',
      );
    final expiry = data['expires_in'];
    if (expiry is! int || expiry < 1 || expiry > 31536000)
      throw const StreamServiceException(
        'invalidResponse',
        'The service returned an invalid token expiry.',
      );
    return _Tokens(
      _safeString(data['access_token'], 16384),
      data['refresh_token'] == null
          ? previousRefresh
          : _safeString(data['refresh_token'], 16384),
      DateTime.now().toUtc().add(Duration(seconds: expiry)),
      data.containsKey('scope') ? _scopeSet(data['scope']) : fallbackScopes,
    );
  }
  factory _Tokens.fromStored(Map<String, Object?> value) {
    final expires = DateTime.tryParse(value['expiresUtc'] as String? ?? '');
    if (expires == null || !expires.isUtc) throw const FormatException();
    return _Tokens(
      _safeString(value['accessToken'], 16384),
      value['refreshToken'] == null
          ? null
          : _safeString(value['refreshToken'], 16384),
      expires,
      _scopeSet(value['scopes']),
    );
  }
}

String _form(Map<String, String> values) => values.entries
    .map(
      (e) =>
          '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}',
    )
    .join('&');
String _randomString(int bytes) {
  final random = Random.secure();
  return base64UrlEncode(
    List.generate(bytes, (_) => random.nextInt(256)),
  ).replaceAll('=', '');
}

bool _sameRedirect(Uri callback, Uri expected) =>
    callback.scheme == expected.scheme &&
    callback.authority == expected.authority &&
    callback.hasAuthority == expected.hasAuthority &&
    callback.path == expected.path;
bool _constantEqual(String a, String b) {
  if (a.length != b.length) return false;
  var difference = 0;
  for (var i = 0; i < a.length; i++) {
    difference |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
  }
  return difference == 0;
}

String _safeString(Object? value, int maximum, {bool allowEmpty = false}) {
  if (value is! String ||
      value.length > maximum ||
      (!allowEmpty && value.trim().isEmpty) ||
      RegExp(r'[\x00-\x1f\x7f]').hasMatch(value)) {
    throw const StreamServiceException(
      'invalidResponse',
      'The service returned an invalid response.',
    );
  }
  return value;
}

Map<String, Object?> _map(Object? value) {
  if (value is! Map<String, dynamic>)
    throw const StreamServiceException(
      'invalidResponse',
      'The service returned an invalid response.',
    );
  return value;
}

List<Map<String, Object?>> _items(
  Map<String, Object?> value, [
  String key = 'items',
]) {
  final items = value[key];
  if (items is! List || items.length > 1000)
    throw const StreamServiceException(
      'invalidResponse',
      'The service returned an invalid response.',
    );
  return items.map(_map).toList();
}

Set<String> _scopeSet(Object? raw) {
  final values = raw is String ? raw.split(' ') : raw;
  if (values is! List || values.length > 100)
    throw const StreamServiceException(
      'invalidResponse',
      'The service returned invalid account permissions.',
    );
  return {
    for (final item in values)
      if (item != '') _safeString(item, 256),
  };
}

String? _errorReason(Map<String, Object?> response) {
  final error = response['error'];
  if (error is! Map) return null;
  final errors = error['errors'];
  if (errors is List && errors.isNotEmpty && errors.first is Map) {
    final reason = (errors.first as Map)['reason'];
    return reason is String && reason.length < 100 ? reason : null;
  }
  return null;
}

Uri _youtube(String resource, Map<String, String> parameters) =>
    Uri.https('www.googleapis.com', '/youtube/v3/$resource', parameters);
Uri _twitch(String resource, Map<String, String> parameters) =>
    Uri.https('api.twitch.tv', '/helix/$resource', parameters);
