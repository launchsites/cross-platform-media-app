import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:studio_telegram/src/windows_registration.dart';
import 'package:test/test.dart';

void main() {
  late Directory root, td;
  late File exe, dll, config;
  final hash = 'aB' * 16;
  String configText(Object id) =>
      jsonEncode({'TELEGRAM_API_ID': id, 'TELEGRAM_API_HASH': hash});
  setUp(() {
    final temp = Directory.systemTemp.createTempSync('studio-package-');
    root = Platform.isWindows
        ? temp
        : Directory(temp.resolveSymbolicLinksSync());
    exe = File(p.join(root.path, 'studio_app.exe'))
      ..writeAsStringSync('fixture');
    td = Directory(p.join(root.path, 'tools', 'tdlib'))
      ..createSync(recursive: true);
    dll = File(p.join(td.path, 'tdjson.dll'))..writeAsStringSync('fixture');
    config = File(p.join(td.path, 'studio-registration.json'));
  });
  tearDown(() => root.deleteSync(recursive: true));
  test('accepts only the fixed filename next to a packaged DLL', () {
    expect(registrationBeside(exe.path), isNull);
    File(
      p.join(root.path, p.basename(config.path)),
    ).writeAsStringSync(configText(1));
    expect(registrationBeside(exe.path), isNull);
    for (final id in [1, '2147483647']) {
      config.writeAsStringSync(configText(id));
      final found = registrationBeside(exe.path)!;
      expect(found.apiId, int.parse('$id'));
      expect(found.apiHash, hash);
      expect(found.toString(), isNot(contains(hash)));
    }
    dll.writeAsBytesSync([]);
    expect(registrationBeside(exe.path), isNull);
    dll.deleteSync();
    expect(registrationBeside(exe.path), isNull);
    expect(registrationBeside('studio_app.exe'), isNull);
  });
  test('malformed, duplicate, oversized and unrelated fields fail closed', () {
    final valid = configText(1);
    for (final text in [
      '',
      '[]',
      '{',
      '{}',
      valid + valid,
      valid.replaceFirst(hash, 'z' * 32),
      valid.replaceFirst(hash, 'a' * 31),
      valid.replaceFirst('{', '{"extra":1,'),
      valid.replaceFirst('{', '{"TELEGRAM_API_ID":2,'),
      valid.replaceFirst('{', r'{"TELEGRAM_API_\u0049D":2,'),
      valid.replaceFirst('{', '{"TELEGRAM_API_HASH":"${'b' * 32}",'),
      valid.padRight(1025),
      for (final id in [
        0,
        -1,
        ' 1',
        '1 ',
        true,
        '01',
        '+1',
        1.5,
        2147483648,
        '9999999999',
      ])
        configText(id),
    ]) {
      config.writeAsStringSync(text);
      expect(registrationBeside(exe.path), isNull);
    }
    config.writeAsBytesSync([255, 254]);
    expect(registrationBeside(exe.path), isNull);
  });
  test('reject directory links including Windows junctions', () {
    config.writeAsStringSync(configText(12));
    final moved = td.renameSync(p.join(root.path, 'external'));
    final link = Link(td.path)..createSync(moved.path);
    try {
      expect(packagedTdlibPath(exe.path), isNull);
      expect(registrationBeside(exe.path), isNull);
    } finally {
      link.deleteSync();
    }
  });
  test(
    'reject file symlinks for executable, registration and DLL',
    () {
      config.writeAsStringSync(configText(12));
      for (final file in [exe, config, dll]) {
        final moved = file.renameSync('${file.path}.renamed');
        final link = Link(file.path)..createSync(moved.path);
        expect(registrationBeside(exe.path), isNull);
        link.deleteSync();
        moved.renameSync(file.path);
      }
    },
    skip: Platform.isWindows
        ? 'Creating a file symlink may require developer privileges.'
        : false,
  );
  test('non-Windows hosts cannot activate registration fallback', () {
    expect(WindowsTelegramRegistration.load(), isNull);
  }, skip: Platform.isWindows);
}
