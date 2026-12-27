import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:crypto/crypto.dart';

/// Only generated highlight batches carry this content-addressed key.
bool verifiedHighlightBatch({
  required String path,
  required String key,
  required Map<String, Object?> metadata,
  required String digest,
  required int bytes,
}) {
  final batch = metadata['studioClips'];
  if (metadata['schemaVersion'] != 1 ||
      metadata['kind'] != 'sharedFile' ||
      metadata['displayName'] != 'Highlights.json' ||
      batch is! Map ||
      batch['version'] != 1 ||
      batch['marks'] is! List ||
      key != 'shared-files/$digest/Highlights.json' ||
      !path.replaceAll('\\', '/').endsWith('/$digest/Highlights.json'))
    return false;
  final encoded = utf8.encode(jsonEncode(batch));
  return encoded.length == bytes &&
      sha256.convert(encoded).toString() == digest;
}

final class ProviderCapabilities {
  const ProviderCapabilities({
    required this.resumable,
    required this.independentIntegrityVerification,
    this.maximumFileBytes,
  });
  final bool resumable;
  final bool independentIntegrityVerification;
  final int? maximumFileBytes;
}

final class RemoteFile {
  const RemoteFile({
    required this.providerId,
    required this.key,
    required this.bytes,
    required this.sha256,
    required this.createdUtc,
    this.metadata = const {},
  });
  final String providerId;
  final String key;
  final int bytes;
  final String sha256;
  final DateTime createdUtc;
  final Map<String, Object?> metadata;

  Map<String, Object?> toJson() => {
    'schemaVersion': 1,
    'providerId': providerId,
    'key': key,
    'bytes': bytes,
    'sha256': sha256,
    'createdUtc': createdUtc.toUtc().toIso8601String(),
    'metadata': metadata,
  };

  factory RemoteFile.fromJson(Map<String, Object?> json) {
    if (json['schemaVersion'] != 1 ||
        json['bytes'] is! int ||
        (json['bytes'] as int) < 0 ||
        json['sha256'] is! String ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(json['sha256'] as String)) {
      throw const FormatException('Unsupported or invalid file metadata');
    }
    return RemoteFile(
      providerId: json['providerId'] as String,
      key: json['key'] as String,
      bytes: json['bytes'] as int,
      sha256: json['sha256'] as String,
      createdUtc: DateTime.parse(json['createdUtc'] as String).toUtc(),
      metadata: Map<String, Object?>.from(json['metadata'] as Map),
    );
  }
}

final class TransferProgress {
  const TransferProgress(this.transferredBytes, this.totalBytes);
  final int transferredBytes;
  final int totalBytes;
}

typedef ProgressCallback = void Function(TransferProgress progress);

final class TransferCancellation implements Exception {
  const TransferCancellation();
  @override
  String toString() => 'Transfer interrupted';
}

final class CancellationToken {
  CancellationToken({
    Future<void> Function(int bytes)? beforeBytes,
    int? Function()? bytesPerSecond,
  }) : _beforeBytes = beforeBytes,
       _bytesPerSecond = bytesPerSecond;
  final Future<void> Function(int bytes)? _beforeBytes;
  final int? Function()? _bytesPerSecond;
  final Completer<void> _cancelledSignal = Completer<void>();
  bool _cancelled = false;
  bool get isCancelled => _cancelled;
  Future<void> get whenCancelled => _cancelledSignal.future;

  /// Native providers use this to pace their own asynchronous chunk loop.
  int? get bytesPerSecond => _bytesPerSecond?.call();

  /// A byte hook with no rate supplier may impose its own budget. A supplier
  /// explicitly returning null means no byte cap for the current attempt.
  bool get requiresByteCheckpoints =>
      bytesPerSecond != null ||
      (_beforeBytes != null && _bytesPerSecond == null);
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _cancelledSignal.complete();
  }

  void throwIfCancelled() {
    if (_cancelled) throw const TransferCancellation();
  }

  Future<void> checkpoint({int bytes = 0}) async {
    throwIfCancelled();
    await _beforeBytes?.call(bytes);
    throwIfCancelled();
  }
}

/// Contains a user-safe summary, never credentials or raw provider responses.
final class ProviderFailure implements Exception {
  const ProviderFailure(
    this.message, {
    this.retryable = false,
    this.retryAfter,
    this.networkUnavailable = false,
    this.requiresAuthentication = false,
    this.storageFull = false,
    this.invalidListingEntry = false,
  });
  final String message;
  final bool retryable;
  final Duration? retryAfter;
  final bool networkUnavailable;

  /// A user/account event is needed, not a timed network retry. The queue
  /// preserves this wait without consuming its transient-failure attempt budget.
  final bool requiresAuthentication;
  final bool storageFull;

  /// A single malformed post, independent of listing completeness or access.
  final bool invalidListingEntry;
  @override
  String toString() => message;
}

abstract interface class StorageProvider {
  String get id;
  ProviderCapabilities get capabilities;

  /// Local folder providers require no account; remote providers implement their
  /// own explicit authentication flow outside this interface.
  Future<void> checkAvailable();
  Future<RemoteFile?> metadata(String key);
  Stream<RemoteFile> list({String prefix = ''});
  Future<RemoteFile> upload({
    required String sourcePath,
    required String key,
    required CancellationToken cancellation,
    required ProgressCallback onProgress,
    Map<String, Object?> metadata = const {},
  });
  Future<RemoteFile> download({
    required String key,
    required String destinationPath,
    required CancellationToken cancellation,
    required ProgressCallback onProgress,
  });
}

/// Opt-in for resuming a moved local source only from immutable prior content
/// evidence. A path projection alone is not renewed publication authorization.
abstract interface class RelocatedUploadProvider {
  Future<RemoteFile> uploadRelocated({
    required String sourcePath,
    required String key,
    required CancellationToken cancellation,
    required ProgressCallback onProgress,
    Map<String, Object?> metadata = const {},
  });
}

Future<String> sha256File(File file, {CancellationToken? cancellation}) async {
  cancellation?.throwIfCancelled();
  if (await file.length() >= 2 * 1024 * 1024) {
    final result = await _backgroundDigest(file.path, cancellation);
    cancellation?.throwIfCancelled();
    return result;
  }
  final digest = await sha256
      .bind(
        file.openRead().map((chunk) {
          cancellation?.throwIfCancelled();
          return chunk;
        }),
      )
      .first;
  cancellation?.throwIfCancelled();
  return digest.toString();
}

String newTransferId() {
  // Randomness uses the OS secure generator; no timestamp-based identity.
  return base64Url.encode(secureRandomBytes(24)).replaceAll('=', '');
}

List<int> secureRandomBytes(int length) {
  return List<int>.generate(length, (_) => _random.nextInt(256));
}

final Random _random = Random.secure();

Future<void> _digestWorker((String, SendPort) input) async {
  final (path, reply) = input;
  try {
    reply.send((await sha256.bind(File(path).openRead()).first).toString());
  } on FileSystemException catch (e) {
    reply.send(e);
  }
}

Future<String> _backgroundDigest(String path, CancellationToken? token) async {
  final replies = ReceivePort();
  Isolate? worker;
  try {
    worker = await Isolate.spawn(
      _digestWorker,
      (path, replies.sendPort),
      onExit: replies.sendPort,
      onError: replies.sendPort,
    );
    final value = await Future.any<Object?>([
      replies.first,
      if (token != null) token.whenCancelled,
    ]);
    token?.throwIfCancelled();
    if (value is String) return value;
    if (value is FileSystemException) throw value;
    throw const FileSystemException('Could not check the saved file.');
  } finally {
    worker?.kill(priority: Isolate.immediate);
    replies.close();
  }
}
