part of 'transfer_database.dart';

final class RecoverableTransferDatabaseResult {
  const RecoverableTransferDatabaseResult({
    required this.database,
    this.recoveryBackupPath,
    this.recovered = false,
  });
  final TransferDatabase database;

  /// A permanent corruption quarantine, or a retained healthy safety snapshot
  /// whose cleanup failed. Contains queue metadata only, never recording media.
  final String? recoveryBackupPath;

  /// A fresh queue was opened. This does not claim that old jobs were recovered.
  final bool recovered;
}

/// Recover only SQLite-confirmed CORRUPT(11)/NOTADB(26) startup failures. The same
/// exclusive ownership lock used by ordinary queue opens is held before copying
/// or moving anything, through quarantine, and for the resulting DB's lifetime.
/// Busy/locked, permissions/I/O, invalid application metadata and future schemas
/// propagate without resetting the queue. No recording or provider file is read,
/// removed or uploaded by this helper.
Future<RecoverableTransferDatabaseResult> openRecoverableTransferDatabase(
  String path,
) async {
  if (path.isEmpty || path.contains('\u0000'))
    throw ArgumentError('Choose a local transfer database path.');
  if (path == ':memory:')
    return RecoverableTransferDatabaseResult(
      database: TransferDatabase.open(path),
    );
  final normalized = p.normalize(p.absolute(path));
  final initialType = FileSystemEntity.typeSync(normalized, followLinks: false);
  if (initialType != FileSystemEntityType.file &&
      initialType != FileSystemEntityType.notFound) {
    throw FileSystemException(
      'Transfer recovery requires an ordinary database file.',
      normalized,
    );
  }
  final (ownerLock, ownerPath) = TransferDatabase._acquireOwner(normalized);
  var retainedByDatabase = false;
  var corruptionDetected = false;
  Directory? snapshot;
  try {
    final originals = [
      ownerPath,
      '$ownerPath-wal',
      '$ownerPath-shm',
      '$ownerPath-journal',
    ];
    for (final original in originals) {
      final kind = FileSystemEntity.typeSync(original, followLinks: false);
      if (kind != FileSystemEntityType.file &&
          kind != FileSystemEntityType.notFound) {
        throw FileSystemException(
          'Transfer database sidecars must be ordinary files.',
          original,
        );
      }
    }
    if (FileSystemEntity.typeSync(ownerPath, followLinks: false) ==
        FileSystemEntityType.notFound) {
      if (originals
          .skip(1)
          .any(
            (file) =>
                FileSystemEntity.typeSync(file, followLinks: false) !=
                FileSystemEntityType.notFound,
          )) {
        throw StateError(
          'The transfer database is missing but recovery journals remain. Preserve them for recovery before creating a replacement.',
        );
      }
      final opened = TransferDatabase._openOwned(
        ownerPath,
        ownerLock,
        ownerPath,
      );
      retainedByDatabase = true;
      return RecoverableTransferDatabaseResult(database: opened);
    }
    final uuid = _transferRecoveryUuid();
    snapshot = await Directory(
      p.join(p.dirname(ownerPath), '.${p.basename(ownerPath)}.startup-$uuid'),
    ).create();
    final beforeOpen = await Directory(
      p.join(snapshot.path, 'before-open'),
    ).create();
    for (final original in originals) {
      if (FileSystemEntity.typeSync(original, followLinks: false) ==
          FileSystemEntityType.notFound)
        continue;
      final before = await File(original).stat();
      final copy = await File(
        original,
      ).copy(p.join(beforeOpen.path, p.basename(original)));
      final after = await File(original).stat();
      if (before.size != after.size ||
          before.modified != after.modified ||
          before.changed != after.changed ||
          await copy.length() != before.size) {
        throw StateError(
          'Transfer metadata changed during startup. Close other application instances and retry.',
        );
      }
    }
    TransferDatabase opened;
    try {
      opened = TransferDatabase._openOwned(ownerPath, ownerLock, ownerPath);
    } on SqliteException catch (error) {
      if (error.resultCode != 11 && error.resultCode != 26) rethrow;
      corruptionDetected = true;
      final quarantine = Directory(
        p.join(p.dirname(ownerPath), '${p.basename(ownerPath)}.corrupt-$uuid'),
      );
      snapshot = await snapshot.rename(quarantine.path);
      final afterFailure = await Directory(
        p.join(snapshot.path, 'after-failed-open'),
      ).create();
      final moved = <({String source, String target})>[];
      try {
        for (final original in originals) {
          final kind = FileSystemEntity.typeSync(original, followLinks: false);
          if (kind == FileSystemEntityType.notFound) continue;
          if (kind != FileSystemEntityType.file)
            throw FileSystemException(
              'Transfer metadata changed during quarantine.',
              original,
            );
          final target = p.join(afterFailure.path, p.basename(original));
          await File(original).rename(target);
          moved.add((source: original, target: target));
        }
      } catch (_) {
        // Never overwrite newly created files while undoing a partial move.
        // Both pre-open copies and any remaining post-failure files survive.
        for (final entry in moved.reversed) {
          if (FileSystemEntity.typeSync(entry.source, followLinks: false) ==
                  FileSystemEntityType.notFound &&
              FileSystemEntity.typeSync(entry.target, followLinks: false) ==
                  FileSystemEntityType.file) {
            try {
              await File(entry.target).rename(entry.source);
            } on FileSystemException {
              /* Retained safety copies remain available. */
            }
          }
        }
        rethrow;
      }
      await File(p.join(snapshot.path, 'Recovery.json')).writeAsString(
        jsonEncode({
          'schemaVersion': 1,
          'sqliteResultCode': error.resultCode,
          'createdUtc': DateTime.now().toUtc().toIso8601String(),
          'databaseFilename': p.basename(ownerPath),
          'beforeOpen': 'before-open',
          'afterFailure': 'after-failed-open',
          'jobReconstructionRequired': true,
        }),
        flush: true,
      );
      opened = TransferDatabase._openOwned(ownerPath, ownerLock, ownerPath);
      retainedByDatabase = true;
      return RecoverableTransferDatabaseResult(
        database: opened,
        recovered: true,
        recoveryBackupPath: snapshot.path,
      );
    }
    retainedByDatabase = true;
    String? retained;
    try {
      await snapshot.delete(recursive: true);
    } on FileSystemException {
      retained = snapshot.path;
    }
    snapshot = null;
    return RecoverableTransferDatabaseResult(
      database: opened,
      recoveryBackupPath: retained,
    );
  } catch (_) {
    final temporary = snapshot;
    if (!corruptionDetected &&
        temporary != null &&
        p.basename(temporary.path).contains('.startup-')) {
      try {
        await temporary.delete(recursive: true);
      } on FileSystemException {
        /* Keep the safety copy if cleanup cannot finish. */
      }
    }
    rethrow;
  } finally {
    if (!retainedByDatabase)
      TransferDatabase._releaseOwner(ownerLock, ownerPath);
  }
}

String _transferRecoveryUuid() {
  final bytes = secureRandomBytes(16);
  bytes[6] = (bytes[6] & 15) | 64;
  bytes[8] = (bytes[8] & 63) | 128;
  final hex = bytes
      .map((value) => value.toRadixString(16).padLeft(2, '0'))
      .join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}
