import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

/// The browser hosts sign-in; the service client checks state and exchanges PKCE.
class OAuthBrowserSession {
  OAuthBrowserSession._(this.provider, this.redirectUri, this._server);
  final String provider;
  final Uri redirectUri;
  final HttpServer? _server;
  final _callback = Completer<Uri>();
  StreamSubscription<HttpRequest>? _requests;
  bool _closed = false;
  static const _apple = MethodChannel('media_workspace/apple');

  static Future<OAuthBrowserSession> open({
    required String provider,
    String? iosCallbackScheme,
  }) async {
    if (!{'youtube', 'twitch'}.contains(provider)) {
      throw ArgumentError('Choose a supported account provider.');
    }
    if (Platform.isIOS) {
      if (iosCallbackScheme == null ||
          !RegExp(
            r'^[a-zA-Z][a-zA-Z0-9+.-]{2,180}$',
          ).hasMatch(iosCallbackScheme)) {
        throw StateError(
          'This build needs a registered account callback scheme.',
        );
      }
      return OAuthBrowserSession._(
        provider,
        Uri.parse('$iosCallbackScheme:/oauthredirect'),
        null,
      );
    }
    if (!Platform.isWindows) {
      throw UnsupportedError('Account sign-in requires Windows or iPadOS.');
    }
    return bindLoopback(provider: provider);
  }

  /// The Windows loopback adapter is independently exercisable on test hosts.
  static Future<OAuthBrowserSession> bindLoopback({
    required String provider,
  }) async {
    if (!{'youtube', 'twitch'}.contains(provider)) {
      throw ArgumentError('Choose a supported account provider.');
    }
    // Twitch requires an exactly registered redirect; Google desktop permits
    // an ephemeral loopback port. No callback listener binds a network interface.
    final server = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      provider == 'twitch' ? 43819 : 0,
    );
    final session = OAuthBrowserSession._(
      provider,
      Uri.parse('http://127.0.0.1:${server.port}/oauth/$provider'),
      server,
    );
    session._requests = server.listen(session._receive);
    return session;
  }

  Future<Uri> get callback => _callback.future;

  Future<void> _receive(HttpRequest request) async {
    final valid =
        request.method == 'GET' &&
        request.uri.path == redirectUri.path &&
        request.connectionInfo?.remoteAddress.isLoopback == true;
    request.response.headers
      ..contentType = ContentType.html
      ..set('Cache-Control', 'no-store')
      ..set(
        'Content-Security-Policy',
        "default-src 'none'; frame-ancestors 'none'",
      )
      ..set('Referrer-Policy', 'no-referrer');
    request.response.statusCode = valid ? HttpStatus.ok : HttpStatus.notFound;
    request.response.write(
      valid
          ? '<!doctype html><meta charset="utf-8"><title>Account connection</title><p>You can return to the application.</p>'
          : 'Not found',
    );
    try {
      await request.response.close();
    } on IOException {
      // A closed browser tab must not expose its callback in an error log.
    }
    if (valid && !_callback.isCompleted && !_closed) {
      _callback.complete(redirectUri.replace(query: request.uri.query));
    }
  }

  Future<Uri> authorize(Uri authorizationUri) async {
    final expected = provider == 'youtube'
        ? 'accounts.google.com'
        : 'id.twitch.tv';
    if (_closed ||
        authorizationUri.scheme != 'https' ||
        authorizationUri.host != expected ||
        authorizationUri.userInfo.isNotEmpty) {
      throw StateError('The account sign-in destination is invalid.');
    }
    if (Platform.isIOS) {
      final callback = await _apple
          .invokeMethod<String>('authorizeStreamAccount', {
            'provider': provider,
            'authorizationUrl': authorizationUri.toString(),
            'callbackScheme': redirectUri.scheme,
          })
          .timeout(const Duration(minutes: 5));
      if (callback == null) throw StateError('Account sign-in was cancelled.');
      return Uri.parse(callback);
    }
    if (!await launchUrl(
      authorizationUri,
      mode: LaunchMode.externalApplication,
    )) {
      throw StateError('Your browser could not be opened for account sign-in.');
    }
    return _callback.future.timeout(
      const Duration(minutes: 5),
      onTimeout: () =>
          throw StateError('Account sign-in timed out. Try again.'),
    );
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    if (!_callback.isCompleted) {
      _callback.completeError(StateError('Account sign-in cancelled.'));
    }
    // If no desktop caller awaited the callback, avoid an orphan async error.
    unawaited(_callback.future.then<void>((_) {}, onError: (Object _) {}));
    await _requests?.cancel();
    await _server?.close(force: true);
    if (Platform.isIOS) {
      await _apple.invokeMethod<void>('cancelStreamAuthorization');
    }
  }
}
