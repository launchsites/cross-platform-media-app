import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/oauth_browser.dart';

void main() {
  test(
    'actual loopback callback never reflects authorization data into HTML',
    () async {
      final session = await OAuthBrowserSession.bindLoopback(
        provider: 'youtube',
      );
      final client = HttpClient();
      addTearDown(() async {
        client.close(force: true);
        await session.close();
      });
      expect(session.redirectUri.host, '127.0.0.1');
      expect(session.redirectUri.port, greaterThan(0));
      final request = await client.getUrl(
        session.redirectUri.replace(
          queryParameters: {
            'code': 'fixture-authorization-code',
            'state': 'fixture-state',
          },
        ),
      );
      final response = await request.close();
      final body = await response.transform(utf8.decoder).join();
      expect(response.statusCode, 200);
      expect(response.headers.value('cache-control'), 'no-store');
      expect(body, isNot(contains('fixture-authorization-code')));
      expect(body, isNot(contains('fixture-state')));
      expect(
        (await session.callback).queryParameters['code'],
        'fixture-authorization-code',
      );
    },
  );
  test('wrong paths and methods cannot consume the awaited callback', () async {
    final session = await OAuthBrowserSession.bindLoopback(provider: 'youtube');
    final client = HttpClient();
    addTearDown(() async {
      client.close(force: true);
      await session.close();
    });
    var completed = false;
    session.callback.then((_) => completed = true);
    for (final pair in [
      ('GET', '/unrelated'),
      ('POST', session.redirectUri.path),
    ]) {
      final request = await client.openUrl(
        pair.$1,
        session.redirectUri.replace(path: pair.$2),
      );
      final response = await request.close();
      await response.drain<void>();
      expect(response.statusCode, 404);
      expect(completed, false);
    }
    final request = await client.getUrl(
      session.redirectUri.replace(query: 'state=expected&code=real'),
    );
    await (await request.close()).drain<void>();
    expect((await session.callback).queryParameters['code'], 'real');
  });
  test('close cancels a pending callback and is idempotent', () async {
    final session = await OAuthBrowserSession.bindLoopback(provider: 'youtube');
    final cancelled = expectLater(session.callback, throwsStateError);
    await session.close();
    await cancelled;
    await session.close();
  });
  test(
    'untrusted authorization destinations are rejected before opening browser',
    () async {
      final session = await OAuthBrowserSession.bindLoopback(
        provider: 'youtube',
      );
      addTearDown(session.close);
      for (final url in [
        'https://example.invalid/login',
        'http://accounts.google.com/login',
        'https://secret@accounts.google.com/login',
      ]) {
        await expectLater(session.authorize(Uri.parse(url)), throwsStateError);
      }
    },
  );
  test('unknown providers cannot allocate an OAuth listener', () async {
    await expectLater(
      OAuthBrowserSession.bindLoopback(provider: 'custom'),
      throwsArgumentError,
    );
  });
}
