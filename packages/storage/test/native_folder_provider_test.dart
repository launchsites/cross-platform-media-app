import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:studio_storage/studio_storage.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late NativeFolderProvider provider;
  late NativeFolderTestHost host;
  late File source;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('studio-native-folder-');
    host = NativeFolderTestHost(
      await Directory('${directory.path}/external').create(),
    );
    provider = NativeFolderProvider(
      id: 'local-provider',
      bookmarkId: 'opaque-bookmark',
      operations: NativeFolderOperations(
        invoke: host.invoke,
        events: host.events.stream,
      ),
      temporaryDirectory: Directory('${directory.path}/support'),
    );
    source = await File(
      '${directory.path}/source.mp4',
    ).writeAsBytes(List.generate(600000, (i) => i % 251));
  });
  tearDown(() async {
    await host.events.close();
    await directory.delete(recursive: true);
  });
  Future<RemoteFile> upload({
    CancellationToken? token,
    ProgressCallback? progress,
  }) => provider.upload(
    sourcePath: source.path,
    key: 'recording/Part001.mp4',
    cancellation: token ?? CancellationToken(),
    onProgress: progress ?? (_) {},
  );
  test(
    'native channel publishes normal data plus index and downloads verified bytes',
    () async {
      final samples = <int>[];
      final file = await upload(
        progress: (value) => samples.add(value.transferredBytes),
      );
      expect(samples.last, await source.length());
      expect(file.sha256, await sha256File(source));
      expect(
        (await provider.list().toList()).single.key,
        'recording/Part001.mp4',
      );
      final destination = '${directory.path}/download.mp4';
      await provider.download(
        key: file.key,
        destinationPath: destination,
        cancellation: CancellationToken(),
        onProgress: (_) {},
      );
      expect(await sha256File(File(destination)), file.sha256);
      expect(await source.exists(), isTrue);
      expect(
        host.calls
            .where((c) => c.$1 == 'folderUpload')
            .every(
              (c) => RegExp(
                r'^[a-f0-9]{8}-[a-f0-9]{4}-5[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$',
              ).hasMatch(c.$2['operationId'] as String),
            ),
        isTrue,
      );
    },
  );
  test(
    'sidecar interruption stays unindexed and stable native operation identity retries safely',
    () async {
      host.failSidecar = true;
      await expectLater(upload(), throwsA(isA<ProviderFailure>()));
      expect(
        await File('${host.root.path}/recording/Part001.mp4').exists(),
        isTrue,
      );
      expect(await provider.list().toList(), isEmpty);
      host.failSidecar = false;
      await upload();
      expect(await provider.list().toList(), hasLength(1));
      final calls = host.calls
          .where(
            (c) =>
                c.$1 == 'folderUpload' &&
                c.$2['key'] == 'recording/Part001.mp4',
          )
          .toList();
      expect(calls[0].$2['operationId'], calls[1].$2['operationId']);
    },
  );
  test(
    'passes actual native byte budget and cancellation without publishing unfinished file',
    () async {
      final token = CancellationToken(bytesPerSecond: () => 12345);
      await expectLater(
        upload(
          token: token,
          progress: (p) {
            if (p.transferredBytes > 0) token.cancel();
          },
        ),
        throwsA(isA<TransferCancellation>()),
      );
      expect(host.calls.any((c) => c.$1 == 'folderCancel'), isTrue);
      expect(
        host.calls
            .firstWhere((c) => c.$1 == 'folderUpload')
            .$2['bytesPerSecond'],
        12345,
      );
      expect(await provider.list().toList(), isEmpty);
      expect(await source.exists(), isTrue);
    },
  );
  test(
    'independent local provider identities can read the same native destination',
    () async {
      await upload();
      final peer = NativeFolderProvider(
        id: 'peer-provider',
        bookmarkId: 'opaque-bookmark',
        operations: provider.operations,
        temporaryDirectory: provider.temporaryDirectory,
      );
      expect((await peer.list().toList()).single.providerId, 'peer-provider');
    },
  );
  test('unsafe logical keys never reach native copy methods', () async {
    await expectLater(
      provider.upload(
        sourcePath: source.path,
        key: '../private.mp4',
        cancellation: CancellationToken(),
        onProgress: (_) {},
      ),
      throwsA(isA<ProviderFailure>()),
    );
    expect(host.calls, isEmpty);
  });
  test(
    'missing bookmark is reported unavailable without claiming files deleted',
    () async {
      host.unavailable = true;
      final result = await RemoteRecordingIndex(provider).scan();
      expect(result.destinationAvailable, isFalse);
      expect(result.issues, isNotEmpty);
    },
  );
}

/// Test-only channel host. It exercises real temp-file bytes and documents the
/// agreed method contract; it does not verify Apple security-scope behavior.
class NativeFolderTestHost {
  NativeFolderTestHost(this.root);
  final Directory root;
  final events = StreamController<Map<String, Object?>>.broadcast();
  final calls = <(String, Map<String, Object?>)>[];
  final cancelled = <String>{};
  bool failSidecar = false, unavailable = false;
  Future<Object?> invoke(String method, Map<String, Object?> args) async {
    calls.add((method, args));
    if (method == 'folderCancel') {
      cancelled.add(args['operationId'] as String);
      return null;
    }
    if (unavailable) throw StateError('revoked bookmark');
    final key = args['key'] as String?;
    if (method == 'folderList') {
      final path = args['path'] as String;
      final entries = <Map<String, Object?>>[];
      await for (final item in Directory(p.join(root.path, path)).list()) {
        final relative = p
            .relative(item.path, from: root.path)
            .replaceAll(p.separator, '/');
        entries.add({
          'key': relative,
          'name': p.basename(item.path),
          'isDirectory': item is Directory,
          'bytes': item is File ? await item.length() : 0,
        });
      }
      return entries;
    }
    final remote = File(p.join(root.path, key!));
    if (method == 'folderStat')
      return await remote.exists()
          ? {
              'exists': true,
              'bytes': await remote.length(),
              if (args['includeHash'] == true)
                'sha256': await sha256File(remote),
            }
          : {'exists': false};
    if (method == 'folderReadMetadata') return remote.readAsBytes();
    final upload = method == 'folderUpload';
    final operation = args['operationId'] as String;
    if (upload && key.endsWith('.studio.json') && failSidecar)
      throw StateError('interrupted sidecar');
    final source = upload ? File(args['localPath'] as String) : remote;
    final destination = upload ? remote : File(args['localPath'] as String);
    await destination.parent.create(recursive: true);
    final bytes = await source.length();
    final hash = await sha256File(source);
    if (await destination.exists()) {
      if (await sha256File(destination) != hash) throw StateError('collision');
    } else {
      final partial = File('${destination.path}.testpartial');
      final output = await partial.open(mode: FileMode.write);
      var count = 0;
      try {
        await for (final chunk in source.openRead()) {
          if (cancelled.contains(operation)) throw StateError('cancelled');
          await output.writeFrom(chunk);
          count += chunk.length;
          events.add({
            'type': 'folderProgress',
            'operationId': operation,
            'bytes': count,
            'totalBytes': bytes,
            'phase': 'copying',
          });
          await Future<void>.delayed(const Duration(milliseconds: 1));
        }
        await output.flush();
      } finally {
        await output.close();
      }
      if (cancelled.contains(operation)) throw StateError('cancelled');
      await partial.rename(destination.path);
    }
    return {
      'key': key,
      'bytes': bytes,
      'sha256': hash,
      'resumedFromBytes': 0,
      'integrity': 'sha256',
      'confirmation': 'coordinatedDestination',
    };
  }
}
