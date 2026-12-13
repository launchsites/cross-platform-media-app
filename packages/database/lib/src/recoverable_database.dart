part of '../studio_database.dart';

final class RecoverableDatabaseResult {
  const RecoverableDatabaseResult({
    required this.database,
    this.recoveryBackupPath,
    this.recovered = false,
  });
  final StudioDatabase database;

  /// Quarantine directory, or a retained safety snapshot if temporary cleanup
  /// failed after a healthy open. Contains no user media and is never deleted by
  /// this helper after corruption has been detected.
  final String? recoveryBackupPath;

  /// A fresh metadata database was opened after SQLite confirmed corruption.
  /// This does not claim that recording metadata has already been reconstructed.
  final bool recovered;
}

/// Open persistent metadata without sacrificing the original on a corrupt
/// database. Only SQLite CORRUPT(11)/NOTADB(26) errors authorize replacement.
/// Busy/locked, permission/I/O, malformed application metadata and future-schema
/// errors propagate with all original files still at their existing paths.
///
/// Pre-open copies preserve DB/WAL/SHM/rollback journal bytes before SQLite may
/// checkpoint or remove sidecars during a failed connection's close. Healthy
/// snapshots are temporary and removed; quarantined originals are never deleted.
/// The app must still enforce one active metadata owner across its whole session.
Future<RecoverableDatabaseResult> openRecoverableDatabase(String path) async {
  if (path == ':memory:')
    return RecoverableDatabaseResult(database: StudioDatabase.open(path));
  if (path.isEmpty || path.contains('\u0000'))
    throw ArgumentError('Choose a local metadata database path.');
  final normalized = p.normalize(p.absolute(path));
  final kind = FileSystemEntity.typeSync(normalized, followLinks: false);
  if (kind == FileSystemEntityType.notFound)
    return RecoverableDatabaseResult(database: StudioDatabase.open(normalized));
  if (kind != FileSystemEntityType.file)
    throw FileSystemException(
      'Metadata recovery requires an ordinary database file.',
      normalized,
    );
  final parent = Directory(p.dirname(normalized));
  final owner = await File(
    '$normalized.startup.lock',
  ).open(mode: FileMode.append);
  Directory? snapshot;
  var corruptionDetected = false;
  try {
    await owner.lock(FileLock.exclusive);
    final originals = <String>[
      normalized,
      '$normalized-wal',
      '$normalized-shm',
      '$normalized-journal',
    ];
    for (final original in originals) {
      final type = FileSystemEntity.typeSync(original, followLinks: false);
      if (type != FileSystemEntityType.notFound &&
          type != FileSystemEntityType.file)
        throw FileSystemException(
          'Metadata sidecars must be ordinary files.',
          original,
        );
    }
    final uuid = StudioDatabase._newUuid();
    snapshot = await Directory(
      p.join(parent.path, '.${p.basename(normalized)}.startup-$uuid'),
    ).create();
    final snapshots = await Directory(
      p.join(snapshot.path, 'before-open'),
    ).create();
    for (final original in originals) {
      if (FileSystemEntity.typeSync(original, followLinks: false) ==
          FileSystemEntityType.notFound)
        continue;
      final before = await File(original).stat();
      final copy = await File(
        original,
      ).copy(p.join(snapshots.path, p.basename(original)));
      final after = await File(original).stat();
      if (before.size != after.size ||
          before.modified != after.modified ||
          before.changed != after.changed ||
          await copy.length() != before.size) {
        throw StateError(
          'Metadata changed while opening. Close other application instances and try again.',
        );
      }
    }
    StudioDatabase opened;
    try {
      opened = StudioDatabase.open(normalized);
    } on SqliteException catch (error) {
      if (error.resultCode != 11 && error.resultCode != 26) rethrow;
      corruptionDetected = true;
      // StudioDatabase.open closes its failed connection before rethrowing.
      // Preserve the exact post-close files too, alongside the pre-open copies.
      final quarantine = Directory(
        p.join(parent.path, '${p.basename(normalized)}.corrupt-$uuid'),
      );
      snapshot = await snapshot.rename(quarantine.path);
      final afterFailure = await Directory(
        p.join(snapshot.path, 'after-failed-open'),
      ).create();
      final moved = <({String source, String target})>[];
      try {
        for (final original in originals) {
          final type = FileSystemEntity.typeSync(original, followLinks: false);
          if (type == FileSystemEntityType.notFound) continue;
          if (type != FileSystemEntityType.file)
            throw FileSystemException(
              'Metadata changed during quarantine.',
              original,
            );
          final target = p.join(afterFailure.path, p.basename(original));
          await File(original).rename(target);
          moved.add((source: original, target: target));
        }
      } catch (_) {
        // A partially moved set is not permission to create a replacement.
        // Best-effort rollback restores only empty original paths and never
        // overwrites a concurrently created file. Preserved copies remain.
        for (final move in moved.reversed) {
          if (FileSystemEntity.typeSync(move.source, followLinks: false) ==
                  FileSystemEntityType.notFound &&
              FileSystemEntity.typeSync(move.target, followLinks: false) ==
                  FileSystemEntityType.file) {
            try {
              await File(move.target).rename(move.source);
            } on FileSystemException {
              /* Both snapshot sets remain recoverable. */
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
          'databaseFilename': p.basename(normalized),
          'preOpenFiles': 'before-open',
          'postFailureFiles': 'after-failed-open',
        }),
        flush: true,
      );
      // Any failure creating the fresh DB propagates; quarantined originals and
      // their pre-open journal copies remain intact for a later manual recovery.
      opened = StudioDatabase.open(normalized);
      return RecoverableDatabaseResult(
        database: opened,
        recoveryBackupPath: snapshot.path,
        recovered: true,
      );
    }
    String? retained;
    try {
      await snapshot.delete(recursive: true);
    } on FileSystemException {
      retained = snapshot.path;
    }
    snapshot = null;
    return RecoverableDatabaseResult(
      database: opened,
      recoveryBackupPath: retained,
    );
  } catch (_) {
    // Only remove our own transient copies on non-corruption errors. Originals
    // and a directory already labelled corrupt are always preserved.
    final temporary = snapshot;
    if (!corruptionDetected &&
        temporary != null &&
        p.basename(temporary.path).contains('.startup-')) {
      try {
        await temporary.delete(recursive: true);
      } on FileSystemException {
        /* Preserve the safety copy if cleanup cannot complete. */
      }
    }
    rethrow;
  } finally {
    await owner.close();
  }
}
