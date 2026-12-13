import 'dart:convert';
import 'package:studio_core/studio_core.dart';
import 'package:test/test.dart';

void main() {
  test(
    'nested credential and personal fields are removed while useful metrics remain',
    () {
      final value = redactDiagnostics({
        'engine': 'OBS',
        'droppedFrames': 3,
        'connected': true,
        'settings': {
          'Stream_Key': 'secret-stream-123',
          'api_hash': 'privatehash',
          'verificationCode': '123456',
          'password': 'hunter-secret',
          'localPath': '/home/alice/recording.mp4',
        },
        'accounts': [
          {
            'refreshToken': 'refresh-private',
            'displayName': 'Private person',
            'sessionData': {'secret': 'nestedprivate'},
          },
        ],
      });
      final output = jsonEncode(value);
      for (final secret in [
        'secret-stream-123',
        'privatehash',
        '123456',
        'hunter-secret',
        '/home/alice',
        'refresh-private',
        'Private person',
        'nestedprivate',
      ]) {
        expect(output, isNot(contains(secret)));
      }
      expect((value as Map)['droppedFrames'], 3);
      expect(value['connected'], isTrue);
      expect(output, contains('OBS'));
    },
  );
  test(
    'text strips bearer headers login codes stream destinations and private paths',
    () {
      const text =
          'Authorization Bearer abc.def.private; password="secret with spaces"; verification code: 654321; ' +
          'rtmps://example.com/live/stream-private file /home/alice/Private/video.mp4 Windows C:\\Users\\Alice\\recording.mp4';
      final output = DiagnosticRedactor().redactText(text);
      for (final secret in [
        'abc.def.private',
        'secret with spaces',
        '654321',
        'stream-private',
        '/home/alice',
        'Alice',
        'recording.mp4',
      ]) {
        expect(output, isNot(contains(secret)));
      }
    },
  );
  test(
    'explicit secrets and private sandbox paths are removed from arbitrary text',
    () {
      final redactor = DiagnosticRedactor(
        secrets: ['custom-opaque-auth-value'],
        privatePaths: ['sandbox-opaque-user-location'],
      );
      final output = redactor.redact({
        'details':
            'Failed for custom-opaque-auth-value at sandbox-opaque-user-location',
      });
      expect(jsonEncode(output), isNot(contains('custom-opaque-auth-value')));
      expect(
        jsonEncode(output),
        isNot(contains('sandbox-opaque-user-location')),
      );
    },
  );
  test(
    'cyclic or excessive diagnostic input is bounded without leaking long prefixes',
    () {
      final cycle = <String, Object?>{};
      cycle['self'] = cycle;
      expect(
        jsonEncode(DiagnosticRedactor(maximumDepth: 3).redact(cycle)),
        contains('depth limit'),
      );
      expect(
        jsonEncode(
          DiagnosticRedactor(maximumItems: 2).redact({'a': 1, 'b': 2, 'c': 3}),
        ),
        contains('size limit'),
      );
      expect(
        DiagnosticRedactor(
          maximumStringLength: 64,
        ).redactText('secret-prefix-${'x' * 100}'),
        isNot(contains('secret-prefix')),
      );
    },
  );
}
