import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:studio_storage/studio_storage.dart';
import 'package:studio_telegram/src/download_path.dart';
import 'package:test/test.dart';

const root =
    '/var/mobile/Containers/Data/Application/01234567-89AB-CDEF-0123-456789ABCDEF';
const target = '$root/Library/Application Support/shared-files/movie.mp4';

Future<File> onDevice(
  String path, {
  String? link,
  String resolved = '/private$root',
}) => IOOverrides.runZoned(
  () => checkedTelegramDownloadTarget(path, isIOS: true),
  createDirectory: (value) {
    expect(value, root);
    return _Container(resolved);
  },
  fseGetTypeSync: (value, follow) {
    expect(follow, isFalse);
    if (value == '/var' || value == link) return FileSystemEntityType.link;
    return FileSystemEntityType.notFound;
  },
);

void main() {
  test(
    'missing download tail works through verified iOS container alias',
    () async {
      expect((await onDevice(target)).path, '/private$target');
      expect((await onDevice('/private$target')).path, '/private$target');
    },
  );
  test(
    'refuses a different physical container or non-container /var path',
    () async {
      for (final attempt in [
        () => onDevice(target, resolved: '/private${root}0'),
        () =>
            onDevice('/var/mobile/Containers/Data/Application/other/movie.mp4'),
        () => onDevice('$root/../other/movie.mp4'),
      ]) {
        await expectLater(attempt(), throwsA(isA<ProviderFailure>()));
      }
    },
  );
  test(
    'container, nested and leaf links remain forbidden through the alias',
    () async {
      for (final link in [
        '/private$root',
        '/private$root/Library',
        '/private$target',
      ]) {
        await expectLater(
          onDevice(target, link: link),
          throwsA(isA<ProviderFailure>()),
        );
      }
    },
  );
  test(
    'ordinary download still rejects a real linked parent or file',
    () async {
      final temp = await Directory.systemTemp.createTemp('download-path-');
      addTearDown(() => temp.delete(recursive: true));
      final folder = await temp.resolveSymbolicLinks();
      final ordinary = p.join(folder, 'movie.mp4');
      expect(
        (await checkedTelegramDownloadTarget(ordinary, isIOS: false)).path,
        ordinary,
      );
      await Link(p.join(folder, 'alias')).create(folder);
      await Link(ordinary).create(p.join(folder, 'missing'));
      for (final path in [ordinary, p.join(folder, 'alias', 'other.mp4')]) {
        await expectLater(
          checkedTelegramDownloadTarget(path, isIOS: false),
          throwsA(isA<ProviderFailure>()),
        );
      }
    },
    skip: Platform.isWindows,
  );
}

final class _Container implements Directory {
  _Container(this.resolved);
  final String resolved;
  @override
  Future<String> resolveSymbolicLinks() async => resolved;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
