import 'dart:convert';
import 'dart:io';

import 'package:studio_storage/studio_storage.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late Directory remote;
  late LocalFolderProvider provider;
  late File source;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('studio-storage-');
    remote = await Directory('${directory.path}/remote').create();
    provider = LocalFolderProvider(id: 'folder', root: remote);
    source = await File(
      '${directory.path}/source.mp4',
    ).writeAsBytes(List<int>.generate(1024 * 1024 + 79, (i) => i % 251));
  });
  tearDown(() async {
    await directory.delete(recursive: true);
  });

  Future<RemoteFile> upload({
    CancellationToken? token,
    ProgressCallback? progress,
    String key = 'day/game.mp4',
  }) => provider.upload(
    sourcePath: source.path,
    key: key,
    cancellation: token ?? CancellationToken(),
    onProgress: progress ?? (_) {},
    metadata: {'recordingId': 'recording-a', 'segmentIndex': 1},
  );

  test(
    'publishes validated data, lists metadata and downloads without changing source',
    () async {
      final progress = <int>[];
      final uploaded = await upload(
        progress: (p) => progress.add(p.transferredBytes),
      );
      expect(progress.first, 0);
      expect(progress.last, await source.length());
      expect(progress, orderedEquals([...progress]..sort()));
      expect(uploaded.sha256, await sha256File(source));
      expect(uploaded.metadata['recordingId'], 'recording-a');
      expect((await provider.list().toList()).single.key, 'day/game.mp4');
      final destination = '${directory.path}/downloads/game.mp4';
      await provider.download(
        key: uploaded.key,
        destinationPath: destination,
        cancellation: CancellationToken(),
        onProgress: (_) {},
      );
      expect(await sha256File(File(destination)), uploaded.sha256);
      expect(await source.exists(), isTrue);
      expect(await provider.list(prefix: 'other').toList(), isEmpty);
    },
  );

  test(
    'cancelled upload stays private and resumes from confirmed local partial bytes',
    () async {
      final token = CancellationToken();
      var copied = 0;
      await expectLater(
        upload(
          token: token,
          progress: (p) {
            copied = p.transferredBytes;
            if (copied >= 256 * 1024) token.cancel();
          },
        ),
        throwsA(isA<TransferCancellation>()),
      );
      expect(await provider.list().toList(), isEmpty);
      expect(await File('${remote.path}/day/game.mp4').exists(), isFalse);
      final resumed = <int>[];
      await upload(progress: (p) => resumed.add(p.transferredBytes));
      expect(resumed.first, copied);
      expect(await provider.metadata('day/game.mp4'), isNotNull);
      expect(await source.exists(), isTrue);
    },
  );

  test(
    'non-object partial metadata restarts copying from the original',
    () async {
      final token = CancellationToken();
      final originalHash = await sha256File(source);
      await expectLater(
        upload(
          token: token,
          progress: (value) {
            if (value.transferredBytes >= 256 * 1024) token.cancel();
          },
        ),
        throwsA(isA<TransferCancellation>()),
      );
      final partial = await Directory('${remote.path}/.studio-partials')
          .list()
          .where((file) => file.path.endsWith('.partial'))
          .cast<File>()
          .single;
      expect(await partial.length(), greaterThan(0));
      await File('${partial.path}.json').writeAsString('null', flush: true);

      final progress = <int>[];
      final result = await upload(
        progress: (value) => progress.add(value.transferredBytes),
      );
      expect(progress.first, 0);
      expect(result.sha256, originalHash);
      expect(
        await sha256File(File('${remote.path}/day/game.mp4')),
        originalHash,
      );
      expect(await sha256File(source), originalHash);
      expect(await partial.exists(), isFalse);
    },
  );

  test(
    'concurrent clients cannot mutate the same publication partial',
    () async {
      final results = await Future.wait(
        List.generate(4, (_) async {
          try {
            return await upload();
          } catch (error) {
            return error;
          }
        }),
      );
      expect(results.whereType<RemoteFile>(), hasLength(1));
      expect(results.whereType<ProviderFailure>(), hasLength(3));
      expect((await provider.list().toList()), hasLength(1));
      expect(await source.exists(), isTrue);
    },
  );

  test(
    'ambiguous successful delivery is reconciled without duplicate files',
    () async {
      final first = await upload();
      final second = await upload();
      expect(second.sha256, first.sha256);
      expect((await provider.list().toList()).length, 1);
      await source.writeAsBytes([1, 2, 3]);
      await expectLater(upload(), throwsA(isA<ProviderFailure>()));
      expect(await File('${remote.path}/day/game.mp4').length(), first.bytes);
    },
  );

  test(
    'recovers data publication interrupted before sidecar publication',
    () async {
      await Directory('${remote.path}/day').create();
      await source.copy('${remote.path}/day/game.mp4');
      expect(await provider.metadata('day/game.mp4'), isNull);
      await upload();
      expect((await provider.list().toList()).length, 1);
    },
  );

  test('concurrent downloads to one local path have a single owner', () async {
    await upload();
    final destination = '${directory.path}/download.mp4';
    final results = await Future.wait(
      List.generate(4, (_) async {
        try {
          return await provider.download(
            key: 'day/game.mp4',
            destinationPath: destination,
            cancellation: CancellationToken(),
            onProgress: (_) {},
          );
        } catch (error) {
          return error;
        }
      }),
    );
    expect(results.whereType<RemoteFile>(), hasLength(1));
    expect(results.whereType<ProviderFailure>(), hasLength(3));
    expect(await sha256File(File(destination)), await sha256File(source));
  });

  test('never replaces an unrelated local download', () async {
    await upload();
    final destination = await File(
      '${directory.path}/other.mp4',
    ).writeAsString('keep');
    await expectLater(
      provider.download(
        key: 'day/game.mp4',
        destinationPath: destination.path,
        cancellation: CancellationToken(),
        onProgress: (_) {},
      ),
      throwsA(isA<ProviderFailure>()),
    );
    expect(await destination.readAsString(), 'keep');
  });

  test('reuses only independently validated local files', () async {
    final result = await upload();
    final destination = await source.copy('${directory.path}/download.mp4');
    final samples = <int>[];
    await provider.download(
      key: result.key,
      destinationPath: destination.path,
      cancellation: CancellationToken(),
      onProgress: (p) => samples.add(p.transferredBytes),
    );
    expect(samples, [result.bytes]);
  });

  test('rejects traversal and cross-platform reserved names', () async {
    for (final key in [
      '../escape',
      '/absolute',
      r'C:\secret',
      r'foo\bar',
      'a/../b',
      'a//b',
      'CON.mp4',
      'file.',
      '.studio-partials/x',
      'foo.studio.json',
      'a/\u0000b',
      'bad?name',
    ]) {
      await expectLater(
        upload(key: key),
        throwsA(isA<ProviderFailure>()),
        reason: key,
      );
    }
    expect(await File('${directory.path}/escape').exists(), isFalse);
  });

  test('rejects symlink destination directories and sidecars', () async {
    if (Platform.isWindows) return; // Windows creation needs system privilege.
    final outside = await Directory('${directory.path}/outside').create();
    await Link('${remote.path}/day').create(outside.path);
    await expectLater(upload(), throwsA(isA<ProviderFailure>()));
    expect(await outside.list().toList(), isEmpty);
    await Link('${remote.path}/day').delete();
    await Directory('${remote.path}/day').create();
    final target = await File('${outside.path}/metadata').writeAsString('keep');
    await Link('${remote.path}/day/game.mp4.studio.json').create(target.path);
    await expectLater(upload(), throwsA(isA<ProviderFailure>()));
    expect(await target.readAsString(), 'keep');
  });

  test(
    'detects corrupt shared media instead of reporting successful download',
    () async {
      await upload();
      final file = File('${remote.path}/day/game.mp4');
      final data = await file.readAsBytes();
      data[0] ^= 255;
      await file.writeAsBytes(data);
      await expectLater(
        provider.download(
          key: 'day/game.mp4',
          destinationPath: '${directory.path}/download.mp4',
          cancellation: CancellationToken(),
          onProgress: (_) {},
        ),
        throwsA(isA<ProviderFailure>()),
      );
      expect(await File('${directory.path}/download.mp4').exists(), isFalse);
    },
  );

  test('rejects corrupt sidecars and future schemas', () async {
    await upload();
    final sidecar = File('${remote.path}/day/game.mp4.studio.json');
    final data = jsonDecode(await sidecar.readAsString()) as Map;
    data['schemaVersion'] = 999;
    await sidecar.writeAsString(jsonEncode(data));
    await expectLater(
      provider.metadata('day/game.mp4'),
      throwsA(isA<ProviderFailure>()),
    );
  });
}
