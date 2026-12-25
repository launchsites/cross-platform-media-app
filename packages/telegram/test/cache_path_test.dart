import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:studio_telegram/src/cache_path.dart';

import 'support.dart';
import 'package:test/test.dart';

void main() {
  test('iOS updates rebase only the identical account cache subtree', () {
    const base = '/var/mobile/Containers/Data/Application';
    const suffix = 'Library/Application Support/telegram-account/files';
    const root = '$base/aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa/$suffix';
    const old = '/private$base/bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb';
    expect(
      currentIosTelegramPath(root, '$old/$suffix/temp/partial.bin'),
      '$root/temp/partial.bin',
    );
    for (final path in [
      '$old/$suffix/../database/session',
      '$old/$suffix-other/temp/a',
      '$old/Documents/telegram-account/files/a',
      '$old/$suffix/temp/../../file',
      '/tmp/$suffix/file',
    ]) {
      expect(currentIosTelegramPath(root, path), path);
    }
  });

  late Directory sandbox, configured, canonical;
  setUp(() async {
    sandbox = await Directory.systemTemp.createTemp('telegram-cache-alias-');
    // Resolve any real outer Temp alias before injecting the distinct model
    // alias below (Windows8.3 user paths, or macOS /var versus /private/var).
    sandbox = Directory(await sandbox.resolveSymbolicLinks());
    configured = await Directory(
      p.join(sandbox.path, 'RUNNER~1', 'files'),
    ).create(recursive: true);
    canonical = await Directory(
      p.join(sandbox.path, 'runneradmin', 'files'),
    ).create(recursive: true);
    for (final root in [configured, canonical]) {
      await File(p.join(root.path, 'download.bin')).writeAsBytes([1, 2, 3]);
      await Directory(p.join(root.path, 'nested')).create();
    }
  });
  tearDown(() async => sandbox.delete(recursive: true));
  Future<void> aliasCheck(
    String path, {
    bool mayNotExist = false,
    String? substitutedPhysicalPath,
  }) => IOOverrides.runWithIOOverrides(
    () => validateTelegramCachePath(
      Directory(configured.path),
      path,
      mayNotExist: mayNotExist,
    ),
    _AliasResolution(
      configured.path,
      canonical.path,
      substitutedPhysicalPath: substitutedPhysicalPath,
    ),
  );

  test(
    'configured short spelling remains trusted after root expands to long spelling',
    () async {
      await aliasCheck(p.join(configured.path, 'download.bin'));
    },
  );
  test(
    'canonical spelling is also accepted under the exact same trusted cache',
    () async {
      await aliasCheck(p.join(canonical.path, 'download.bin'));
    },
  );
  test(
    'generated nonexistent leaf can use configured spelling after parent resolves',
    () async {
      await aliasCheck(
        p.join(configured.path, 'nested', 'new.bin'),
        mayNotExist: true,
      );
    },
  );
  test(
    'missing generated ancestors resolve from nearest existing trusted parent',
    () async {
      await aliasCheck(
        p.join(configured.path, 'nested', 'not-created', 'new.bin'),
        mayNotExist: true,
      );
    },
  );
  test('missing existing-download leaf is refused', () async {
    await expectLater(
      aliasCheck(p.join(configured.path, 'missing.bin')),
      throwsA(isA<TelegramCachePathException>()),
    );
  });
  test(
    'configured-prefix siblings and unrelated aliases cannot enter the cache',
    () async {
      for (final path in [
        p.join('${configured.path}-other', 'download.bin'),
        p.join(sandbox.path, 'other-alias', 'download.bin'),
      ]) {
        await expectLater(
          aliasCheck(path),
          throwsA(isA<TelegramCachePathException>()),
        );
      }
    },
  );
  test('relative paths, traversal and root-as-file are refused', () async {
    for (final path in [
      'download.bin',
      '${configured.path}${p.separator}nested${p.separator}..${p.separator}download.bin',
      configured.path,
    ]) {
      await expectLater(
        aliasCheck(path, mayNotExist: true),
        throwsA(isA<TelegramCachePathException>()),
      );
    }
  });
  test(
    'physical target cannot escape after configured lexical prefix passed',
    () async {
      await expectLater(
        aliasCheck(
          p.join(configured.path, 'download.bin'),
          substitutedPhysicalPath: p.join(sandbox.path, 'outside.bin'),
        ),
        throwsA(isA<TelegramCachePathException>()),
      );
    },
  );
  test(
    'missing leaf cannot escape through physical nearest existing parent',
    () async {
      await expectLater(
        aliasCheck(
          p.join(configured.path, 'nested', 'new.bin'),
          mayNotExist: true,
          substitutedPhysicalPath: sandbox.path,
        ),
        throwsA(isA<TelegramCachePathException>()),
      );
    },
  );
  test('existing directories are never accepted as generated files', () async {
    await expectLater(
      aliasCheck(p.join(configured.path, 'nested'), mayNotExist: true),
      throwsA(isA<TelegramCachePathException>()),
    );
  });
  test(
    'real file and directory symlinks remain forbidden even when pointing inside cache',
    () async {
      await Link(
        p.join(configured.path, 'file-link'),
      ).create(p.join(configured.path, 'download.bin'));
      await Link(
        p.join(configured.path, 'directory-link'),
      ).create(p.join(configured.path, 'nested'));
      for (final path in [
        p.join(configured.path, 'file-link'),
        p.join(configured.path, 'directory-link', 'new.bin'),
      ]) {
        await expectLater(
          aliasCheck(path, mayNotExist: true),
          throwsA(isA<TelegramCachePathException>()),
        );
      }
    },
  );
  test(
    'cache root replacement by symlink is never trusted through canonicalization',
    () async {
      await configured.delete(recursive: true);
      await Link(configured.path).create(canonical.path);
      await expectLater(
        aliasCheck(p.join(configured.path, 'download.bin')),
        throwsA(isA<TelegramCachePathException>()),
      );
    },
  );
  test(
    'sponsored media uses the same checked cache and preserves actual bytes',
    () async {
      final host = TestTdHost(Directory(p.join(sandbox.path, 'account')));
      final account = await openTestAccount(host, TestSecrets());
      try {
        host.cloud.bytes[1] = [10, 20, 30];
        host.cloud.names[1] = 'service-video.mp4';
        host.sponsored = [
          {
            '@type': 'sponsoredMessage',
            'message_id': 55,
            'sponsor': {'url': 'https://t.me/example'},
            'content': {
              '@type': 'messageVideo',
              'caption': {'@type': 'formattedText', 'text': '', 'entities': []},
              'video': {
                'video': {'id': 1, 'size': 3},
              },
            },
          },
        ];
        final media = (await account.loadSponsoredMessages(-100100)).single;
        expect(await File(media.mediaPath!).readAsBytes(), [10, 20, 30]);
        expect(host.requests.any((q) => q['@type'] == 'viewMessages'), false);
      } finally {
        await account.close();
      }
    },
  );
}

// Models Windows8.3 expansion on any host without replacing the real component
// type/no-follow checks. These are spelling aliases, not symbolic-link fixtures.
final class _AliasResolution extends IOOverrides {
  _AliasResolution(this.alias, this.canonical, {this.substitutedPhysicalPath});
  final String alias, canonical;
  final String? substitutedPhysicalPath;
  String resolve(String path) {
    if (p.equals(path, alias)) return canonical;
    if (p.isWithin(alias, path))
      return substitutedPhysicalPath ??
          p.join(canonical, p.relative(path, from: alias));
    return path;
  }

  @override
  Directory createDirectory(String path) =>
      _ResolvedDirectory(super.createDirectory(path), resolve);
  @override
  File createFile(String path) =>
      _ResolvedFile(super.createFile(path), resolve);
}

final class _ResolvedDirectory implements Directory {
  _ResolvedDirectory(this.delegate, this.resolve);
  final Directory delegate;
  final String Function(String) resolve;
  @override
  String get path => delegate.path;
  @override
  Future<String> resolveSymbolicLinks() async =>
      resolve(await delegate.resolveSymbolicLinks());
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _ResolvedFile implements File {
  _ResolvedFile(this.delegate, this.resolve);
  final File delegate;
  final String Function(String) resolve;
  @override
  String get path => delegate.path;
  @override
  Future<String> resolveSymbolicLinks() async =>
      resolve(await delegate.resolveSymbolicLinks());
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
