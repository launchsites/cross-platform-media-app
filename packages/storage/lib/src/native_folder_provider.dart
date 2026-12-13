import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'local_folder_provider.dart';
import 'provider.dart';

/// Adapter over the documented native folder channel, injected by the Flutter
/// platform bridge. No external security-scoped path is exposed to Dart.
final class NativeFolderOperations {
  const NativeFolderOperations({required this.invoke, required this.events});
  final Future<Object?> Function(String method, Map<String, Object?> arguments)
  invoke;
  final Stream<Map<String, Object?>> events;
}

final class NativeFolderProvider implements StorageProvider {
  NativeFolderProvider({
    required this.id,
    required this.bookmarkId,
    required this.operations,
    required this.temporaryDirectory,
    this.maximumIndexedEntries = 20000,
    this.maximumDirectoryDepth = 16,
  }) {
    if (id.isEmpty ||
        bookmarkId.isEmpty ||
        maximumIndexedEntries < 1 ||
        maximumDirectoryDepth < 1) {
      throw ArgumentError('Invalid native folder configuration');
    }
  }
  @override
  final String id;
  final String bookmarkId;
  final NativeFolderOperations operations;

  /// Must be an app-owned Application Support directory on Apple platforms.
  final Directory temporaryDirectory;
  final int maximumIndexedEntries, maximumDirectoryDepth;
  @override
  final ProviderCapabilities capabilities = const ProviderCapabilities(
    resumable: true,
    independentIntegrityVerification: true,
  );

  Future<Object?> _invoke(String method, Map<String, Object?> arguments) async {
    try {
      return await operations.invoke(method, {
        'bookmarkId': bookmarkId,
        ...arguments,
      });
    } on ProviderFailure {
      rethrow;
    } catch (_) {
      throw const ProviderFailure(
        'The selected Files folder is unavailable. Reconnect it or choose the folder again.',
        retryable: true,
      );
    }
  }

  @override
  Future<void> checkAvailable() async {
    await _invoke('folderList', {'path': ''});
  }

  @override
  Future<RemoteFile?> metadata(String key) async {
    LocalFolderProvider.validateKey(key);
    final sidecar = '$key.studio.json';
    final indexStat = _object(await _invoke('folderStat', {'key': sidecar}));
    if (indexStat['exists'] != true) return null;
    if (indexStat['bytes'] is! int ||
        (indexStat['bytes'] as int) > 256 * 1024) {
      throw const ProviderFailure('The shared file metadata is invalid.');
    }
    final raw = await _invoke('folderReadMetadata', {
      'key': sidecar,
      'maxBytes': 256 * 1024,
    });
    try {
      if (raw is! List || raw.length > 256 * 1024)
        throw const FormatException();
      final decoded = RemoteFile.fromJson(
        Map<String, Object?>.from(
          jsonDecode(utf8.decode(raw.cast<int>())) as Map,
        ),
      );
      if (decoded.key != key) throw const FormatException();
      final data = _object(await _invoke('folderStat', {'key': key}));
      if (data['exists'] != true) return null;
      if (data['bytes'] != decoded.bytes)
        throw const ProviderFailure(
          'The shared file is incomplete or changed.',
        );
      return RemoteFile(
        providerId: id,
        key: key,
        bytes: decoded.bytes,
        sha256: decoded.sha256,
        createdUtc: decoded.createdUtc,
        metadata: decoded.metadata,
      );
    } on FormatException {
      throw const ProviderFailure('The shared file metadata cannot be read.');
    } on TypeError {
      throw const ProviderFailure('The shared file metadata cannot be read.');
    }
  }

  @override
  Stream<RemoteFile> list({String prefix = ''}) async* {
    LocalFolderProvider.validateKey(prefix, allowEmpty: true);
    final pending = <String>[''];
    final visited = <String>{};
    var count = 0;
    while (pending.isNotEmpty) {
      final directory = pending.removeLast();
      if (!visited.add(directory)) continue;
      final response = await _invoke('folderList', {'path': directory});
      if (response is! List)
        throw const ProviderFailure(
          'The Files folder returned invalid entries.',
        );
      for (final value in response) {
        if (++count > maximumIndexedEntries) {
          yield* Stream<RemoteFile>.error(
            const ProviderFailure(
              'The shared folder index reached its file limit. Choose a smaller workspace folder.',
            ),
          );
          return;
        }
        try {
          final entry = _object(value);
          final key = entry['key'];
          if (key is! String ||
              key.startsWith('/') ||
              key.contains('\\') ||
              key
                  .split('/')
                  .any((part) => part == '.' || part == '..' || part.isEmpty))
            throw const FormatException();
          final parent = key.contains('/')
              ? key.substring(0, key.lastIndexOf('/'))
              : '';
          if (parent != directory) throw const FormatException();
          final name = key.split('/').last;
          if (name.startsWith('.studio-') ||
              name.startsWith('.media-workspace-'))
            continue;
          if (entry['isDirectory'] == true) {
            LocalFolderProvider.validateKey(key);
            if (key.split('/').length >= maximumDirectoryDepth) {
              yield* Stream<RemoteFile>.error(
                const ProviderFailure(
                  'A sharing folder is nested too deeply to index.',
                ),
              );
            } else {
              pending.add(key);
            }
          } else if (key.endsWith('.studio.json')) {
            final dataKey = key.substring(
              0,
              key.length - '.studio.json'.length,
            );
            if (prefix.isNotEmpty &&
                dataKey != prefix &&
                !dataKey.startsWith('$prefix/'))
              continue;
            final file = await metadata(dataKey);
            if (file != null) yield file;
          }
        } on ProviderFailure catch (error) {
          yield* Stream<RemoteFile>.error(error);
        } on FormatException {
          yield* Stream<RemoteFile>.error(
            const ProviderFailure('A shared folder entry is invalid.'),
          );
        }
      }
    }
  }

  @override
  Future<RemoteFile> upload({
    required String sourcePath,
    required String key,
    required CancellationToken cancellation,
    required ProgressCallback onProgress,
    Map<String, Object?> metadata = const {},
  }) async {
    LocalFolderProvider.validateKey(key);
    final source = File(sourcePath);
    final bytes = await source.length();
    final hash = await sha256File(source, cancellation: cancellation);
    final existing = await this.metadata(key);
    if (existing != null) {
      if (existing.bytes != bytes || existing.sha256 != hash) {
        throw const ProviderFailure(
          'Another shared file already uses this filename.',
        );
      }
      final stat = _object(
        await _invoke('folderStat', {'key': key, 'includeHash': true}),
      );
      if (stat['sha256'] != hash)
        throw const ProviderFailure(
          'The shared file did not pass integrity verification.',
        );
      onProgress(TransferProgress(bytes, bytes));
      return existing;
    }
    final record = RemoteFile(
      providerId: id,
      key: key,
      bytes: bytes,
      sha256: hash,
      createdUtc: (await source.lastModified()).toUtc(),
      metadata: metadata,
    );
    final encoded = utf8.encode(jsonEncode(record.toJson()));
    if (encoded.length > 256 * 1024)
      throw const ProviderFailure('The file metadata is too large to share.');
    await _copy(
      'folderUpload',
      key,
      sourcePath,
      hash,
      bytes,
      cancellation,
      onProgress,
    );
    cancellation.throwIfCancelled();
    await temporaryDirectory.create(recursive: true);
    final sidecar = File(
      p.join(
        temporaryDirectory.path,
        '${_operationId('sidecar', key, hash)}.json',
      ),
    );
    try {
      await sidecar.writeAsBytes(encoded, flush: true);
      final sideHash = sha256.convert(encoded).toString();
      await _copy(
        'folderUpload',
        '$key.studio.json',
        sidecar.path,
        sideHash,
        encoded.length,
        cancellation,
        (_) {},
      );
    } finally {
      if (await sidecar.exists()) await sidecar.delete();
    }
    return record;
  }

  @override
  Future<RemoteFile> download({
    required String key,
    required String destinationPath,
    required CancellationToken cancellation,
    required ProgressCallback onProgress,
  }) async {
    final file = await metadata(key);
    if (file == null)
      throw const ProviderFailure('This shared file is no longer available.');
    await _copy(
      'folderDownload',
      key,
      destinationPath,
      file.sha256,
      file.bytes,
      cancellation,
      onProgress,
    );
    return file;
  }

  Future<void> _copy(
    String method,
    String key,
    String localPath,
    String hash,
    int bytes,
    CancellationToken cancellation,
    ProgressCallback progress,
  ) async {
    cancellation.throwIfCancelled();
    final operationId = _operationId(method, key, hash);
    var finished = false;
    final subscription = operations.events.listen((event) {
      if (event['type'] != 'folderProgress' ||
          event['operationId'] != operationId ||
          cancellation.isCancelled)
        return;
      final transferred = event['bytes'], total = event['totalBytes'];
      if (transferred is int &&
          total is int &&
          transferred >= 0 &&
          total == bytes &&
          transferred <= total) {
        progress(TransferProgress(transferred, total));
      }
    }, onError: (Object _) {});
    cancellation.whenCancelled.then((_) async {
      if (!finished) {
        try {
          await operations.invoke('folderCancel', {'operationId': operationId});
        } catch (_) {
          /* Native work still must settle before this method returns. */
        }
      }
    });
    try {
      final result = _object(
        await _invoke(method, {
          'operationId': operationId,
          'key': key,
          'localPath': localPath,
          'expectedSha256': hash,
          if (cancellation.bytesPerSecond != null)
            'bytesPerSecond': cancellation.bytesPerSecond,
        }),
      );
      cancellation.throwIfCancelled();
      if (result['key'] != key ||
          result['bytes'] != bytes ||
          result['sha256'] != hash ||
          result['integrity'] != 'sha256' ||
          result['confirmation'] != 'coordinatedDestination') {
        throw const ProviderFailure(
          'The Files copy did not pass integrity verification.',
        );
      }
      progress(TransferProgress(bytes, bytes));
    } catch (_) {
      cancellation.throwIfCancelled();
      rethrow;
    } finally {
      finished = true;
      await subscription.cancel();
    }
  }

  String _operationId(String direction, String key, String hash) {
    final digest = sha256
        .convert(utf8.encode('$bookmarkId\n$direction\n$key\n$hash'))
        .bytes
        .toList();
    digest[6] = (digest[6] & 15) | 0x50;
    digest[8] = (digest[8] & 63) | 0x80;
    final text = digest
        .take(16)
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    return '${text.substring(0, 8)}-${text.substring(8, 12)}-${text.substring(12, 16)}-${text.substring(16, 20)}-${text.substring(20, 32)}';
  }
}

Map<String, Object?> _object(Object? value) => value is Map
    ? Map<String, Object?>.from(value)
    : throw const ProviderFailure(
        'The Files provider returned invalid information.',
      );
