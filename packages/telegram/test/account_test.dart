import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:studio_telegram/studio_telegram.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  late Directory root;
  late TestTdHost host;
  late TestSecrets secrets;
  TelegramAccount? account;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('studio-telegram-account-');
    host = TestTdHost(root);
    secrets = TestSecrets();
  });
  tearDown(() async {
    await account?.close();
    await host.close();
    await root.delete(recursive: true);
    account = null;
  });
  TelegramConfiguration configuration() => TelegramConfiguration(
    apiId: 12345,
    apiHash: '0' * 32,
    sessionDirectory: root,
    deviceModel: 'Test protocol peer',
    applicationVersion: '0.3.0-test',
  );

  test('application API ID honors the pinned TDLib signed-int32 boundary', () {
    TelegramConfiguration value(int id) => TelegramConfiguration(
      apiId: id,
      apiHash: '0' * 32,
      sessionDirectory: root,
      deviceModel: 'Test peer',
      applicationVersion: '0.3.0-test',
    );
    expect(value(1).apiId, 1);
    expect(value(2147483647).apiId, 2147483647);
    for (final id in [-1, 0, 2147483648, 9999999999]) {
      expect(() => value(id), throwsArgumentError);
    }
  });

  test(
    'native parameters encrypt the session with secure-store key and never write credentials to JSON',
    () async {
      account = await TelegramAccount.open(
        transport: host,
        configuration: configuration(),
        secrets: secrets,
      );
      final parameters = host.requests.singleWhere(
        (r) => r['@type'] == 'setTdlibParameters',
      );
      final key = secrets.values.values.single;
      expect(base64Decode(key), hasLength(32));
      expect(parameters['database_encryption_key'], key);
      expect(parameters['use_secret_chats'], isFalse);
      expect(parameters['use_test_dc'], isFalse);
      expect(parameters['use_file_database'], isTrue);
      expect(parameters['use_message_database'], isTrue);
      expect(parameters['database_directory'], p.join(root.path, 'database'));
      expect(
        account!.authorization.stage,
        TelegramAuthorizationStage.phoneNumber,
      );
      expect(
        await root
            .list(recursive: true)
            .where((e) => e is File && e.path.endsWith('.json'))
            .toList(),
        isEmpty,
      );
      final duplicate = TestTdHost(root);
      try {
        await expectLater(
          TelegramAccount.open(
            transport: duplicate,
            configuration: configuration(),
            secrets: secrets,
          ),
          throwsStateError,
        );
      } finally {
        await duplicate.close();
      }
      expect(duplicate.closed, isTrue);
      final closing = account!.close();
      expect(identical(closing, account!.close()), isTrue);
      await closing;
      expect(account!.authorization.stage, TelegramAuthorizationStage.closed);
      final reopened = TestTdHost(root);
      host = reopened;
      account = await TelegramAccount.open(
        transport: host,
        configuration: configuration(),
        secrets: secrets,
      );
      expect(
        host.requests.singleWhere(
          (r) => r['@type'] == 'setTdlibParameters',
        )['database_encryption_key'],
        key,
      );
    },
  );

  test(
    'phone code, email verification, password, QR and registration follow documented states',
    () async {
      account = await TelegramAccount.open(
        transport: host,
        configuration: configuration(),
        secrets: secrets,
      );
      await account!.submitPhoneNumber('+44 7700 900123');
      host.auth('authorizationStateWaitCode', {
        'code_info': {
          'type': {
            '@type': 'authenticationCodeTypeTelegramMessage',
            'length': 5,
          },
          'next_type': {'@type': 'authenticationCodeTypeSms'},
          'timeout': 30,
        },
      });
      expect(account!.authorization.codeLength, 5);
      expect(account!.authorization.resendAfter, const Duration(seconds: 30));
      expect(account!.authorization.canResend, isTrue);
      await account!.submitCode('12345');
      await account!.resendCode();
      host.auth('authorizationStateWaitEmailAddress');
      await account!.submitEmailAddress('tester@example.invalid');
      host.auth('authorizationStateWaitEmailCode', {
        'code_info': {
          'email_address_pattern': 't***@example.invalid',
          'length': 6,
        },
      });
      await account!.submitEmailCode('012345');
      expect(account!.authorization.emailPattern, 't***@example.invalid');
      expect(host.requests.last['code'], {
        '@type': 'emailAddressAuthenticationCode',
        'code': '012345',
      });
      host.auth('authorizationStateWaitPassword', {
        'password_hint': 'personal hint',
      });
      await account!.submitPassword('test-only password');
      await account!.requestPasswordRecovery();
      await account!.recoverPassword(
        'recovery-code',
        newPassword: 'new-test-password',
      );
      await account!.requestQr();
      host.auth('authorizationStateWaitOtherDeviceConfirmation', {
        'link': 'tg://login?token=test',
      });
      expect(
        account!.authorization.confirmationLink,
        startsWith('tg://login?'),
      );
      host.auth('authorizationStateWaitRegistration', {
        'terms_of_service': {
          '@type': 'termsOfService',
          'text': {'text': 'Service terms'},
        },
      });
      await expectLater(
        account!.register(firstName: 'Tester', acceptedTerms: false),
        throwsArgumentError,
      );
      await account!.register(firstName: 'Tester', acceptedTerms: true);
      expect(host.requests.last['disable_notification'], isTrue);
      host.auth('authorizationStateReady');
      expect(account!.ready, isTrue);
      expect(
        host.requests.any((r) => r['@type'] == 'checkAuthenticationBotToken'),
        isFalse,
      );
    },
  );

  test(
    'error messages redact credentials and retain provider flood wait',
    () async {
      account = await openTestAccount(host, secrets);
      host.nextErrorCode = 429;
      host.nextErrorMessage = 'FLOOD_WAIT_127 secret-phone-code';
      await expectLater(
        account!.submitCode('secret-code'),
        throwsA(
          isA<TelegramException>()
              .having(
                (e) => e.retryAfter,
                'retry wait',
                const Duration(seconds: 127),
              )
              .having(
                (e) => e.toString().contains('secret'),
                'secret redacted',
                isFalse,
              ),
        ),
      );
      host.nextErrorCode = 400;
      host.nextErrorMessage = 'PASSWORD_HASH_INVALID';
      await expectLater(
        account!.submitPassword('never-log-this'),
        throwsA(
          isA<TelegramException>().having(
            (e) => e.message,
            'message',
            'That Telegram password is incorrect.',
          ),
        ),
      );
      await expectLater(
        account!.submitPhoneNumber('not-a-number'),
        throwsArgumentError,
      );
      final hidden = TelegramException.fromResponse({
        '@type': 'error',
        'code': 406,
        'message': 'FLOOD_WAIT_999 secret',
      });
      expect(hidden.retryAfter, isNull);
      expect(hidden.message.contains('secret'), isFalse);
    },
  );

  test(
    'wrong native version fails explicitly and releases ownership',
    () async {
      host.version = '1.8.0';
      await expectLater(
        TelegramAccount.open(
          transport: host,
          configuration: configuration(),
          secrets: secrets,
        ),
        throwsStateError,
      );
      expect(host.closed, isTrue);
      host = TestTdHost(root);
      account = await openTestAccount(host, secrets);
      expect(account!.ready, isTrue);
    },
  );

  test(
    'missing encryption key preserves an existing session instead of resetting it',
    () async {
      final session = await Directory(p.join(root.path, 'database')).create();
      final original = await File(
        p.join(session.path, 'td.binlog'),
      ).writeAsBytes([1, 3, 5, 7]);
      await expectLater(
        TelegramAccount.open(
          transport: host,
          configuration: configuration(),
          secrets: secrets,
        ),
        throwsStateError,
      );
      expect(await original.readAsBytes(), [1, 3, 5, 7]);
      expect(secrets.values, isEmpty);
      expect(
        host.requests.any((r) => r['@type'] == 'setTdlibParameters'),
        isFalse,
      );
    },
  );

  test(
    'destinations require private channel membership and expose actual posting rights',
    () async {
      account = await openTestAccount(host, secrets);
      expect((await account!.listPrivateDestinations()).single.chatId, -100100);
      host.readOnly = true;
      expect((await account!.privateDestination(-100100)).canPost, isFalse);
      host.publicChannel = true;
      await expectLater(
        account!.privateDestination(-100100),
        throwsA(
          isA<TelegramException>().having((e) => e.code, 'private only', 403),
        ),
      );
      expect(await account!.listPrivateDestinations(), isEmpty);
      host.publicChannel = false;
      host.protectedChannel = true;
      await expectLater(
        account!.privateDestination(-100100),
        throwsA(
          isA<TelegramException>().having(
            (e) => e.message,
            'save restrictions honored',
            contains('restricts saving'),
          ),
        ),
      );
    },
  );

  test(
    'sponsored content is requested only by explicit channel viewing and never reports fake views',
    () async {
      account = await openTestAccount(host, secrets);
      expect(
        host.requests.any((r) => r['@type'] == 'getChatSponsoredMessages'),
        isFalse,
      );
      expect(await account!.loadSponsoredMessages(-100100), isEmpty);
      expect(host.requests.any((r) => r['@type'] == 'viewMessages'), isFalse);
      await account!.markSponsoredMessageVisible(-100100, 45);
      await account!.clickSponsoredMessage(-100100, 45);
      expect(
        host.requests
            .where((r) => r['@type'] == 'viewMessages')
            .single['message_ids'],
        [45],
      );
      expect(host.requests.last['@type'], 'clickChatSponsoredMessage');
      expect(host.requests.last['is_media_click'], isFalse);
    },
  );

  test(
    'sponsor DTO preserves actual service attribution and rejects unsafe links',
    () async {
      account = await openTestAccount(host, secrets);
      host.sponsored = [
        {
          '@type': 'sponsoredMessage',
          'message_id': 55,
          'title': 'Actual service sponsor',
          'button_text': 'View channel',
          'additional_info': 'Additional service disclosure',
          'is_recommended': false,
          'sponsor': {
            '@type': 'advertisementSponsor',
            'url': 'https://t.me/example',
            'info': 'Actual attribution',
          },
          'content': {
            '@type': 'messageText',
            'text': {
              '@type': 'formattedText',
              'text': 'Full actual service text',
              'entities': <Object>[],
            },
          },
        },
      ];
      final message = (await account!.loadSponsoredMessages(-100100)).single;
      expect(message.text, 'Full actual service text');
      expect(message.sponsorInfo, 'Actual attribution');
      expect(message.additionalInfo, 'Additional service disclosure');
      expect(message.mediaPath, isNull);
      expect(message.url.toString(), 'https://t.me/example');
      expect(host.requests.any((r) => r['@type'] == 'viewMessages'), isFalse);
      (host.sponsored.single['sponsor'] as Map)['url'] =
          'file:///private/secret';
      await expectLater(
        account!.loadSponsoredMessages(-100100),
        throwsA(isA<TelegramException>()),
      );
      await account!.setForeground(false);
      expect(
        host.requests.last,
        containsPair('value', {'@type': 'optionValueBoolean', 'value': false}),
      );
      expect(host.requests.any((r) => r['@type'] == 'setNetworkType'), isFalse);
    },
  );
}
