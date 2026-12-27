import 'dart:convert';
import 'dart:io';

import 'package:sqlite3/sqlite3.dart';
import 'package:path/path.dart' as p;

import 'provider.dart';

part 'recoverable_transfer_database.dart';

enum TransferDirection { upload, download }

enum TransferStatus {
  waiting,
  preparing,
  uploading,
  downloading,
  paused,
  waitingForNetwork,
  waitingForProvider,
  verifying,
  completed,
  failed,
  cancelled,
}

final class TransferJob {
  const TransferJob({
    required this.id,
    required this.providerId,
    required this.direction,
    required this.localPath,
    this.storedLocalPath,
    required this.remoteKey,
    required this.status,
    required this.transferredBytes,
    required this.totalBytes,
    required this.bytesPerSecond,
    required this.attempts,
    required this.createdUtc,
    required this.updatedUtc,
    required this.nextAttemptUtc,
    required this.metadata,
    this.error,
    this.remoteFile,
  });
  final String id;
  final String providerId;
  final TransferDirection direction;
  final String localPath;

  /// Read-only origin of the path projection; never serialized into metadata.
  final String? storedLocalPath;
  final String remoteKey;
  final TransferStatus status;
  final int transferredBytes;
  final int? totalBytes;
  final double bytesPerSecond;
  final int attempts;
  final DateTime createdUtc;
  final DateTime updatedUtc;
  final DateTime? nextAttemptUtc;
  final Map<String, Object?> metadata;
  final String? error;
  final RemoteFile? remoteFile;
  Duration? get estimatedRemaining =>
      totalBytes != null && bytesPerSecond > 0 && transferredBytes < totalBytes!
      ? Duration(
          milliseconds:
              ((totalBytes! - transferredBytes) / bytesPerSecond * 1000)
                  .round(),
        )
      : null;
  bool get terminal =>
      status == TransferStatus.completed ||
      status == TransferStatus.failed ||
      status == TransferStatus.cancelled;
}

/// An OS file lock enforces one owner per disk database. A crash releases the
/// lock; call recoverInterrupted once on the new queue to recover jobs.
/// Each literal :memory: database is independent and has no filesystem owner.
final class TransferDatabase {
  TransferDatabase._(this._database, this._ownerLock, this._ownerPath);
  static final Set<String> _owners = {};
  factory TransferDatabase.open(String path) {
    if (path == ':memory:') return _openOwned(path, null, null);
    final (ownerLock, ownerPath) = _acquireOwner(path);
    try {
      return _openOwned(ownerPath, ownerLock, ownerPath);
    } catch (_) {
      _releaseOwner(ownerLock, ownerPath);
      rethrow;
    }
  }

  static (RandomAccessFile, String) _acquireOwner(String path) {
    final file = File(p.absolute(path));
    final ownerPath = file.existsSync()
        ? file.resolveSymbolicLinksSync()
        : p.join(file.parent.resolveSymbolicLinksSync(), p.basename(path));
    if (!_owners.add(ownerPath)) {
      throw StateError(
        'The transfer queue is already open in this application instance.',
      );
    }
    RandomAccessFile ownerLock;
    try {
      final marker = File('$ownerPath.owner.lock');
      final markerType = FileSystemEntity.typeSync(
        marker.path,
        followLinks: false,
      );
      if (markerType != FileSystemEntityType.file &&
          markerType != FileSystemEntityType.notFound) {
        throw FileSystemException(
          'Transfer ownership marker must be an ordinary file.',
          marker.path,
        );
      }
      ownerLock = marker.openSync(mode: FileMode.append);
    } catch (_) {
      _owners.remove(ownerPath);
      rethrow;
    }
    try {
      ownerLock.lockSync(FileLock.exclusive);
    } on FileSystemException {
      ownerLock.closeSync();
      _owners.remove(ownerPath);
      throw StateError(
        'The transfer queue is already open in another application instance.',
      );
    }
    return (ownerLock, ownerPath);
  }

  static TransferDatabase _openOwned(
    String path,
    RandomAccessFile? ownerLock,
    String? ownerPath,
  ) {
    Database? database;
    try {
      database = sqlite3.open(path);
      final version =
          database.select('PRAGMA user_version').first.values.first as int;
      if (version > 1)
        throw StateError('Transfer database belongs to a newer application.');
      database.execute('PRAGMA foreign_keys = ON');
      database.execute('PRAGMA journal_mode = WAL');
      database.execute('PRAGMA synchronous = FULL');
      database.execute('PRAGMA busy_timeout = 5000');
      if (version == 0) {
        database.execute('BEGIN IMMEDIATE');
        try {
          database.execute('''CREATE TABLE transfer_jobs (
            id TEXT PRIMARY KEY, provider_id TEXT NOT NULL,
            direction TEXT NOT NULL CHECK(direction IN ('upload','download')),
            local_path TEXT NOT NULL, remote_key TEXT NOT NULL,
            status TEXT NOT NULL, transferred_bytes INTEGER NOT NULL DEFAULT 0,
            total_bytes INTEGER, bytes_per_second REAL NOT NULL DEFAULT 0,
            attempts INTEGER NOT NULL DEFAULT 0,
            created_utc TEXT NOT NULL, updated_utc TEXT NOT NULL,
            next_attempt_utc TEXT, error TEXT, metadata_json TEXT NOT NULL,
            remote_file_json TEXT,
            CHECK(transferred_bytes >= 0), CHECK(total_bytes IS NULL OR total_bytes >= 0)
          )''');
          database.execute(
            'CREATE INDEX transfers_pending ON transfer_jobs(status, next_attempt_utc, created_utc)',
          );
          database.execute('PRAGMA user_version = 1');
          database.execute('COMMIT');
        } catch (_) {
          database.execute('ROLLBACK');
          rethrow;
        }
      }
      return TransferDatabase._(database, ownerLock, ownerPath);
    } catch (_) {
      database?.close();
      rethrow;
    }
  }

  static void _releaseOwner(RandomAccessFile? ownerLock, String? ownerPath) {
    try {
      ownerLock?.closeSync();
    } finally {
      if (ownerPath != null) _owners.remove(ownerPath);
    }
  }

  final Database _database;
  String Function(String)? _localPathResolver;

  /// Configure before starting a queue; durable metadata/identity stays untouched.
  void useLocalPathResolver(String Function(String) resolver) {
    if (_localPathResolver != null)
      throw StateError('Local path resolver already configured.');
    _localPathResolver = resolver;
  }

  final RandomAccessFile? _ownerLock;
  final String? _ownerPath;
  bool _closed = false;
  void close() {
    if (_closed) return;
    _closed = true;
    try {
      _database.close();
    } finally {
      _releaseOwner(_ownerLock, _ownerPath);
    }
  }

  TransferJob enqueue({
    required String providerId,
    required TransferDirection direction,
    required String localPath,
    required String remoteKey,
    String? id,
    Map<String, Object?> metadata = const {},
  }) {
    final jobId = id ?? newTransferId();
    final existing = get(jobId);
    if (existing != null) {
      if (existing.providerId != providerId ||
          existing.direction != direction ||
          existing.localPath != localPath ||
          existing.remoteKey != remoteKey) {
        throw ArgumentError(
          'Transfer identity is already used for another file.',
        );
      }
      return existing;
    }
    final now = DateTime.now().toUtc().toIso8601String();
    _database.execute(
      '''INSERT INTO transfer_jobs
      (id,provider_id,direction,local_path,remote_key,status,created_utc,updated_utc,metadata_json)
      VALUES (?,?,?,?,?,'waiting',?,?,?)''',
      [
        jobId,
        providerId,
        direction.name,
        localPath,
        remoteKey,
        now,
        now,
        jsonEncode(metadata),
      ],
    );
    return get(jobId)!;
  }

  TransferJob? get(String id) {
    final rows = _database.select('SELECT * FROM transfer_jobs WHERE id = ?', [
      id,
    ]);
    return rows.isEmpty ? null : _read(rows.first);
  }

  // Windows can give a batch the same clock tick. Preserve insertion order
  // for ties, and compare ISO fractions without the trailing Z (3 or 6 digits).
  static const _order = "rtrim(created_utc,'Z'),rowid";

  List<TransferJob> list() => _database
      .select('SELECT * FROM transfer_jobs ORDER BY $_order')
      .map(_read)
      .toList(growable: false);

  int get pendingCount =>
      _database
              .select(
                "SELECT count(*) AS total FROM transfer_jobs WHERE status NOT IN ('completed','failed','cancelled')",
              )
              .first['total']
          as int;

  List<TransferJob> pendingJobs({int limit = 512}) {
    if (limit < 1 || limit > 100000) throw ArgumentError.value(limit, 'limit');
    return _database
        .select(
          "SELECT * FROM transfer_jobs WHERE status NOT IN ('completed','failed','cancelled') ORDER BY $_order LIMIT ?",
          [limit],
        )
        .map(_read)
        .toList(growable: false);
  }

  void recoverInterrupted() => _database.execute(
    '''UPDATE transfer_jobs
    SET status='waiting',bytes_per_second=0,updated_utc=?
    WHERE status IN ('preparing','uploading','downloading','verifying')''',
    [DateTime.now().toUtc().toIso8601String()],
  );

  void setStatus(
    String id,
    TransferStatus status, {
    String? error,
    DateTime? nextAttemptUtc,
    bool incrementAttempt = false,
    RemoteFile? remote,
  }) {
    _database.execute(
      '''UPDATE transfer_jobs SET status=?,error=?,
      next_attempt_utc=?,updated_utc=?,bytes_per_second=0,
      attempts=attempts+?,remote_file_json=COALESCE(?,remote_file_json) WHERE id=?''',
      [
        status.name,
        error,
        nextAttemptUtc?.toUtc().toIso8601String(),
        DateTime.now().toUtc().toIso8601String(),
        incrementAttempt ? 1 : 0,
        remote == null ? null : jsonEncode(remote.toJson()),
        id,
      ],
    );
  }

  /// Null retry time distinguishes an event-driven account wait from ordinary
  /// timed provider backoff. Existing columns keep this atomic and crash-safe.
  void waitForAuthentication(String id, {required String error}) {
    _database.execute(
      '''UPDATE transfer_jobs SET status='waitingForProvider',
      next_attempt_utc=NULL,attempts=0,bytes_per_second=0,error=?,updated_utc=?
      WHERE id=?''',
      [error, DateTime.now().toUtc().toIso8601String(), id],
    );
  }

  /// Never revives paused/cancelled/failed/completed jobs or shortens a normal
  /// provider rate-limit/backoff deadline.
  void providerAvailable(String providerId) {
    _database.execute(
      '''UPDATE transfer_jobs SET status='waiting',error=NULL,
      bytes_per_second=0,updated_utc=?
      WHERE provider_id=? AND status='waitingForProvider' AND next_attempt_utc IS NULL''',
      [DateTime.now().toUtc().toIso8601String(), providerId],
    );
  }

  void setProgress(String id, TransferProgress progress, double speed) {
    if (progress.transferredBytes < 0 ||
        progress.totalBytes < 0 ||
        progress.transferredBytes > progress.totalBytes ||
        !speed.isFinite ||
        speed < 0) {
      throw ArgumentError('Invalid transfer progress');
    }
    _database.execute(
      '''UPDATE transfer_jobs SET transferred_bytes=?,
      total_bytes=?,bytes_per_second=?,updated_utc=? WHERE id=?
      AND status IN ('uploading','downloading','verifying')''',
      [
        progress.transferredBytes,
        progress.totalBytes,
        speed,
        DateTime.now().toUtc().toIso8601String(),
        id,
      ],
    );
  }

  TransferJob _read(Row row) => TransferJob(
    id: row['id'] as String,
    storedLocalPath: row['local_path'] as String,
    providerId: row['provider_id'] as String,
    direction: TransferDirection.values.byName(row['direction'] as String),
    localPath:
        _localPathResolver?.call(row['local_path'] as String) ??
        row['local_path'] as String,
    remoteKey: row['remote_key'] as String,
    status: TransferStatus.values.byName(row['status'] as String),
    transferredBytes: row['transferred_bytes'] as int,
    totalBytes: row['total_bytes'] as int?,
    bytesPerSecond: (row['bytes_per_second'] as num).toDouble(),
    attempts: row['attempts'] as int,
    createdUtc: DateTime.parse(row['created_utc'] as String),
    updatedUtc: DateTime.parse(row['updated_utc'] as String),
    nextAttemptUtc: row['next_attempt_utc'] == null
        ? null
        : DateTime.parse(row['next_attempt_utc'] as String),
    error: row['error'] as String?,
    metadata: Map<String, Object?>.from(
      jsonDecode(row['metadata_json'] as String) as Map,
    ),
    remoteFile: row['remote_file_json'] == null
        ? null
        : RemoteFile.fromJson(
            Map<String, Object?>.from(
              jsonDecode(row['remote_file_json'] as String) as Map,
            ),
          ),
  );
}
