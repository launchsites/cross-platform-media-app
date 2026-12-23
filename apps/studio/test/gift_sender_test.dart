import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:studio_app/gift_sender.dart';
import 'package:studio_app/gift_tag.dart';
import 'package:studio_telegram/studio_telegram.dart';

import '../../../packages/telegram/test/support.dart';

void main() {
  late Directory root;
  late TestTdHost host;
  late TelegramAccount account;
  GiftTag? result;
  setUp(() async {
    result = null;
    root = await Directory.systemTemp.createTemp('gift-dialog-');
    host = TestTdHost(Directory('${root.path}/session'));
    account = await openTestAccount(host, TestSecrets());
    host.requests.clear();
  });
  tearDown(() async {
    await account.close();
    await root.delete(recursive: true);
  });

  Future<void> open(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                result = await chooseGiftRecipient(context, account);
              },
              child: const Text('Choose'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Choose'));
    await tester.pumpAndSettle();
    expect(
      find.textContaining('Everyone in the shared channel'),
      findsOneWidget,
    );
    expect(host.requests, isEmpty);
  }

  testWidgets('manual entry validates ID and year without fetching contacts', (
    tester,
  ) async {
    await open(tester);
    final fields = find.byType(TextFormField);
    await tester.enterText(fields.first, '-1234');
    await tester.enterText(fields.last, '20');
    await tester.tap(find.text('Add gift tag'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Enter a valid numeric'), findsOneWidget);
    expect(find.textContaining('Enter a year'), findsOneWidget);
    await tester.enterText(fields.first, '123456789');
    await tester.enterText(fields.last, '2030');
    await tester.tap(find.text('Add gift tag'));
    await tester.pumpAndSettle();
    expect(result!.matches(123456789), isTrue);
    expect(result!.year, 2030);
    expect(host.requests, isEmpty);
  });

  testWidgets('only explicit contact selection looks up Telegram users', (
    tester,
  ) async {
    host.responseOverride = (request) => switch (request['@type']) {
      'getContacts' => {
        '@type': 'users',
        'user_ids': [17, 17, -1, 18],
      },
      'getUser' => {
        '@type': 'user',
        'id': request['user_id'],
        'first_name': request['user_id'] == 17 ? 'Synthetic contact' : 'Bot',
        'type': {
          '@type': request['user_id'] == 17 ? 'userTypeRegular' : 'userTypeBot',
        },
      },
      _ => null,
    };
    await open(tester);
    await tester.tap(find.text('Choose from Telegram contacts'));
    await tester.pumpAndSettle();
    expect(find.text('Bot'), findsNothing);
    await tester.tap(find.text('Synthetic contact'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add gift tag'));
    await tester.pumpAndSettle();
    expect(result!.matches(17), isTrue);
    expect(result!.year, DateTime.now().year);
    expect(host.requests.map((e) => e['@type']), [
      'getContacts',
      'getUser',
      'getUser',
    ]);
  });

  testWidgets('failed contact lookup leaves cancel available', (tester) async {
    host.responseOverride = (_) => {
      '@type': 'error',
      'code': 500,
      'message': 'synthetic internal failure',
    };
    await open(tester);
    await tester.tap(find.text('Choose from Telegram contacts'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Couldn’t load contacts'), findsOneWidget);
    expect(find.textContaining('synthetic internal failure'), findsNothing);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
    expect(result, isNull);
    expect(host.requests.single['@type'], 'getContacts');
  });
}
