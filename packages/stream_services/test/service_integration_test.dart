import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:studio_stream_services/studio_stream_services.dart';
import 'package:test/test.dart';

const access = 'TEST_ONLY_ACCESS_SENTINEL';
const refreshToken = 'TEST_ONLY_REFRESH_SENTINEL';
const rotatedAccess = 'TEST_ONLY_ROTATED_ACCESS';
const rotatedRefresh = 'TEST_ONLY_ROTATED_REFRESH';
const streamKey = 'TEST_ONLY_STREAM_KEY';

void main() {
  late _Server server;
  final clients = <StreamServiceClient>[];
  setUp(() async => server = await _Server.open());
  tearDown(() async {
    for (final client in clients.reversed) {
      await client.dispose();
    }
    clients.clear();
    await server.close();
    expect(server.failures, isEmpty);
  });

  StreamServiceClient client({
    StreamPlatform platform = StreamPlatform.twitch,
    OAuthClientPlatform clientPlatform = OAuthClientPlatform.desktop,
    bool allFeatures = true,
    _SecureStore? store,
    StreamHttpTransport? transport,
    Future<WebSocket> Function(Uri)? chatSocketConnector,
  }) {
    final value = StreamServiceClient(
      config: StreamServiceConfig(
        platform: platform,
        clientId: 'registered-public-client',
        clientPlatform: clientPlatform,
        manageBroadcasts: true,
        readChat: allFeatures,
        readSubscribers: allFeatures,
        readStreamKey: allFeatures,
      ),
      tokenStore: store ?? _SecureStore(),
      transport: transport,
      chatSocketConnector: chatSocketConnector,
    );
    clients.add(value);
    return value;
  }

  Future<ServiceAccount> signIn(StreamServiceClient value) async {
    final redirect = value.config.clientPlatform == OAuthClientPlatform.desktop
        ? Uri.parse(
            'http://127.0.0.1:43819/oauth/${value.config.platform.name}',
          )
        : Uri.parse('com.example.registered:/oauthredirect');
    final attempt = value.beginAuthorization(redirect);
    return value.completeAuthorization(
      attempt,
      redirect.replace(
        queryParameters: {
          'state': attempt.authorizationUri.queryParameters['state']!,
          'code': 'TEST_AUTHORIZATION_CODE',
        },
      ),
    );
  }

  Future<T> routed<T>(Future<T> Function() body) => HttpOverrides.runZoned(
    body,
    createHttpClient: (context) =>
        _RoutingOverrides(server.port).createHttpClient(context),
  );

  test(
    'PKCE callback is single-use, verifies state and exchanges without a client secret',
    () => routed(() async {
      final store = _SecureStore(), value = client(store: store);
      final redirect = Uri.parse('http://127.0.0.1:43819/oauth/twitch');
      final first = value.beginAuthorization(redirect);
      expect(first.authorizationUri.host, 'id.twitch.tv');
      expect(
        first.authorizationUri.queryParameters['code_challenge_method'],
        'S256',
      );
      expect(
        first.authorizationUri.toString(),
        isNot(contains('client_secret')),
      );
      final returned = redirect.replace(
        queryParameters: {
          'state': first.authorizationUri.queryParameters['state']!,
          'code': 'TEST_AUTHORIZATION_CODE',
        },
      );
      final account = await value.completeAuthorization(first, returned);
      expect(account.id, '42');
      expect(account.login, 'player');
      final tokenRequest = server.requests.singleWhere(
        (r) => r.uri.path == '/oauth2/token',
      );
      final form = Uri.splitQueryString(tokenRequest.body);
      expect(form['client_secret'], isNull);
      expect(form['grant_type'], 'authorization_code');
      expect(form['code_verifier']!.length, inInclusiveRange(43, 128));
      expect(
        base64UrlEncode(
          sha256.convert(ascii.encode(form['code_verifier']!)).bytes,
        ).replaceAll('=', ''),
        first.authorizationUri.queryParameters['code_challenge'],
      );
      expect(form['redirect_uri'], redirect.toString());
      expect(store.values.single, contains(refreshToken));
      final requests = server.requests.length;
      await expectLater(
        value.completeAuthorization(first, returned),
        throwsA(_error('invalidCallback')),
      );
      expect(server.requests.length, requests);
      expect(first.toString(), isNot(contains(form['code_verifier']!)));
    }),
  );

  test(
    'forged, duplicate and wrong-origin callbacks are refused before any token request',
    () => routed(() async {
      final value = client();
      final redirect = Uri.parse('http://127.0.0.1:43819/oauth/twitch');
      for (final kind in ['state', 'duplicate', 'origin', 'fragment']) {
        final attempt = value.beginAuthorization(redirect);
        final state = attempt.authorizationUri.queryParameters['state']!;
        final callback = switch (kind) {
          'state' => redirect.replace(
            queryParameters: {'state': 'forged', 'code': access},
          ),
          'duplicate' => redirect.replace(
            query: 'state=$state&state=$state&code=$access',
          ),
          'origin' => Uri.parse(
            'http://127.0.0.1:43820/oauth/twitch?state=$state&code=$access',
          ),
          _ => redirect.replace(
            queryParameters: {'state': state, 'code': access},
            fragment: 'unexpected',
          ),
        };
        await expectLater(
          value.completeAuthorization(attempt, callback),
          throwsA(_error('invalidCallback')),
        );
      }
      expect(server.requests, isEmpty);
      expect(
        () => value.beginAuthorization(
          Uri.parse('https://unrelated.example/callback'),
        ),
        throwsArgumentError,
      );
    }),
  );

  test(
    'iOS uses a registered custom-scheme PKCE flow and Google never uses device grants',
    () => routed(() async {
      final value = client(
        platform: StreamPlatform.youtube,
        clientPlatform: OAuthClientPlatform.ios,
      );
      expect(
        () => value.beginAuthorization(
          Uri.parse('http://127.0.0.1:43819/oauth/youtube'),
        ),
        throwsArgumentError,
      );
      final attempt = value.beginAuthorization(
        Uri.parse('com.example.registered:/oauthredirect'),
      );
      expect(attempt.authorizationUri.host, 'accounts.google.com');
      expect(
        attempt.authorizationUri.queryParameters['access_type'],
        'offline',
      );
      final result = await value.completeAuthorization(
        attempt,
        attempt.redirectUri.replace(
          queryParameters: {
            'state': attempt.authorizationUri.queryParameters['state']!,
            'code': 'TEST_IOS_CODE',
          },
        ),
      );
      expect(result.id, 'channel-player');
      final form = Uri.splitQueryString(
        server.requests.singleWhere((r) => r.uri.path == '/token').body,
      );
      expect(form['grant_type'], 'authorization_code');
      expect(form['client_secret'], isNull);
      expect(
        server.requests.any((r) => r.uri.path.contains('device')),
        isFalse,
      );
    }),
  );

  test(
    'concurrent 401 responses serialize refresh and durably replace rotating credentials',
    () => routed(() async {
      final store = _SecureStore(),
          value = client(store: store, allFeatures: false);
      await signIn(value);
      var refreshRequests = 0;
      server.custom = (request) async {
        if (request.uri.path == '/oauth2/token') {
          final form = Uri.splitQueryString(request.body);
          expect(form['refresh_token'], refreshToken);
          expect(form['client_secret'], isNull);
          refreshRequests++;
          await Future<void>.delayed(const Duration(milliseconds: 30));
          return _Reply(200, server.tokens(rotated: true));
        }
        if (request.uri.path == '/helix/streams' &&
            request.headers['authorization'] != 'Bearer $rotatedAccess') {
          return const _Reply(401, {'message': access});
        }
        return null;
      };
      final totals = await Future.wait([value.counters(), value.counters()]);
      expect(totals.map((e) => e.viewerCount), [7, 7]);
      expect(refreshRequests, 1);
      final persisted = jsonDecode(store.values.single) as Map;
      expect(persisted['accessToken'], rotatedAccess);
      expect(persisted['refreshToken'], rotatedRefresh);
    }),
  );

  test(
    'restoring a Twitch session validates provider ownership before exposing an account',
    () => routed(() async {
      final store = _SecureStore(), first = client(store: store);
      await signIn(first);
      await first.dispose();
      final second = client(store: store);
      final before = server.requests.length;
      expect((await second.restore())!.id, '42');
      expect(server.requests.skip(before).first.uri.path, '/oauth2/validate');
      expect(
        server.requests.skip(before).first.headers['authorization'],
        'OAuth $access',
      );
      server.custom = (request) async => request.uri.path == '/oauth2/validate'
          ? const _Reply(200, {
              'client_id': 'different-client',
              'user_id': '42',
              'scopes': <String>[],
            })
          : null;
      await expectLater(
        second.validateSession(),
        throwsA(_error('clientMismatch')),
      );
    }),
  );

  test(
    'read-modify-write YouTube title preserves editable metadata and verifies channel ownership',
    () => routed(() async {
      final value = client(platform: StreamPlatform.youtube);
      await signIn(value);
      await value.updateTitle(
        'A new broadcast title',
        broadcastId: 'broadcast-one',
      );
      final request = server.requests.singleWhere((r) => r.method == 'PUT');
      expect(request.uri.path, '/youtube/v3/videos');
      expect(request.uri.queryParameters, {'part': 'snippet'});
      final body = jsonDecode(request.body) as Map;
      expect(body['id'], 'broadcast-one');
      expect(body['snippet'], {
        'title': 'A new broadcast title',
        'description': 'Keep this description.',
        'tags': ['gameplay'],
        'categoryId': '20',
        'defaultLanguage': 'en',
        'defaultAudioLanguage': 'en',
      });
      server.custom = (request) async =>
          request.uri.path == '/youtube/v3/videos' && request.method == 'GET'
          ? const _Reply(200, {
              'items': [
                {
                  'id': 'other-video',
                  'snippet': {
                    'channelId': 'unrelated-channel',
                    'categoryId': '20',
                  },
                },
              ],
            })
          : null;
      await expectLater(
        value.updateTitle('Unsafe target', broadcastId: 'other-video'),
        throwsA(_error('permissionDenied')),
      );
      expect(server.requests.where((r) => r.method == 'PUT'), hasLength(1));
    }),
  );

  test(
    'official title, ingest and counter APIs preserve hidden/rounded counter meaning',
    () => routed(() async {
      final twitch = client();
      await signIn(twitch);
      await twitch.updateTitle('Playing with friends');
      final title = server.requests.singleWhere((r) => r.method == 'PATCH');
      expect(title.uri.path, '/helix/channels');
      expect(title.uri.queryParameters['broadcaster_id'], '42');
      expect(jsonDecode(title.body), {'title': 'Playing with friends'});
      final ingest = await twitch.ingest();
      expect(ingest.streamKey, streamKey);
      expect(ingest.toString(), isNot(contains(streamKey)));
      final counts = await twitch.counters();
      expect(counts.subscriberCount, 12);
      expect(counts.viewerCount, 7);
      final youtube = client(platform: StreamPlatform.youtube);
      await signIn(youtube);
      final available = await youtube.broadcasts();
      expect(available.single.liveChatId, 'live-chat-one');
      final youtubeIngest = await youtube.ingest(
        broadcastId: available.single.id,
      );
      expect(
        youtubeIngest.rtmpsEndpoint.toString(),
        'rtmps://a.rtmps.youtube.com/live2',
      );
      expect(youtubeIngest.streamKey, streamKey);
      final rounded = await youtube.counters(broadcastId: available.single.id);
      expect(rounded.subscriberCount, 1230);
      expect(rounded.subscriberCountRounded, isTrue);
      expect(rounded.viewerCount, 5);
      server.hiddenSubscriberCount = true;
      final hidden = await youtube.counters();
      expect(hidden.subscriberCount, isNull);
      expect(hidden.subscriberCountHidden, isTrue);
      expect(hidden.subscriberCountRounded, isFalse);
    }),
  );

  test(
    'eligibility and rate-limit failures stay explicit and never expose provider error bodies',
    () => routed(() async {
      final value = client(platform: StreamPlatform.youtube);
      await signIn(value);
      server.custom = (request) async => const _Reply(403, {
        'error': {
          'message': access,
          'errors': [
            {'reason': 'liveStreamingNotEnabled'},
          ],
        },
      });
      await expectLater(
        value.checkEligibility(),
        throwsA(_error('streamingNotEnabled')),
      );
      server.custom = (request) async =>
          const _Reply(429, {'message': access}, {'retry-after': '30'});
      try {
        await value.counters();
        fail('Expected a rate limit.');
      } on StreamServiceException catch (error) {
        expect(error.code, 'rateLimited');
        expect(error.retryAfter, const Duration(seconds: 30));
        expect(error.toString(), isNot(contains(access)));
      }
      final requests = server.requests.length;
      await expectLater(value.broadcasts(), throwsA(_error('rateLimited')));
      expect(
        server.requests.length,
        requests,
        reason: 'Do not ignore the provider retry interval.',
      );
    }),
  );

  test(
    'YouTube polling carries cursors, enforces server interval and emits moderation removals',
    () => routed(() async {
      final value = client(platform: StreamPlatform.youtube);
      await signIn(value);
      final first = await value.pollChat(liveChatId: 'live-chat-one');
      expect(first.nextPageToken, 'next-page');
      expect(first.pollingInterval, const Duration(seconds: 1));
      expect(first.events.map((e) => e.kind), [
        ChatEventKind.message,
        ChatEventKind.deleteMessage,
        ChatEventKind.deleteAuthor,
      ]);
      expect(first.events.first.text, 'Hello friends');
      expect(first.events[1].targetMessageId, 'message-one');
      expect(first.events[2].authorId, 'chat-user');
      final before = server.requests.length;
      await expectLater(
        value.pollChat(
          liveChatId: 'live-chat-one',
          pageToken: first.nextPageToken,
        ),
        throwsA(_error('pollTooSoon')),
      );
      expect(server.requests.length, before);
      await Future<void>.delayed(
        first.pollingInterval + const Duration(milliseconds: 10),
      );
      await value.pollChat(
        liveChatId: 'live-chat-one',
        pageToken: first.nextPageToken,
      );
      expect(
        server.requests.last.uri.queryParameters['pageToken'],
        'next-page',
      );
    }),
  );

  test(
    'real Twitch chat socket reads messages and moderation, answers PING, and never sends chat',
    () => routed(() async {
      final received = <String>[];
      final joined = Completer<WebSocket>();
      server.onSocket = (socket) {
        socket.listen((frame) {
          final line = frame as String;
          received.add(line);
          if (line.startsWith('CAP '))
            socket.add(':tmi.twitch.tv 001 player :Welcome\r\n');
          if (line.startsWith('JOIN ')) {
            joined.complete(socket);
            socket.add(
              '@id=message-one;user-id=chat-user;display-name=Some\\sFriend;tmi-sent-ts=1796292000000 :friend!friend@friend PRIVMSG #player :Hello ',
            );
            socket.add(
              'friends\r\nPING :tmi.twitch.tv\r\n@target-msg-id=message-one :tmi.twitch.tv CLEARMSG #player :Hello friends\r\n@target-user-id=chat-user;tmi-sent-ts=1796292000100 :tmi.twitch.tv CLEARCHAT #player :friend\r\n',
            );
          }
        });
      };
      final value = client(
        chatSocketConnector: (uri) {
          expect(uri.toString(), 'wss://irc-ws.chat.twitch.tv:443');
          return server.connectChat();
        },
      );
      await signIn(value);
      final events = <ServiceChatEvent>[], errors = <Object>[];
      final ready = Completer<void>(), done = Completer<void>();
      final cancellation = ServiceCancellation();
      final subscription = value
          .watchChat(channelOrLiveChatId: 'player', cancellation: cancellation)
          .listen(
            (event) {
              events.add(event);
              if (events.length == 3) ready.complete();
            },
            onError: errors.add,
            onDone: done.complete,
          );
      await ready.future.timeout(const Duration(seconds: 5));
      await joined.future;
      expect(events.map((e) => e.kind), [
        ChatEventKind.message,
        ChatEventKind.deleteMessage,
        ChatEventKind.deleteAuthor,
      ]);
      expect(events.first.text, 'Hello friends');
      expect(events.first.displayName, 'Some Friend');
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(received, contains('PONG :tmi.twitch.tv\r\n'));
      expect(received.where((line) => line.startsWith('PASS ')), hasLength(1));
      expect(received.any((line) => line.startsWith('PRIVMSG ')), isFalse);
      cancellation.cancel();
      await done.future.timeout(const Duration(seconds: 5));
      await subscription.cancel();
      expect(errors, isEmpty);
    }),
  );

  test(
    'IO requests enforce cancellation, timeout, bounded parsing and safe errors',
    () => routed(() async {
      final gate = Completer<void>(), reached = Completer<void>();
      server.custom = (request) async {
        if (!reached.isCompleted) reached.complete();
        await gate.future;
        return const _Reply(200, {'access_token': access});
      };
      final transport = IoStreamHttpTransport(
        timeout: const Duration(milliseconds: 100),
      );
      final cancellation = ServiceCancellation();
      final request = transport.send(
        'GET',
        Uri.parse('https://api.twitch.tv/helix/users'),
        cancellation: cancellation,
      );
      await reached.future;
      cancellation.cancel();
      await expectLater(request, throwsA(_error('cancelled')));
      await expectLater(
        transport.send('GET', Uri.parse('https://api.twitch.tv/helix/users')),
        throwsA(_error('timeout')),
      );
      gate.complete();
      server.custom = (_) async =>
          const _Reply.raw(200, '{"access_token":"TEST_ONLY_ACCESS_SENTINEL",');
      await expectLater(
        transport.send('GET', Uri.parse('https://api.twitch.tv/helix/users')),
        throwsA(
          isA<StreamServiceException>().having(
            (e) => e.toString(),
            'safe error',
            isNot(contains(access)),
          ),
        ),
      );
      server.custom = (_) async =>
          _Reply.raw(200, jsonEncode({'secret': 'x' * 1048576}));
      await expectLater(
        transport.send('GET', Uri.parse('https://api.twitch.tv/helix/users')),
        throwsA(_error('invalidResponse')),
      );
      final count = server.requests.length;
      await expectLater(
        transport.send('GET', Uri.parse('http://api.twitch.tv/helix/users')),
        throwsA(_error('invalidEndpoint')),
      );
      await expectLater(
        transport.send('GET', Uri.parse('https://unrelated.example/')),
        throwsA(_error('invalidEndpoint')),
      );
      expect(server.requests.length, count);
    }),
  );

  test(
    'redirects are not followed and logout clears local credentials even if revocation fails',
    () => routed(() async {
      final store = _SecureStore(), value = client(store: store);
      await signIn(value);
      server.custom = (request) async {
        if (request.uri.path == '/oauth2/revoke')
          return const _Reply(503, {'message': refreshToken});
        return const _Reply(302, {}, {
          'location': 'https://unrelated.example/steal-token',
        });
      };
      final before = server.requests.length;
      await expectLater(value.counters(), throwsA(_error('requestRejected')));
      expect(server.requests.length, before + 1);
      await expectLater(value.logout(), throwsA(_error('serviceUnavailable')));
      expect(store.values, isEmpty);
      expect(value.account, isNull);
      expect(server.requests.last.uri.path, '/oauth2/revoke');
    }),
  );

  test(
    'scope-denied and secure-storage failures never turn into working-looking features',
    () => routed(() async {
      final store = _SecureStore(), value = client(store: store);
      server.validationScopes = const <String>[];
      await signIn(value);
      final before = server.requests.length;
      await expectLater(
        value.updateTitle('Permission is missing'),
        throwsA(_error('scopeRequired')),
      );
      expect(server.requests.length, before);
      store.throwOnRead = true;
      final restored = client(store: store);
      await expectLater(
        restored.restore(),
        throwsA(
          isA<StreamServiceException>()
              .having((e) => e.code, 'code', 'secureStorage')
              .having(
                (e) => e.toString(),
                'redacted',
                isNot(contains(refreshToken)),
              ),
        ),
      );
    }),
  );

  test(
    'logout racing a secure token write cannot recreate a connected session',
    () => routed(() async {
      final store = _SecureStore()
        ..writeGate = Completer<void>()
        ..writeStarted = Completer<void>();
      final value = client(store: store);
      final authorization = expectLater(
        signIn(value),
        throwsA(_error('cancelled')),
      );
      await store.writeStarted!.future.timeout(const Duration(seconds: 5));
      final logout = value.logout(revoke: false);
      expect(value.account, isNull);
      store.writeGate!.complete();
      await authorization;
      await logout;
      expect(store.values, isEmpty);
      expect(value.account, isNull);
    }),
  );

  test(
    'a revoked refresh token ends the session and preserves safe error text',
    () => routed(() async {
      final store = _SecureStore(),
          value = client(store: store, allFeatures: false);
      await signIn(value);
      server.custom = (request) async {
        if (request.uri.path == '/helix/streams' ||
            request.uri.path == '/oauth2/token') {
          return const _Reply(401, {'message': '$access $refreshToken'});
        }
        return null;
      };
      await expectLater(
        value.counters(),
        throwsA(
          isA<StreamServiceException>()
              .having((e) => e.code, 'reauthorization', 'reauthenticate')
              .having(
                (e) => e.toString(),
                'secret-free message',
                allOf(isNot(contains(access)), isNot(contains(refreshToken))),
              ),
        ),
      );
      expect(value.account, isNull);
      expect(store.values, isEmpty);
    }),
  );

  test(
    'cancelling a pending chat connection closes any socket that arrives late',
    () => routed(() async {
      final gate = Completer<WebSocket>(),
          connectionStarted = Completer<void>();
      final serverSocket = Completer<WebSocket>();
      server.onSocket = serverSocket.complete;
      final value = client(
        chatSocketConnector: (_) {
          connectionStarted.complete();
          return gate.future;
        },
      );
      await signIn(value);
      final cancellation = ServiceCancellation(), done = Completer<void>();
      final errors = <Object>[];
      final subscription = value
          .watchChat(channelOrLiveChatId: 'player', cancellation: cancellation)
          .listen((_) {}, onError: errors.add, onDone: done.complete);
      await connectionStarted.future;
      cancellation.cancel();
      await done.future.timeout(const Duration(seconds: 1));
      final lateSocket = await server.connectChat();
      final remote = await serverSocket.future;
      final remoteClosed = remote.drain<void>();
      gate.complete(lateSocket);
      await remoteClosed.timeout(const Duration(seconds: 1));
      await subscription.cancel();
      expect(errors, isEmpty);
    }),
  );

  test(
    'malformed token fields return safe errors without persisting a session',
    () => routed(() async {
      for (final replacement in [
        <String, Object?>{'token_type': 123},
        <String, Object?>{'expires_in': -1},
        <String, Object?>{'access_token': '$access\r\nInjected: value'},
      ]) {
        final store = _SecureStore(), value = client(store: store);
        server.custom = (_) async =>
            _Reply(200, {...server.tokens(), ...replacement});
        await expectLater(
          signIn(value),
          throwsA(
            isA<StreamServiceException>()
                .having((e) => e.code, 'response validation', 'invalidResponse')
                .having(
                  (e) => e.toString(),
                  'secret-free message',
                  isNot(contains(access)),
                ),
          ),
        );
        expect(store.values, isEmpty);
        expect(value.account, isNull);
      }
    }),
  );
}

Matcher _error(String code) => isA<StreamServiceException>().having(
  (e) => e.code,
  'safe error code',
  code,
);

// All provider HTTP requests use the production IO transport. Only the test-zone
// socket destination is routed to a real local HTTP server; production contains
// no substitute endpoint or fake service response implementation.
final class _RoutingOverrides extends HttpOverrides {
  _RoutingOverrides(this.port);
  final int port;
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      _RoutedClient(super.createHttpClient(context), port);
}

final class _RoutedClient implements HttpClient {
  _RoutedClient(this.actual, this.port);
  final HttpClient actual;
  final int port;
  Uri route(Uri uri) =>
      uri.replace(scheme: 'http', host: '127.0.0.1', port: port);
  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      actual.openUrl(method, route(url));
  @override
  Future<HttpClientRequest> getUrl(Uri url) => actual.getUrl(route(url));
  @override
  set connectionTimeout(Duration? value) => actual.connectionTimeout = value;
  @override
  Duration? get connectionTimeout => actual.connectionTimeout;
  @override
  set autoUncompress(bool value) => actual.autoUncompress = value;
  @override
  bool get autoUncompress => actual.autoUncompress;
  @override
  set userAgent(String? value) => actual.userAgent = value;
  @override
  String? get userAgent => actual.userAgent;
  @override
  void close({bool force = false}) => actual.close(force: force);
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _SecureStore implements StreamTokenStore {
  final Map<String, String> _values = {};
  Iterable<String> get values => _values.values;
  bool throwOnRead = false;
  Completer<void>? writeGate, writeStarted;
  @override
  Future<String?> read(String key) async {
    if (throwOnRead) throw StateError(refreshToken);
    return _values[key];
  }

  @override
  Future<void> write(String key, String value) async {
    if (writeStarted?.isCompleted == false) writeStarted!.complete();
    await writeGate?.future;
    _values[key] = value;
  }

  @override
  Future<void> delete(String key) async => _values.remove(key);
}

final class _Request {
  _Request(this.method, this.uri, this.headers, this.body);
  final String method, body;
  final Uri uri;
  final Map<String, String> headers;
}

final class _Reply {
  const _Reply(this.status, this.data, [this.headers = const {}]) : raw = null;
  const _Reply.raw(this.status, this.raw) : data = const {}, headers = const {};
  final int status;
  final Map<String, Object?> data;
  final Map<String, String> headers;
  final String? raw;
}

final class _Server {
  _Server(this.server);
  final HttpServer server;
  int get port => server.port;
  final requests = <_Request>[];
  final failures = <Object>[];
  final sockets = <WebSocket>[];
  final socketClients = <HttpClient>[];
  Future<WebSocket> connectChat() {
    // dart:io's default WebSocket HTTP client is cached across tests; each local
    // server requires its own routed handshake client rather than a stale port.
    final client = HttpClient();
    socketClients.add(client);
    return WebSocket.connect('ws://127.0.0.1:$port/chat', customClient: client);
  }

  Future<_Reply?> Function(_Request)? custom;
  void Function(WebSocket)? onSocket;
  bool hiddenSubscriberCount = false;
  List<String>? validationScopes;
  static Future<_Server> open() async {
    final value = _Server(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0),
    );
    value.server.listen((request) async {
      try {
        if (WebSocketTransformer.isUpgradeRequest(request)) {
          final socket = await WebSocketTransformer.upgrade(request);
          value.sockets.add(socket);
          value.onSocket?.call(socket);
          return;
        }
        final headers = <String, String>{};
        request.headers.forEach(
          (key, values) => headers[key.toLowerCase()] = values.join(','),
        );
        final captured = _Request(
          request.method,
          request.uri,
          headers,
          await utf8.decoder.bind(request).join(),
        );
        value.requests.add(captured);
        final reply =
            await value.custom?.call(captured) ?? value.reply(captured);
        request.response.statusCode = reply.status;
        request.response.headers.contentType = ContentType.json;
        reply.headers.forEach(request.response.headers.set);
        request.response.write(reply.raw ?? jsonEncode(reply.data));
        await request.response.close();
      } on HttpException {
        // Deliberate client abort while exercising cancellation/timeout.
      } on SocketException {
        // Deliberate client abort while exercising cancellation/timeout.
      } catch (error) {
        value.failures.add(error);
        await request.response.close();
      }
    });
    return value;
  }

  Map<String, Object?> tokens({bool rotated = false}) => {
    'access_token': rotated ? rotatedAccess : access,
    'refresh_token': rotated ? rotatedRefresh : refreshToken,
    'expires_in': 3600,
    'token_type': 'bearer',
    'scope': [
      'channel:manage:broadcast',
      'chat:read',
      'channel:read:subscriptions',
      'channel:read:stream_key',
      'https://www.googleapis.com/auth/youtube.force-ssl',
    ],
  };
  _Reply reply(_Request request) => switch (request.uri.path) {
    '/oauth2/token' || '/token' => _Reply(200, tokens()),
    '/oauth2/validate' => _Reply(200, {
      'client_id': 'registered-public-client',
      'user_id': '42',
      'login': 'player',
      'expires_in': 3600,
      'scopes':
          validationScopes ??
          [
            'channel:manage:broadcast',
            'chat:read',
            'channel:read:subscriptions',
            'channel:read:stream_key',
          ],
    }),
    '/helix/users' => const _Reply(200, {
      'data': [
        {
          'id': '42',
          'login': 'player',
          'display_name': 'Player',
          'broadcaster_type': 'affiliate',
        },
      ],
    }),
    '/helix/channels' =>
      request.method == 'PATCH'
          ? const _Reply(204, {})
          : const _Reply(200, {
              'data': [
                {'title': 'Existing title'},
              ],
            }),
    '/helix/streams' => const _Reply(200, {
      'data': [
        {'id': 'stream-one', 'viewer_count': 7},
      ],
    }),
    '/helix/subscriptions' => const _Reply(200, {'data': [], 'total': 12}),
    '/helix/streams/key' => const _Reply(200, {
      'data': [
        {'stream_key': streamKey},
      ],
    }),
    '/youtube/v3/channels' => _Reply(200, {
      'items': [
        {
          'id': 'channel-player',
          'snippet': {'title': 'Player'},
          'statistics': {
            'subscriberCount': '1230',
            'hiddenSubscriberCount': hiddenSubscriberCount,
          },
        },
      ],
    }),
    '/youtube/v3/videos' => const _Reply(200, {
      'items': [
        {
          'id': 'broadcast-one',
          'snippet': {
            'channelId': 'channel-player',
            'title': 'Old title',
            'description': 'Keep this description.',
            'tags': ['gameplay'],
            'categoryId': '20',
            'defaultLanguage': 'en',
            'defaultAudioLanguage': 'en',
            'thumbnails': {
              'default': {
                'url': 'https://images.example/unrelated-readonly-field',
              },
            },
          },
          'liveStreamingDetails': {'concurrentViewers': '5'},
        },
      ],
    }),
    '/youtube/v3/liveBroadcasts' => const _Reply(200, {
      'items': [
        {
          'id': 'broadcast-one',
          'snippet': {
            'channelId': 'channel-player',
            'title': 'Existing broadcast',
            'liveChatId': 'live-chat-one',
            'scheduledStartTime': '2026-12-03T12:00:00Z',
          },
          'contentDetails': {'boundStreamId': 'bound-stream'},
          'status': {'lifeCycleStatus': 'ready'},
        },
      ],
    }),
    '/youtube/v3/liveStreams' => const _Reply(200, {
      'items': [
        {
          'id': 'bound-stream',
          'snippet': {'channelId': 'channel-player'},
          'cdn': {
            'ingestionInfo': {
              'streamName': streamKey,
              'rtmpsIngestionAddress': 'rtmps://a.rtmps.youtube.com/live2',
            },
          },
        },
      ],
    }),
    '/youtube/v3/liveChat/messages' => const _Reply(200, {
      'nextPageToken': 'next-page',
      'pollingIntervalMillis': 1000,
      'items': [
        {
          'id': 'message-one',
          'snippet': {
            'type': 'textMessageEvent',
            'hasDisplayContent': true,
            'displayMessage': 'Hello friends',
            'publishedAt': '2026-12-03T10:00:00Z',
          },
          'authorDetails': {'channelId': 'chat-user', 'displayName': 'Friend'},
        },
        {
          'id': 'message-deleted',
          'snippet': {
            'type': 'messageDeletedEvent',
            'messageDeletedDetails': {'deletedMessageId': 'message-one'},
          },
        },
        {
          'id': 'user-banned',
          'snippet': {
            'type': 'userBannedEvent',
            'userBannedDetails': {
              'bannedUserDetails': {'channelId': 'chat-user'},
            },
          },
        },
      ],
    }),
    '/oauth2/revoke' || '/revoke' => const _Reply(200, {}),
    _ => const _Reply(404, {}),
  };
  Future<void> close() async {
    for (final socket in sockets) {
      await socket.close();
    }
    for (final client in socketClients) {
      client.close(force: true);
    }
    await server.close(force: true);
  }
}
