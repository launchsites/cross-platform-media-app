import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:studio_app/account_connections.dart';
import 'package:studio_app/application_secrets.dart';
import 'package:studio_app/connections_page.dart';
import 'package:studio_app/oauth_browser.dart';
import 'package:studio_app/telegram_sign_in_code.dart';
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';
import 'package:studio_stream_services/studio_stream_services.dart';
import 'package:studio_telegram/studio_telegram.dart';

// Real controller/SQLite/service-client state is exercised here. Browser, secure
// storage and TDLib protocol fixtures below are explicitly test-only. They do
// not establish physical browser authentication or real account verification.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  final fixtures = <_Fixture>[];
  setUp(
    () async =>
        root = await Directory.systemTemp.createTemp('studio-accounts-'),
  );
  tearDown(() async {
    for (final fixture in fixtures.reversed) {
      await fixture.close();
    }
    fixtures.clear();
    await root.delete(recursive: true);
  });
  _Fixture fixture({
    bool configured = true,
    Future<OAuthBrowserSession> Function({
      required String provider,
      String? iosCallbackScheme,
    })?
    browserOpener,
    Future<TdJsonTransport> Function()? telegramOpener,
  }) {
    final value = _Fixture(
      root,
      configured: configured,
      browserOpener: browserOpener,
      telegramOpener: telegramOpener,
    );
    fixtures.add(value);
    return value;
  }

  test(
    'offline startup does not read account secrets or open any account without consent',
    () async {
      final secrets = _MemorySecrets(root);
      final model = WorkspaceController(
        applicationDirectory: root,
        accountSecrets: secrets,
        recordingEngineFactory: (_) => UnsupportedRecordingEngine(),
      );
      try {
        await model.initialize();
        expect(model.error, isNull);
        expect(identical(model.connections!.secrets, secrets), isTrue);
        await model.connections!.initialize();
        expect(secrets.reads, 0);
        expect(secrets.writes, 0);
        expect(model.connections!.telegram, isNull);
        for (final platform in StreamPlatform.values) {
          expect(model.connections!.service(platform), isNull);
        }
        expect(model.database!.readSetting('connected.telegram'), isNull);
      } finally {
        await model.shutdown();
        model.dispose();
      }
    },
  );

  test(
    'cancelling before browser creation resolves promptly and closes its late result after SQLite closes',
    () async {
      final opening = Completer<OAuthBrowserSession>();
      final f = fixture(
        browserOpener: ({required provider, iosCallbackScheme}) =>
            opening.future,
      );
      final browser = _Browser('twitch');
      final pending = expectLater(
        f.accounts.connectStream(StreamPlatform.twitch),
        throwsStateError,
      );
      expect(f.accounts.authorizing, isTrue);
      await f.accounts.cancelAuthorization();
      await pending.timeout(const Duration(seconds: 1));
      expect(f.accounts.authorizing, isFalse);
      await f.close();
      opening.complete(browser);
      await _until(() => browser.closed);
      expect(browser.authorizeCalls, 0);
      expect(f.lateWrites, 0);
      expect(f.secrets.values, isEmpty);
      expect(f.transport.requests, isEmpty);
    },
  );

  test(
    'native browser cancellation discards a pending callback and never marks an account connected',
    () async {
      final browser = _Browser('twitch', hold: true);
      final f = fixture(
        browserOpener: ({required provider, iosCallbackScheme}) async =>
            browser,
      );
      final connecting = expectLater(
        f.accounts.connectStream(StreamPlatform.twitch),
        throwsStateError,
      );
      await _until(() => browser.authorizeCalls == 1);
      await f.accounts.cancelAuthorization();
      await connecting.timeout(const Duration(seconds: 1));
      expect(browser.closed, isTrue);
      expect(f.db.readSetting('connected.twitch'), isNull);
      expect(f.accounts.account(StreamPlatform.twitch), isNull);
      expect(f.secrets.values, isEmpty);
      expect(f.transport.requests, isEmpty);
    },
  );

  test(
    'late native TDLib open is closed without recreating account state or writing a closed database',
    () async {
      final nativeOpen = Completer<TdJsonTransport>();
      var opens = 0;
      final f = fixture(
        telegramOpener: () {
          opens++;
          return nativeOpen.future;
        },
      );
      final connecting = expectLater(
        f.accounts.connectTelegram(),
        throwsStateError,
      );
      await _until(() => opens == 1);
      expect(f.accounts.telegramConnecting, isTrue);
      await f.close();
      await connecting.timeout(const Duration(seconds: 1));
      final transport = _NativeTdFixture();
      nativeOpen.complete(transport);
      await _until(() => transport.closed);
      expect(transport.requests, isEmpty);
      expect(f.accounts.telegram, isNull);
      expect(f.lateWrites, 0);
    },
  );

  test(
    'foreground validation coalesces and tolerates permission changes to its service map',
    () async {
      final f = fixture();
      await f.accounts.connectStream(StreamPlatform.twitch);
      await f.accounts.connectStream(StreamPlatform.youtube);
      final gate = f.transport.validationGate = Completer<void>();
      final count = f.transport.validations;
      final first = f.accounts.validateSessions();
      final second = f.accounts.validateSessions();
      expect(identical(first, second), isTrue);
      await _until(() => f.transport.validations > count);
      await f.accounts.setStreamPermissions(
        StreamPlatform.youtube,
        chat: true,
        subscribers: false,
        ingest: false,
      );
      expect(f.accounts.service(StreamPlatform.youtube), isNull);
      gate.complete();
      await Future.wait([first, second]);
      expect(f.accounts.serviceErrors, isEmpty);
      expect(f.db.readSetting('stream.readChat.youtube'), isTrue);
      expect(f.accounts.account(StreamPlatform.twitch)!.id, '42');
      expect(f.transport.validations, count + 1);
      final inspect = sqlite3.open(
        p.join(root.path, 'metadata.sqlite'),
        mode: OpenMode.readOnly,
      );
      try {
        final settings = inspect
            .select('SELECT value_json FROM settings')
            .map((row) => row['value_json'])
            .join();
        expect(settings, isNot(contains(_access)));
        expect(settings, isNot(contains(_refresh)));
      } finally {
        inspect.close();
      }
      expect(f.secrets.values.values.join(), contains(_refresh));
    },
  );

  testWidgets(
    'hourly account errors are handled safely and notify the account UI',
    (tester) async {
      final f = fixture();
      try {
        var notifications = 0;
        f.accounts.addListener(() => notifications++);
        final connecting = f.accounts.connectStream(StreamPlatform.twitch);
        await tester.pump();
        await connecting;
        final before = notifications;
        f.transport.failValidation = true;
        await tester.pump(const Duration(hours: 1));
        await tester.pump();
        expect(
          f.accounts.serviceErrors[StreamPlatform.twitch],
          contains('could not be reached'),
        );
        expect(
          f.accounts.serviceErrors.values.join(),
          isNot(contains(_access)),
        );
        expect(notifications, greaterThan(before));
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await _closeInWidget(tester, f);
      }
    },
  );

  testWidgets(
    'Telegram sign-in opens directly to QR and rotates it without restarting the request',
    (tester) async {
      final host = _NativeTdFixture();
      final f = fixture(telegramOpener: () async => host);
      final semantics = tester.ensureSemantics();
      try {
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () => showTelegramSignIn(context, f.model),
                  child: const Text('Start test sign-in'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Start test sign-in'));
        await _pumpAccount(
          tester,
          () => host.sent('requestQrCodeAuthentication'),
        );
        expect(find.text('Sign in to Telegram'), findsOneWidget);
        expect(find.text('Streaming accounts'), findsNothing);
        expect(find.byType(TextField), findsNothing);
        expect(f.db.readSetting('connected.telegram'), isNull);

        const firstLink = 'tg://login?token=synthetic_example_one';
        const nextLink = 'tg://login?token=synthetic_example_two';
        host.auth('authorizationStateWaitOtherDeviceConfirmation', firstLink);
        await tester.pumpAndSettle();
        final code = find.byType(TelegramSignInCode);
        expect(tester.widget<TelegramSignInCode>(code).link, firstLink);
        expect(
          find.bySemanticsLabel('Telegram sign-in QR code'),
          findsOneWidget,
        );
        expect(find.textContaining(firstLink), findsNothing);
        final paintedCode = find.descendant(
          of: code,
          matching: find.byType(CustomPaint),
        );
        final firstPainter = tester.widget<CustomPaint>(paintedCode).painter!;

        host.auth('authorizationStateWaitOtherDeviceConfirmation', nextLink);
        await tester.pumpAndSettle();
        expect(tester.widget<TelegramSignInCode>(code).link, nextLink);
        expect(
          tester
              .widget<CustomPaint>(paintedCode)
              .painter!
              .shouldRepaint(firstPainter),
          isTrue,
        );
        expect(find.textContaining(nextLink), findsNothing);
        expect(host.count('requestQrCodeAuthentication'), 1);

        host.auth('authorizationStateWaitPassword');
        await tester.pumpAndSettle();
        expect(code, findsNothing);
        expect(
          find.text('Telegram two-step verification password'),
          findsOneWidget,
        );

        host.auth('authorizationStateReady');
        await tester.pumpAndSettle();
        expect(find.text('Start test sign-in'), findsOneWidget);
        expect(f.db.readSetting('connected.telegram'), isTrue);
        expect(host.count('logOut'), 0);
      } finally {
        semantics.dispose();
        await tester.pumpWidget(const SizedBox.shrink());
        await _closeInWidget(tester, f);
      }
    },
  );

  testWidgets(
    'phone fallback waits for pending QR logout and opens a fresh phone session',
    (tester) async {
      final qrHost = _NativeTdFixture();
      final phoneHost = _NativeTdFixture();
      var opens = 0;
      final f = fixture(
        telegramOpener: () async => opens++ == 0 ? qrHost : phoneHost,
      );
      try {
        await _mount(tester, f.model);
        final list = find
            .descendant(
              of: find.byType(ListView),
              matching: find.byType(Scrollable),
            )
            .first;
        final connect = find.text('Connect Telegram');
        await _reveal(tester, connect, list);
        await tester.tap(connect);
        await _pumpAccount(
          tester,
          () => qrHost.sent('requestQrCodeAuthentication'),
        );
        qrHost.auth(
          'authorizationStateWaitOtherDeviceConfirmation',
          'tg://login?token=synthetic_switch_attempt',
        );
        await tester.pumpAndSettle();
        // The new card can be shorter than the previous large-text panel.
        tester.state<ScrollableState>(list).position.jumpTo(0);
        await tester.pump();
        final usePhone = find.text('Use phone number instead');
        await _reveal(tester, usePhone, list);
        await tester.tap(usePhone);
        await _pumpAccount(tester, () => qrHost.sent('logOut'));
        await tester.pump();
        expect(opens, 1);
        expect(find.byType(TelegramSignInCode), findsNothing);

        qrHost.auth('authorizationStateClosed');
        await _pumpAccount(
          tester,
          () => phoneHost.sent('getAuthorizationState'),
        );
        await tester.pumpAndSettle();
        expect(qrHost.closed, isTrue);
        expect(phoneHost.count('requestQrCodeAuthentication'), 0);
        final phone = find.byType(TextField);
        tester.state<ScrollableState>(list).position.jumpTo(0);
        await tester.pump();
        await _reveal(tester, phone, list);
        expect(
          find.text('Phone number, including country code'),
          findsOneWidget,
        );
        await tester.enterText(phone, '+15550101010');
        await tester.testTextInput.receiveAction(TextInputAction.done);
        await _pumpAccount(
          tester,
          () => phoneHost.sent('setAuthenticationPhoneNumber'),
        );
        expect(qrHost.count('setAuthenticationPhoneNumber'), 0);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await _closeInWidget(tester, f);
      }
    },
  );

  testWidgets(
    'unconfigured account controls fit narrow large text and never ask for developer credentials',
    (tester) async {
      final f = fixture(configured: false);
      try {
        await _mount(tester, f.model);
        final scrollable = find
            .descendant(
              of: find.byType(ListView),
              matching: find.byType(Scrollable),
            )
            .first;
        await tester.scrollUntilVisible(
          find.textContaining('Telegram sharing is unavailable in this build.'),
          160,
          scrollable: scrollable,
        );
        expect(
          find.textContaining('Telegram sharing is unavailable in this build.'),
          findsOneWidget,
        );
        await _reveal(tester, find.text('Connect Telegram'), scrollable);
        expect(
          tester
              .widget<FilledButton>(
                find.widgetWithText(FilledButton, 'Connect Telegram'),
              )
              .onPressed,
          isNull,
        );
        await _reveal(tester, find.text('Twitch'), scrollable);
        await tester.tap(find.text('Twitch'));
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.text('Connect Twitch'),
          140,
          scrollable: scrollable,
        );
        await tester.pumpAndSettle();
        expect(
          tester
              .widget<FilledButton>(
                find.widgetWithText(FilledButton, 'Connect Twitch'),
              )
              .onPressed,
          isNull,
        );
        expect(find.byType(CheckboxListTile), findsNothing);
        expect(find.byType(TextField), findsNothing);
        expect(tester.takeException(), isNull);
        await _reveal(
          tester,
          find.text('Build setup details').last,
          scrollable,
        );
        final details = find.text('Build setup details').hitTestable().last;
        await tester.tap(details);
        await tester.pumpAndSettle();
        expect(find.text('About this build'), findsOneWidget);
        expect(
          find.textContaining('You do not need to enter developer IDs'),
          findsOneWidget,
        );
        expect(find.byType(TextField), findsNothing);
        expect(tester.takeException(), isNull);
        await tester.tap(find.text('Done'));
        await tester.pumpAndSettle();
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await _closeInWidget(tester, f);
      }
    },
  );

  testWidgets(
    'title dialog retains its controller through both cancel and update route transitions',
    (tester) async {
      final f = fixture();
      try {
        final connecting = f.accounts.connectStream(StreamPlatform.twitch);
        await tester.pump();
        await connecting;
        await _mount(tester, f.model);
        final scrollable = find
            .descendant(
              of: find.byType(ListView),
              matching: find.byType(Scrollable),
            )
            .first;
        await tester.scrollUntilVisible(
          find.text('Twitch'),
          180,
          scrollable: scrollable,
        );
        await tester.tap(find.text('Twitch'));
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.text('Change stream title'),
          180,
          scrollable: scrollable,
        );
        for (final action in ['Cancel', 'Update title']) {
          await _reveal(tester, find.text('Change stream title'), scrollable);
          await tester.tap(find.text('Change stream title'));
          // The page intentionally keeps an indeterminate busy indicator while
          // its user-owned dialog is open; advance the route transition only.
          await tester.pump(const Duration(milliseconds: 350));
          await tester.pump();
          expect(find.byType(TextField), findsOneWidget);
          expect(
            tester.widget<TextField>(find.byType(TextField)).maxLength,
            140,
          );
          await tester.enterText(
            find.byType(TextField),
            'A title chosen by the broadcaster',
          );
          await tester.tap(find.text(action));
          await tester
              .pump(); // The outgoing route still owns its TextField here.
          expect(tester.takeException(), isNull);
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          expect(find.byType(TextField), findsNothing);
        }
        expect(
          f.transport.requests.where((request) => request.$1 == 'PATCH'),
          hasLength(1),
        );
        expect(
          jsonDecode(
            f.transport.requests
                .singleWhere((request) => request.$1 == 'PATCH')
                .$3!,
          )['title'],
          'A title chosen by the broadcaster',
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await _closeInWidget(tester, f);
      }
    },
  );
}

Future<void> _pumpAccount(
  WidgetTester tester,
  bool Function() condition,
) async {
  for (var attempt = 0; !condition() && attempt < 150; attempt++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 2)),
    );
    await tester.pump(const Duration(milliseconds: 16));
  }
  expect(condition(), isTrue, reason: 'The Telegram operation must settle.');
}

Future<void> _mount(WidgetTester tester, WorkspaceController model) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = const Size(390, 844);
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(
          context,
        ).copyWith(textScaler: const TextScaler.linear(2)),
        child: child!,
      ),
      home: ConnectionsPage(model: model),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> _closeInWidget(WidgetTester tester, _Fixture fixture) async {
  // StreamSubscription.cancel may return a shared future created outside the
  // widget fake clock; the account controller's close events use that clock.
  // Drive both instead of awaiting one while the other is suspended.
  var completed = false;
  final closing = fixture.close().whenComplete(() => completed = true);
  for (var attempt = 0; !completed && attempt < 100; attempt++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 1)),
    );
    await tester.pump();
  }
  expect(
    completed,
    isTrue,
    reason: 'Account clients must release their subscriptions.',
  );
  await closing;
}

Future<void> _reveal(
  WidgetTester tester,
  Finder finder,
  Finder scrollable,
) async {
  await tester.scrollUntilVisible(
    finder,
    140,
    scrollable: scrollable,
    maxScrolls: 100,
  );
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
}

Future<void> _until(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      throw StateError('The test operation did not settle.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

const _access = 'TEST_ONLY_ACCOUNT_ACCESS',
    _refresh = 'TEST_ONLY_ACCOUNT_REFRESH';

final class _MemorySecrets extends ApplicationSecrets {
  _MemorySecrets(super.support);
  final values = <String, String>{};
  int reads = 0, writes = 0;
  @override
  Future<String?> read(String key) async {
    reads++;
    return values[key];
  }

  @override
  Future<void> write(String key, String value) async {
    writes++;
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async => values.remove(key);
}

final class _Browser implements OAuthBrowserSession {
  _Browser(this.provider, {this.hold = false});
  @override
  final String provider;
  final bool hold;
  final _callback = Completer<Uri>();
  bool closed = false;
  int authorizeCalls = 0;
  @override
  Uri get redirectUri => Uri.parse('http://127.0.0.1:43819/oauth/$provider');
  @override
  Future<Uri> get callback => _callback.future;
  @override
  Future<Uri> authorize(Uri uri) {
    authorizeCalls++;
    if (!hold) {
      _callback.complete(
        redirectUri.replace(
          queryParameters: {
            'state': uri.queryParameters['state']!,
            'code': 'TEST_ONLY_AUTH_CODE',
          },
        ),
      );
    }
    return callback;
  }

  @override
  Future<void> close() async {
    if (closed) return;
    closed = true;
    if (authorizeCalls > 0 && !_callback.isCompleted) {
      _callback.completeError(
        StateError('The test native authorization was cancelled.'),
      );
    }
  }
}

final class _ServiceProtocol implements StreamHttpTransport {
  final requests = <(String, Uri, String?)>[];
  int validations = 0;
  bool failValidation = false;
  Completer<void>? validationGate;
  @override
  Future<ServiceHttpResponse> send(
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
    String? body,
    ServiceCancellation? cancellation,
  }) async {
    requests.add((method, uri, body));
    if (uri.path == '/oauth2/validate') {
      validations++;
      await validationGate?.future;
      if (failValidation) {
        return const ServiceHttpResponse(503, {'message': _access});
      }
      return const ServiceHttpResponse(200, {
        'client_id': 'test-public-client',
        'user_id': '42',
        'login': 'player',
        'scopes': ['channel:manage:broadcast'],
        'expires_in': 3600,
      });
    }
    if (uri.path == '/token' || uri.path == '/oauth2/token') {
      return const ServiceHttpResponse(200, {
        'token_type': 'bearer',
        'access_token': _access,
        'refresh_token': _refresh,
        'expires_in': 3600,
        'scope': [
          'channel:manage:broadcast',
          'https://www.googleapis.com/auth/youtube.force-ssl',
        ],
      });
    }
    if (uri.path == '/helix/users') {
      return const ServiceHttpResponse(200, {
        'data': [
          {
            'id': '42',
            'login': 'player',
            'display_name': 'A broadcaster with a longer display name',
            'broadcaster_type': 'affiliate',
          },
        ],
      });
    }
    if (uri.path == '/youtube/v3/channels') {
      return const ServiceHttpResponse(200, {
        'items': [
          {
            'id': 'channel-player',
            'snippet': {'title': 'Selected channel'},
          },
        ],
      });
    }
    if (uri.path == '/helix/channels') {
      return method == 'PATCH'
          ? const ServiceHttpResponse(204, {})
          : const ServiceHttpResponse(200, {
              'data': [
                {'title': 'Existing title'},
              ],
            });
    }
    if (uri.path == '/helix/streams') {
      return const ServiceHttpResponse(200, {'data': []});
    }
    return const ServiceHttpResponse(200, {});
  }
}

final class _NativeTdFixture implements TdJsonTransport {
  final _messages = StreamController<Map<String, Object?>>.broadcast(
    sync: true,
  );
  final requests = <Map<String, Object?>>[];
  bool closed = false;
  int count(String method) =>
      requests.where((request) => request['@type'] == method).length;
  bool sent(String method) => count(method) > 0;

  void auth(String type, [String? link]) {
    _messages.add({
      '@type': 'updateAuthorizationState',
      'authorization_state': {'@type': type, 'link': ?link},
    });
  }

  @override
  Stream<Map<String, Object?>> get messages => _messages.stream;
  @override
  void send(Map<String, Object?> request) {
    requests.add(request);
    _messages.add({
      ...switch (request['@type']) {
        'getOption' => {'@type': 'optionValueString', 'value': '1.8.71'},
        'getAuthorizationState' => {
          '@type': 'authorizationStateWaitPhoneNumber',
        },
        _ => {'@type': 'ok'},
      },
      '@extra': request['@extra'],
    });
  }

  @override
  Future<void> close() async {
    if (!closed) {
      closed = true;
      await _messages.close();
    }
  }
}

final class _Fixture {
  _Fixture(
    this.root, {
    required bool configured,
    Future<OAuthBrowserSession> Function({
      required String provider,
      String? iosCallbackScheme,
    })?
    browserOpener,
    Future<TdJsonTransport> Function()? telegramOpener,
  }) {
    db = StudioDatabase.open(p.join(root.path, 'metadata.sqlite'));
    db.saveWorkspace(WorkspaceRecord(id: 'friends', name: 'Friends'));
    secrets = _MemorySecrets(root);
    accounts = AccountConnections(
      support: root,
      secretStore: secrets,
      readSetting: db.readSetting,
      writeSetting: (key, value) {
        if (closed) {
          lateWrites++;
          throw StateError('SQLite has already closed.');
        }
        db.writeSetting(key, value);
      },
      publicClientIds: {
        for (final platform in StreamPlatform.values)
          platform: configured ? 'test-public-client' : '',
      },
      streamClientFactory: (config, store) => StreamServiceClient(
        config: config,
        tokenStore: store,
        transport: transport,
      ),
      browserOpener:
          browserOpener ??
          ({required provider, iosCallbackScheme}) async => _Browser(provider),
      telegramTransportOpener: telegramOpener,
      telegramConfigurationFactory: telegramOpener == null
          ? null
          : (support) => TelegramConfiguration(
              apiId: 12345,
              apiHash: '00000000000000000000000000000000',
              sessionDirectory: Directory(
                p.join(support.path, 'telegram-test-session'),
              ),
              deviceModel: 'Test-only protocol host',
              applicationVersion: 'test',
            ),
    );
    model = WorkspaceController(accountSecrets: secrets)
      ..database = db
      ..workspace = db.workspaces.single
      ..support = root
      ..connections = accounts
      ..loading = false;
  }
  final Directory root;
  late StudioDatabase db;
  late AccountConnections accounts;
  late WorkspaceController model;
  late _MemorySecrets secrets;
  final transport = _ServiceProtocol();
  bool closed = false;
  int lateWrites = 0;
  Future<void> close() async {
    if (closed) return;
    await accounts.close();
    model.connections = null;
    model.database = null;
    db.close();
    closed = true;
    await model.shutdown();
    model.dispose();
  }
}
