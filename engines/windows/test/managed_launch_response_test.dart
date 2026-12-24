import 'dart:convert';
import 'dart:io';

import 'package:studio_windows/studio_windows.dart';
import 'package:test/test.dart';

void main() {
  test('first run prompts setup without starting PowerShell', () async {
    final root = await Directory.systemTemp.createTemp('studio-obs-check');
    addTearDown(() => root.delete(recursive: true));
    final obs = ManagedObs(rootDirectory: root.path, launcherScript: 'unused');
    await expectLater(
      obs.requireInstallation(),
      throwsA(
        isA<ObsException>().having(
          (e) => e.message,
          'instructions',
          contains('Choose a screen or game'),
        ),
      ),
    );
    await File(
      '${root.path}/obs-${ManagedObs.version}/bin/64bit/obs64.exe',
    ).create(recursive: true);
    await obs.requireInstallation();
  });

  const secret = 'test-only-private-launch-password-123456';
  String payload({Object? port = 4457, Object? password = secret}) =>
      jsonEncode({'port': port, 'password': password});
  Object privateFailure(String output) {
    try {
      ManagedObs.parseLaunchResponse(output);
      fail('Invalid launcher output was accepted.');
    } catch (error, stack) {
      expect(error, isA<ObsException>());
      final diagnostic = jsonEncode({
        'error': error.toString(),
        'stack': stack.toString(),
      });
      expect(diagnostic, isNot(contains(secret)));
      expect(diagnostic, isNot(contains(output)));
      expect(error.toString(), isNot(contains('FormatException')));
      return error;
    }
  }

  test(
    'valid envelope creates a literal-loopback client without connecting or exposing credentials',
    () async {
      final client = ManagedObs.parseLaunchResponse(payload());
      expect(client.endpoint.scheme, 'ws');
      expect(client.endpoint.host, '127.0.0.1');
      expect(client.endpoint.port, 4457);
      expect(client.endpoint.userInfo, isEmpty);
      expect(client.connected, isFalse);
      expect(client.toString(), isNot(contains(secret)));
      await client.dispose();
    },
  );
  test(
    'BOM and ordinary JSON whitespace do not expose or alter credentials',
    () async {
      final client = ManagedObs.parseLaunchResponse('\uFEFF ${payload()}\r\n');
      expect(client.endpoint.host, '127.0.0.1');
      await client.dispose();
    },
  );
  test('malformed JSON is replaced with one generic secret-free error', () {
    final first = privateFailure('{"password":"$secret","port":');
    final second = privateFailure('$secret\nnot-json');
    expect(second.toString(), first.toString());
  });
  test(
    'non-object missing and extra fields cannot enter the control connection',
    () {
      for (final value in [
        jsonEncode([secret]),
        jsonEncode(secret),
        'null',
        '{}',
        jsonEncode({'password': secret}),
        jsonEncode({
          'port': 4457,
          'password': secret,
          'endpoint': 'ws://remote.invalid',
        }),
      ]) {
        privateFailure(value);
      }
    },
  );
  test('invalid port types and non-local port ranges remain private', () {
    for (final port in [
      null,
      secret,
      '4457',
      4457.0,
      true,
      0,
      1023,
      65536,
      -1,
    ]) {
      privateFailure(payload(port: port));
    }
  });
  test(
    'invalid password types lengths whitespace and control characters remain private',
    () {
      for (final password in [
        null,
        123,
        true,
        [secret],
        {'secret': secret},
        '',
        'too-short',
        'x' * 513,
        ' $secret',
        '$secret ',
        '$secret\n',
        '$secret\u0000',
      ]) {
        privateFailure(payload(password: password));
      }
    },
  );
  test(
    'oversized output is bounded before parsing and never copied into diagnostics',
    () {
      privateFailure('$secret${'x' * 9000}');
      privateFailure(
        jsonEncode({'port': 4457, 'password': secret, 'padding': 'x' * 9000}),
      );
    },
  );
}
