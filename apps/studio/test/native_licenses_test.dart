import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';
import 'package:studio_app/native_licenses.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  const text =
      'Copyright fixture authors\n\nRedistribution terms supplied by the installed dependency.\n';

  Future<void> file(String relative, String value) async {
    final target = File.fromUri(root.uri.resolve(relative));
    await target.parent.create(recursive: true);
    await target.writeAsString(value);
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('native-notices-');
    nativeLicenseLoadError.value = null;
  });
  tearDown(() async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(NativeLicenseReader.channel, null);
    await root.delete(recursive: true);
  });

  test(
    'Apple channel returns full actual resource texts without modifying them',
    () async {
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(NativeLicenseReader.channel, (call) async {
            calls.add(call);
            return [
              {'name': 'HaishinKit fixture', 'text': text},
            ];
          });
      final notices = await NativeLicenseReader.apple();
      expect(calls.single.method, 'nativeLicenses');
      expect(calls.single.arguments, isNull);
      expect(notices.single.text, text);
    },
  );

  test(
    'Invalid native resource payload is not converted into fabricated notices',
    () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            NativeLicenseReader.channel,
            (_) async => [
              {'name': 'Missing', 'text': ''},
            ],
          );
      await expectLater(
        NativeLicenseReader.apple(),
        throwsA(isA<NativeLicenseFailure>()),
      );
    },
  );

  test(
    'Windows reads installed inventory, native notices and selected media licence',
    () async {
      await file(
        'THIRD_PARTY_LICENSES/RESOLVED_PACKAGES.json',
        jsonEncode({
          'schemaVersion': 1,
          'packages': [
            {
              'package': 'example_package',
              'version': '1.2.3',
              'licenseFiles': ['example_package/LICENSE'],
            },
          ],
        }),
      );
      await file('THIRD_PARTY_LICENSES/example_package/LICENSE', text);
      await file(
        'THIRD_PARTY_LICENSES/native/Native-1.0.txt',
        'Native fixture terms\n',
      );
      await file(
        'tools/release-manifest.json',
        jsonEncode({
          'schemaVersion': 1,
          'version': '7.1',
          'licenseFile': 'LICENSE.txt',
        }),
      );
      await file('tools/LICENSE.txt', 'Selected media fixture terms\n');
      final notices = await NativeLicenseReader.windows(root);
      expect(notices.map((e) => e.packageName), [
        'example_package 1.2.3',
        'Native-1.0',
        'FFmpeg 7.1',
      ]);
      expect(notices.first.text, text);
      expect(notices.last.text, 'Selected media fixture terms\n');
    },
  );

  test('Windows rejects a manifest path escaping the notice bundle', () async {
    await file(
      'THIRD_PARTY_LICENSES/RESOLVED_PACKAGES.json',
      jsonEncode({
        'schemaVersion': 1,
        'packages': [
          {
            'package': 'example_package',
            'version': '1',
            'licenseFiles': ['example_package/../../private.txt'],
          },
        ],
      }),
    );
    await file('private.txt', 'not a dependency notice');
    await expectLater(
      NativeLicenseReader.windows(root),
      throwsA(isA<NativeLicenseFailure>()),
    );
  });

  test(
    'Windows refuses symlinks even when the target is another bundled file',
    () async {
      await file(
        'THIRD_PARTY_LICENSES/RESOLVED_PACKAGES.json',
        jsonEncode({
          'schemaVersion': 1,
          'packages': [
            {
              'package': 'example_package',
              'version': '1',
              'licenseFiles': ['example_package/LICENSE'],
            },
          ],
        }),
      );
      await file('THIRD_PARTY_LICENSES/actual.txt', text);
      final link = Link.fromUri(
        root.uri.resolve('THIRD_PARTY_LICENSES/example_package/LICENSE'),
      );
      await link.parent.create(recursive: true);
      await link.create(
        File.fromUri(root.uri.resolve('THIRD_PARTY_LICENSES/actual.txt')).path,
      );
      await expectLater(
        NativeLicenseReader.windows(root),
        throwsA(isA<NativeLicenseFailure>()),
      );
    },
    skip: Platform.isWindows
        ? 'Creating test symlinks needs a Windows developer-mode grant.'
        : false,
  );

  test(
    'Registry collector retains text and deduplicates the same supplied notice',
    () async {
      final entries = await collectNativeLicenses(
        loader: () async => const [
          NativeLicenseNotice(packageName: 'Native fixture', text: text),
          NativeLicenseNotice(packageName: 'Native fixture', text: text),
        ],
      ).toList();
      expect(entries.length, 1);
      expect(entries.single.packages.single, 'Native fixture');
      expect(
        entries.single.paragraphs.map((e) => e.text).join('\n'),
        contains('Copyright fixture authors'),
      );
      expect(nativeLicenseLoadError.value, isNull);
    },
  );

  test(
    'Missing installed notices expose a repair state without inventing licence text',
    () async {
      final entries = await collectNativeLicenses(
        loader: () async => throw const NativeLicenseFailure('missing'),
      ).toList();
      expect(entries, isEmpty);
      expect(nativeLicenseLoadError.value, contains('needs repair'));
    },
  );

  test('Registry registration is idempotent', () async {
    LicenseRegistry.reset();
    Future<List<NativeLicenseNotice>> load() async => const [
      NativeLicenseNotice(packageName: 'Registry fixture', text: text),
    ];
    registerNativeLicenses(loader: load);
    registerNativeLicenses(loader: load);
    final notices = await LicenseRegistry.licenses.toList();
    expect(notices.length, 1);
    expect(notices.single.packages.single, 'Registry fixture');
  });
}
