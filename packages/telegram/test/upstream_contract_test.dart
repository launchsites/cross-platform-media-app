import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:studio_storage/studio_storage.dart';
import 'package:studio_telegram/studio_telegram.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  test(
    'production authentication and file requests match the immutable upstream TDLib schema',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'studio-telegram-schema-',
      );
      final host = TestTdHost(root);
      final account = await openTestAccount(host, TestSecrets());
      try {
        await account.submitPhoneNumber('+44 7700 900123');
        await account.submitCode('12345');
        await account.submitPassword('test-only password');
        await account.submitEmailAddress('test@example.invalid');
        await account.submitEmailCode('12345');
        await account.resendCode();
        await account.requestQr();
        await account.requestPasswordRecovery();
        await account.recoverPassword('code', newPassword: 'test-only');
        await account.setForeground(false);
        await account.listPrivateDestinations();
        await account.channelMessages(-100100);
        await account.sendChannelText(
          -100100,
          'An explicit test-only text message',
        );
        await account.loadSponsoredMessages(-100100);
        await account.markSponsoredMessageVisible(-100100, 1);
        await account.clickSponsoredMessage(-100100, 1);
        await account.markChannelMessagesVisible(-100100, [1]);
        await account.acceptTermsOfService('test-terms', accepted: true);
        final provider = TelegramStorageProvider(
          id: 'test-workspace',
          account: account,
          chatId: -100100,
          workDirectory: Directory(p.join(root.path, 'work')),
        );
        final original = await File(
          p.join(root.path, 'project.prproj'),
        ).writeAsString('ordinary project bytes');
        await provider.upload(
          sourcePath: original.path,
          key: 'shared-files/project.prproj',
          cancellation: CancellationToken(),
          onProgress: (_) {},
          metadata: {'schemaVersion': 1, 'kind': 'sharedFile'},
        );
        await provider.list().toList();
        // Protocol-shape coverage, not codec evidence: actual MP4 inspection
        // and native codec fixtures live in the app and CaptureCore suites.
        await provider.upload(
          sourcePath: original.path,
          key: 'shared-files/protocol-video.mp4',
          cancellation: CancellationToken(),
          onProgress: (_) {},
          metadata: {
            'schemaVersion': 1,
            'kind': 'sharedFile',
            telegramVideoPresentationKey: TelegramVideoPresentation(
              sourceBytes: await original.length(),
              sourceSha256: await sha256File(original),
              width: 64,
              height: 48,
              durationSeconds: 1,
            ).toJson(),
          },
        );
        final receipt =
            jsonDecode(
                  await File('upstream/td_api.selected.json').readAsString(),
                )
                as Map;
        expect(
          receipt['upstreamRevision'],
          NativeTdJsonTransport.upstreamRevision,
        );
        final definitions = receipt['definitions'] as Map;
        void validate(Object? value) {
          if (value is List) {
            for (final item in value) {
              validate(item);
            }
            return;
          }
          if (value is! Map) return;
          final type = value['@type'];
          if (type is String) {
            expect(
              definitions.containsKey(type),
              isTrue,
              reason:
                  '$type must be an inspected upstream constructor/request.',
            );
            final fields = (definitions[type] as Map)['fields'] as Map;
            for (final field in value.keys.where(
              (key) => key != '@type' && key != '@extra',
            )) {
              expect(
                fields.containsKey(field),
                isTrue,
                reason: '$type.$field must exist in pinned td_api.tl.',
              );
            }
          }
          for (final item in value.values) {
            validate(item);
          }
        }

        for (final request in host.requests) {
          validate(request);
        }
      } finally {
        await account.close();
        await root.delete(recursive: true);
      }
    },
  );
}
