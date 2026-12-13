import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:studio_app/telegram_sponsored.dart';
import 'package:studio_telegram/studio_telegram.dart';

/// Explicitly test-only TDLib host. No account or sponsored delivery is claimed
/// verified here; these tests exercise actual Flutter viewport/paint decisions.
class _ChannelFixture implements TdJsonTransport {
  final _events = StreamController<Map<String, Object?>>.broadcast(sync: true);
  List<Map<String, Object?>> ads = [];
  final viewed = <int>[];
  int loads = 0;
  @override
  Stream<Map<String, Object?>> get messages => _events.stream;
  @override
  void send(Map<String, Object?> request) {
    final type = request['@type'];
    final Map<String, Object?> result;
    if (type == 'getOption') {
      result = {'@type': 'optionValueString', 'value': '1.8.71'};
    } else if (type == 'getAuthorizationState') {
      result = {'@type': 'authorizationStateReady'};
    } else if (type == 'getChat') {
      result = {
        '@type': 'chat',
        'id': -1001,
        'title': 'Selected private channel',
        'type': {
          '@type': 'chatTypeSupergroup',
          'supergroup_id': 1,
          'is_channel': true,
        },
      };
    } else if (type == 'getSupergroup') {
      result = {
        '@type': 'supergroup',
        'id': 1,
        'usernames': {'active_usernames': <String>[], 'editable_username': ''},
        'status': {'@type': 'chatMemberStatusCreator'},
      };
    } else if (type == 'getChatSponsoredMessages') {
      loads++;
      result = {
        '@type': 'sponsoredMessages',
        'messages': ads,
        'messages_between': 0,
      };
    } else if (type == 'viewMessages') {
      viewed.addAll((request['message_ids'] as List).cast<int>());
      result = {'@type': 'ok'};
    } else {
      result = {'@type': 'ok'};
    }
    _events.add({...result, '@extra': request['@extra']});
  }

  @override
  Future<void> close() => _events.close();
}

class _FixtureSecretStore implements TelegramSecretStore {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> remove(String key) async => values.remove(key);
}

Map<String, Object?> _advertisement(String text) => {
  '@type': 'sponsoredMessage',
  'message_id': 7,
  'title': 'Official service title',
  'button_text': 'Visit sponsor',
  'is_recommended': false,
  'sponsor': {
    '@type': 'advertisementSponsor',
    'url': 'https://example.com/sponsor',
    'info': 'Sponsor attribution',
  },
  'content': {
    '@type': 'messageText',
    'text': {'@type': 'formattedText', 'text': text, 'entities': []},
  },
  'additional_info': 'Service-supplied disclosure',
};

void main() {
  late Directory directory;
  late _ChannelFixture fixture;
  late TelegramAccount account;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp(
      'studio-sponsored-widget-',
    );
    fixture = _ChannelFixture();
    account = await TelegramAccount.open(
      transport: fixture,
      configuration: TelegramConfiguration(
        apiId: 12345,
        apiHash: 'a' * 32,
        sessionDirectory: directory,
        deviceModel: 'Explicit widget fixture',
        applicationVersion: 'test',
      ),
      secrets: _FixtureSecretStore(),
    );
  });
  tearDown(() async {
    await account.close();
    await directory.delete(recursive: true);
  });

  testWidgets(
    'requests nothing off-screen and marks only fully painted service text',
    (tester) async {
      fixture.ads = [
        _advertisement('Complete service text without truncation.'),
      ];
      final scroll = ScrollController();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              controller: scroll,
              child: Column(
                children: [
                  const SizedBox(height: 1000),
                  TelegramSponsoredSection(account: account, chatId: -1001),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(fixture.loads, 0);
      expect(fixture.viewed, isEmpty);
      scroll.jumpTo(scroll.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(fixture.loads, 1);
      expect(
        fixture.viewed,
        isEmpty,
        reason: 'Expanding content is still clipped below the viewport.',
      );
      scroll.jumpTo(scroll.position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(find.text('Sponsored · Telegram'), findsOneWidget);
      expect(
        find.text('Complete service text without truncation.'),
        findsOneWidget,
      );
      expect(find.text('Sponsor attribution'), findsOneWidget);
      expect(find.text('Service-supplied disclosure'), findsOneWidget);
      expect(fixture.viewed, [7]);
      await tester.pump();
      expect(
        fixture.viewed,
        [7],
        reason:
            'A painted service message is reported once per displayed instance.',
      );
      await tester.pumpWidget(const SizedBox.shrink());
      scroll.dispose();
    },
  );

  testWidgets('tall text remains complete without claiming a full impression', (
    tester,
  ) async {
    final longText = List.filled(
      400,
      'Full service text must remain readable.',
    ).join(' ');
    fixture.ads = [_advertisement(longText)];
    final scroll = ScrollController();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            controller: scroll,
            child: TelegramSponsoredSection(account: account, chatId: -1001),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(fixture.loads, 1);
    final rendered = tester.widget<Text>(find.text(longText));
    expect(rendered.maxLines, isNull);
    expect(rendered.overflow, isNull);
    expect(fixture.viewed, isEmpty);
    scroll.jumpTo(scroll.position.maxScrollExtent);
    await tester.pumpAndSettle();
    expect(
      fixture.viewed,
      isEmpty,
      reason:
          'Partial visibility of tall text is never a fabricated full view.',
    );
    await tester.pumpWidget(const SizedBox.shrink());
    scroll.dispose();
  });

  testWidgets('mounted offstage channel content starts no service request', (
    tester,
  ) async {
    fixture.ads = [_advertisement('Not actually shown')];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Offstage(
            offstage: true,
            child: TelegramSponsoredSection(account: account, chatId: -1001),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(fixture.loads, 0);
    expect(fixture.viewed, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('empty official response displays no invented advertisement', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            child: TelegramSponsoredSection(account: account, chatId: -1001),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(fixture.loads, 1);
    expect(find.text('Sponsored · Telegram'), findsNothing);
    expect(find.text('Recommended · Telegram'), findsNothing);
    expect(find.text('Loading Telegram channel messages…'), findsNothing);
    expect(fixture.viewed, isEmpty);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
