import 'dart:io';
import 'dart:typed_data';

import 'package:studio_database/src/manifest_read.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late File file;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('manifest-read-');
    file = await File(
      '${directory.path}/Recording Final Manifest.json',
    ).writeAsString('{"schemaVersion":2}', flush: true);
  });
  tearDown(() => directory.delete(recursive: true));

  test(
    'a visible Windows manifest can be briefly locked during publication',
    () async {
      for (final code in [32, 33]) {
        final locked = _LockedFile(file, code, 2);
        expect(
          await readManifestFile(locked, windows: true),
          await file.readAsBytes(),
        );
        expect(locked.reads, 3);
      }
    },
  );

  test(
    'persistent Windows locks are bounded and the original error survives',
    () async {
      final locked = _LockedFile(file, 32, 99);
      await expectLater(
        readManifestFile(locked, windows: true),
        throwsA(same(locked.error)),
      );
      expect(locked.reads, 6);
    },
  );

  test(
    'a non-Windows failure or unrelated access error is never retried',
    () async {
      for (final (code, windows) in [(32, false), (2, true), (5, true)]) {
        final locked = _LockedFile(file, code, 2);
        await expectLater(
          readManifestFile(locked, windows: windows),
          throwsA(same(locked.error)),
        );
        expect(locked.reads, 1);
      }
    },
  );

  test(
    'revalidation refuses a changed file after a Windows sharing violation',
    () async {
      final locked = _LockedFile(
        file,
        32,
        1,
        onFailure: () => file.writeAsBytesSync(Uint8List(2097153)),
      );
      await expectLater(
        readManifestFile(locked, windows: true),
        throwsFormatException,
      );
      expect(locked.reads, 1);
    },
  );
}

final class _LockedFile implements File {
  _LockedFile(this.file, int code, this.failures, {this.onFailure})
    : error = PathAccessException(file.path, OSError('Test failure', code));
  final File file;
  final int failures;
  final void Function()? onFailure;
  final PathAccessException error;
  int reads = 0;
  @override
  String get path => file.path;
  @override
  Future<int> length() => file.length();
  @override
  Future<Uint8List> readAsBytes() async {
    if (++reads <= failures) {
      onFailure?.call();
      throw error;
    }
    return file.readAsBytes();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
