import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import 'provider.dart';

/// A configured folder, including a mounted network share. Only complete files
/// with a versioned sidecar are listed. No original source is ever removed.
final class LocalFolderProvider implements StorageProvider {
  LocalFolderProvider({required this.id, required this.root});
  @override
  final String id;
  final Directory root;
  @override
  final ProviderCapabilities capabilities = const ProviderCapabilities(
    resumable: true,
    independentIntegrityVerification: true,
  );

  @override
  Future<void> checkAvailable() async {
    if (!await root.exists()) {
      throw const ProviderFailure(
        'The sharing folder is unavailable. Reconnect the drive or choose its folder.',
        retryable: true,
      );
    }
    if (await FileSystemEntity.type(root.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw const ProviderFailure(
        'The sharing folder must not be a symbolic link.',
      );
    }
  }

  /// Validates both POSIX and Windows conventions, regardless of the host OS.
  static void validateKey(String key, {bool allowEmpty = false}) {
    if (allowEmpty && key.isEmpty) return;
    if (key.isEmpty ||
        key.length > 1000 ||
        key.contains('\\') ||
        key.contains(':') ||
        key.startsWith('/') ||
        key.codeUnits.any((c) => c < 32 || c == 127)) {
      throw const ProviderFailure('The shared filename is invalid.');
    }
    for (final part in key.split('/')) {
      if (utf8.encode(part).length > 240 ||
          part.isEmpty ||
          part == '.' ||
          part == '..' ||
          part.startsWith('.studio-') ||
          part.endsWith('.studio.json') ||
          part.endsWith('.') ||
          part.endsWith(' ') ||
          RegExp(r'[<>"|?*]').hasMatch(part) ||
          RegExp(
            r'^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(\.|$)',
            caseSensitive: false,
          ).hasMatch(part)) {
        throw const ProviderFailure('The shared filename is invalid.');
      }
    }
  }

  Future<File> _file(String key, {bool createParent = false}) async {
    validateKey(key);
    await checkAvailable();
    final rootPath = await root.resolveSymbolicLinks();
    final components = key.split('/');
    var current = rootPath;
    for (var i = 0; i < components.length; i++) {
      current = p.join(current, components[i]);
      final type = await FileSystemEntity.type(current, followLinks: false);
      if (type == FileSystemEntityType.link) {
        throw const ProviderFailure(
          'A shared file path contains a symbolic link.',
        );
      }
      if (i < components.length - 1) {
        if (type == FileSystemEntityType.notFound && createParent) {
          await Directory(current).create();
        } else if (type != FileSystemEntityType.directory) {
          throw const ProviderFailure('The shared folder path is unavailable.');
        }
      } else if (type != FileSystemEntityType.notFound &&
          type != FileSystemEntityType.file) {
        throw const ProviderFailure('The shared destination is not a file.');
      }
    }
    return File(current);
  }

  @override
  Future<RemoteFile?> metadata(String key) async {
    final file = await _file(key);
    final sidecar = File('${file.path}.studio.json');
    final type = await FileSystemEntity.type(sidecar.path, followLinks: false);
    if (type == FileSystemEntityType.notFound) return null;
    if (type != FileSystemEntityType.file ||
        await sidecar.length() > 256 * 1024) {
      throw const ProviderFailure('The shared file metadata is invalid.');
    }
    try {
      final result = RemoteFile.fromJson(
        Map<String, Object?>.from(
          jsonDecode(await sidecar.readAsString()) as Map,
        ),
      );
      if (result.key != key) {
        throw const FormatException('Destination identity does not match');
      }
      if (!await file.exists()) return null;
      if (await file.length() != result.bytes) {
        throw const ProviderFailure(
          'The shared file is incomplete or changed.',
        );
      }
      // Provider IDs identify this device's selected destination configuration.
      // Another participant writes their own ID into the shared sidecar, so map
      // the reference onto this explicitly configured local provider.
      return RemoteFile(
        providerId: id,
        key: result.key,
        bytes: result.bytes,
        sha256: result.sha256,
        createdUtc: result.createdUtc,
        metadata: result.metadata,
      );
    } on FormatException {
      throw const ProviderFailure('The shared file metadata cannot be read.');
    } on TypeError {
      throw const ProviderFailure('The shared file metadata cannot be read.');
    }
  }

  @override
  Stream<RemoteFile> list({String prefix = ''}) async* {
    validateKey(prefix, allowEmpty: true);
    await checkAvailable();
    // Do not follow links from an untrusted or collaborative destination.
    await for (final entity in root.list(recursive: true, followLinks: false)) {
      if (entity is! File || !entity.path.endsWith('.studio.json')) continue;
      final relative = p.relative(entity.path, from: root.path);
      final key = p
          .split(relative.substring(0, relative.length - '.studio.json'.length))
          .join('/');
      if (prefix.isNotEmpty && key != prefix && !key.startsWith('$prefix/'))
        continue;
      try {
        final item = await metadata(key);
        if (item != null) yield item;
      } on ProviderFailure catch (error) {
        // Forward an error for callers to surface, then continue indexing other
        // completed files. One corrupt sidecar must not hide the whole library.
        yield* Stream<RemoteFile>.error(error);
      } on FileSystemException {
        yield* Stream<RemoteFile>.error(
          const ProviderFailure(
            'A shared file could not be read. Check the sharing drive.',
          ),
        );
      }
    }
  }

  Future<File> _partial(String key) async {
    final directory = Directory(p.join(root.path, '.studio-partials'));
    if (await FileSystemEntity.type(directory.path, followLinks: false) ==
        FileSystemEntityType.link) {
      throw const ProviderFailure(
        'The transfer folder contains a symbolic link.',
      );
    }
    await directory.create();
    final lockKey = Platform.isWindows ? key.toLowerCase() : key;
    final name = sha256.convert(utf8.encode(lockKey)).toString();
    final file = File(p.join(directory.path, '$name.partial'));
    await _rejectSymlink(file.path);
    await _rejectSymlink('${file.path}.json');
    return file;
  }

  static final Set<String> _activeUploadKeys = {};

  @override
  Future<RemoteFile> upload({
    required String sourcePath,
    required String key,
    required CancellationToken cancellation,
    required ProgressCallback onProgress,
    Map<String, Object?> metadata = const {},
  }) async {
    validateKey(key);
    await checkAvailable();
    cancellation.throwIfCancelled();
    final canonical = '${await root.resolveSymbolicLinks()}/$key';
    final canonicalKey = Platform.isWindows
        ? canonical.toLowerCase()
        : canonical;
    if (!_activeUploadKeys.add(canonicalKey)) {
      throw const ProviderFailure(
        'Another transfer is publishing this file.',
        retryable: true,
        retryAfter: Duration(seconds: 1),
      );
    }
    RandomAccessFile? lock;
    try {
      final partial = await _partial(key);
      final lockFile = File('${partial.path}.lock');
      await _rejectSymlink(lockFile.path);
      lock = await lockFile.open(mode: FileMode.append);
      try {
        await lock.lock(FileLock.exclusive);
      } on FileSystemException {
        throw const ProviderFailure(
          'Another transfer is publishing this file.',
          retryable: true,
          retryAfter: Duration(seconds: 1),
        );
      }
      cancellation.throwIfCancelled();
      return await _upload(
        sourcePath: sourcePath,
        key: key,
        cancellation: cancellation,
        onProgress: onProgress,
        metadata: metadata,
      );
    } finally {
      try {
        await lock?.close();
      } finally {
        _activeUploadKeys.remove(canonicalKey);
      }
    }
  }

  Future<RemoteFile> _upload({
    required String sourcePath,
    required String key,
    required CancellationToken cancellation,
    required ProgressCallback onProgress,
    Map<String, Object?> metadata = const {},
  }) async {
    final destination = await _file(key, createParent: true);
    final source = File(sourcePath);
    if (p.equals(p.absolute(sourcePath), p.absolute(destination.path))) {
      throw const ProviderFailure(
        'Choose a sharing folder separate from the recording.',
      );
    }
    final bytes = await source.length();
    cancellation.throwIfCancelled();
    final digest = await sha256File(source, cancellation: cancellation);
    final existing = await this.metadata(key);
    if (existing != null) {
      if (existing.sha256 != digest ||
          existing.bytes != bytes ||
          await sha256File(destination, cancellation: cancellation) != digest) {
        throw const ProviderFailure(
          'A different file already uses this shared filename.',
        );
      }
      onProgress(TransferProgress(bytes, bytes));
      return existing;
    }
    final record = RemoteFile(
      providerId: id,
      key: key,
      bytes: bytes,
      sha256: digest,
      createdUtc: DateTime.now().toUtc(),
      metadata: metadata,
    );
    if (utf8.encode(jsonEncode(record.toJson())).length > 256 * 1024) {
      throw const ProviderFailure('The file metadata is too large to share.');
    }
    final partial = await _partial(key);
    await _copy(source, partial, bytes, digest, cancellation, onProgress);
    cancellation.throwIfCancelled();
    // If a prior process published data and crashed before its sidecar, repair
    // publication only after independently verifying that existing data matches.
    if (await destination.exists()) {
      if (await sha256File(destination, cancellation: cancellation) != digest) {
        throw const ProviderFailure(
          'A different file already uses this shared filename.',
        );
      }
      await partial.delete();
    } else {
      await partial.rename(destination.path);
    }
    await _publishSidecar(destination, record);
    await _removeIfExists(File('${partial.path}.json'));
    return record;
  }

  static final Set<String> _activeDownloadPaths = {};

  @override
  Future<RemoteFile> download({
    required String key,
    required String destinationPath,
    required CancellationToken cancellation,
    required ProgressCallback onProgress,
  }) async {
    final destination = File(p.absolute(destinationPath));
    await _safeLocalParent(destination.parent);
    await _rejectSymlink(destination.path);
    final canonicalPath = p.join(
      await destination.parent.resolveSymbolicLinks(),
      p.basename(destination.path),
    );
    final ownerPath = Platform.isWindows
        ? canonicalPath.toLowerCase()
        : canonicalPath;
    if (!_activeDownloadPaths.add(ownerPath)) {
      throw const ProviderFailure(
        'Another transfer is downloading this file.',
        retryable: true,
        retryAfter: Duration(seconds: 1),
      );
    }
    RandomAccessFile? lock;
    try {
      final lockFile = File('$canonicalPath.studio-transfer.lock');
      await _rejectSymlink(lockFile.path);
      lock = await lockFile.open(mode: FileMode.append);
      try {
        await lock.lock(FileLock.exclusive);
      } on FileSystemException {
        throw const ProviderFailure(
          'Another transfer is downloading this file.',
          retryable: true,
          retryAfter: Duration(seconds: 1),
        );
      }
      cancellation.throwIfCancelled();
      return await _download(
        key: key,
        destinationPath: destinationPath,
        cancellation: cancellation,
        onProgress: onProgress,
      );
    } finally {
      try {
        await lock?.close();
      } finally {
        _activeDownloadPaths.remove(ownerPath);
      }
    }
  }

  Future<RemoteFile> _download({
    required String key,
    required String destinationPath,
    required CancellationToken cancellation,
    required ProgressCallback onProgress,
  }) async {
    final record = await metadata(key);
    if (record == null)
      throw const ProviderFailure('This shared file is no longer available.');
    final source = await _file(key);
    final destination = File(p.absolute(destinationPath));
    await _safeLocalParent(destination.parent);
    await _rejectSymlink(destination.path);
    if (await destination.exists()) {
      if (await destination.length() == record.bytes &&
          await sha256File(destination, cancellation: cancellation) ==
              record.sha256) {
        onProgress(TransferProgress(record.bytes, record.bytes));
        return record;
      }
      throw const ProviderFailure(
        'Another local file already uses this export filename.',
      );
    }
    final partial = File('${destination.path}.studio-partial');
    await _rejectSymlink(partial.path);
    await _rejectSymlink('${partial.path}.json');
    await _copy(
      source,
      partial,
      record.bytes,
      record.sha256,
      cancellation,
      onProgress,
    );
    cancellation.throwIfCancelled();
    // The application has a single queue owner. Another program may still create
    // a destination while copying; never intentionally replace such a file.
    if (await destination.exists()) {
      throw const ProviderFailure(
        'The download destination changed. Choose another filename.',
      );
    }
    await partial.rename(destination.path);
    await _removeIfExists(File('${partial.path}.json'));
    return record;
  }

  Future<void> _copy(
    File source,
    File partial,
    int expectedBytes,
    String expectedHash,
    CancellationToken token,
    ProgressCallback progress,
  ) async {
    final resumeMetadata = File('${partial.path}.json');
    var offset = 0;
    if (await partial.exists() && await resumeMetadata.exists()) {
      try {
        final saved = jsonDecode(await resumeMetadata.readAsString());
        if (saved is Map &&
            saved['sha256'] == expectedHash &&
            saved['bytes'] == expectedBytes) {
          offset = min(await partial.length(), expectedBytes);
        }
      } on FormatException {
        /* Restart an untrusted/incomplete temporary file. */
      }
    }
    if (offset == 0 && await partial.exists()) await partial.delete();
    await resumeMetadata.writeAsString(
      jsonEncode({'sha256': expectedHash, 'bytes': expectedBytes}),
      flush: true,
    );
    final input = await source.open();
    final output = await partial.open(mode: FileMode.append);
    try {
      await input.setPosition(offset);
      // Truncate a partial file left longer than the known source.
      await output.truncate(offset);
      await output.setPosition(offset);
      progress(TransferProgress(offset, expectedBytes));
      while (offset < expectedBytes) {
        token.throwIfCancelled();
        final chunkBytes = min(256 * 1024, expectedBytes - offset);
        await token.checkpoint(bytes: chunkBytes);
        final chunk = await input.read(chunkBytes);
        if (chunk.isEmpty) {
          throw const ProviderFailure(
            'The source file changed or became unavailable.',
          );
        }
        await output.writeFrom(chunk);
        offset += chunk.length;
        progress(TransferProgress(offset, expectedBytes));
      }
      await output.flush();
    } finally {
      await input.close();
      await output.close();
    }
    token.throwIfCancelled();
    if (await source.length() != expectedBytes ||
        await sha256File(partial, cancellation: token) != expectedHash) {
      // A corrupt partial must not be resumed forever.
      await _removeIfExists(partial);
      await _removeIfExists(resumeMetadata);
      throw const ProviderFailure(
        'The file did not pass integrity verification. Retry the transfer.',
      );
    }
  }

  Future<void> _publishSidecar(File file, RemoteFile record) async {
    final sidecar = File('${file.path}.studio.json');
    await _rejectSymlink(sidecar.path);
    final pending = File('${sidecar.path}.studio-${newTransferId()}.tmp');
    await pending.writeAsString(jsonEncode(record.toJson()), flush: true);
    await pending.rename(sidecar.path);
  }
}

Future<void> _rejectSymlink(String path) async {
  if (await FileSystemEntity.type(path, followLinks: false) ==
      FileSystemEntityType.link) {
    throw const ProviderFailure('A transfer path contains a symbolic link.');
  }
}

Future<void> _safeLocalParent(Directory directory) async {
  final absolute = p.absolute(directory.path);
  var current = p.rootPrefix(absolute);
  for (final part in p.split(absolute).skip(1)) {
    current = p.join(current, part);
    await _rejectSymlink(current);
    await Directory(current).create();
  }
}

Future<void> _removeIfExists(File file) async {
  if (await file.exists()) await file.delete();
}
