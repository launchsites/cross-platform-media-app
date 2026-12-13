import 'dart:convert';
import 'dart:io';

import 'package:sqlite3/sqlite3.dart';
import 'package:studio_storage/studio_storage.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late String path;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('studio-queue-recovery-');
    path = '${directory.path}/transfers.sqlite';
  });
  tearDown(() async {
    if (await directory.exists()) await directory.delete(recursive: true);
  });
  List<FileSystemEntity> recoveryCopies() => directory
      .listSync()
      .where(
        (file) =>
            file.path.contains('.corrupt-') || file.path.contains('.startup-'),
      )
      .toList();
  void enqueue(TransferDatabase db) => db.enqueue(
    id: 'durable-job',
    providerId: 'chosen-folder',
    direction: TransferDirection.upload,
    localPath: '${directory.path}/original.mp4',
    remoteKey: 'capture/Part001.mp4',
    metadata: {'schemaVersion': 1},
  );

  test(
    'healthy queue preserves jobs and holds ordinary ownership until close',
    () async {
      var db = TransferDatabase.open(path);
      enqueue(db);
      db.setStatus('durable-job', TransferStatus.paused);
      db.close();
      final result = await openRecoverableTransferDatabase(path);
      db = result.database;
      try {
        expect(result.recovered, isFalse);
        expect(result.recoveryBackupPath, isNull);
        expect(db.list().single.status, TransferStatus.paused);
        expect(db.list().single.metadata, {'schemaVersion': 1});
        expect(recoveryCopies(), isEmpty);
        expect(() => TransferDatabase.open(path), throwsStateError);
        await expectLater(
          openRecoverableTransferDatabase(path),
          throwsStateError,
        );
        expect(recoveryCopies(), isEmpty);
      } finally {
        db.close();
      }
      final reopened = TransferDatabase.open(path);
      expect(reopened.list().single.id, 'durable-job');
      reopened.close();
    },
  );

  test(
    'NOTADB preserves exact pre-open journals and never touches media',
    () async {
      final originals = <String, List<int>>{
        'transfers.sqlite': utf8.encode('original broken SQLite metadata'),
        'transfers.sqlite-wal': [4, 8, 15, 16, 23, 42],
        'transfers.sqlite-shm': [99, 11, 7],
        'transfers.sqlite-journal': [2, 3, 5, 7, 11],
      };
      for (final entry in originals.entries) {
        await File('${directory.path}/${entry.key}').writeAsBytes(entry.value);
      }
      final media = await File(
        '${directory.path}/original.mp4',
      ).writeAsBytes([9, 7, 5, 3]);
      final result = await openRecoverableTransferDatabase(path);
      try {
        expect(result.recovered, isTrue);
        final backup = result.recoveryBackupPath!;
        expect(backup, matches(RegExp(r'\.corrupt-[0-9a-f-]{36}$')));
        expect(recoveryCopies(), hasLength(1));
        for (final entry in originals.entries) {
          expect(
            await File('$backup/before-open/${entry.key}').readAsBytes(),
            entry.value,
          );
        }
        expect(
          await File(
            '$backup/after-failed-open/transfers.sqlite',
          ).readAsBytes(),
          originals['transfers.sqlite'],
        );
        final report =
            jsonDecode(await File('$backup/Recovery.json').readAsString())
                as Map;
        expect(report['sqliteResultCode'], 26);
        expect(report['jobReconstructionRequired'], isTrue);
        expect(result.database.list(), isEmpty);
        enqueue(result.database);
        expect(result.database.list().single.id, 'durable-job');
        expect(() => TransferDatabase.open(path), throwsStateError);
        expect(await media.readAsBytes(), [9, 7, 5, 3]);
      } finally {
        result.database.close();
      }
    },
  );

  test(
    'damaged SQLite btree produces CORRUPT and retains original bytes',
    () async {
      final db = TransferDatabase.open(path);
      enqueue(db);
      db.close();
      final damaged = await File(path).readAsBytes();
      damaged[100] = 0; // Page one's btree type must be 0x05 or 0x0d.
      await File(path).writeAsBytes(damaged, flush: true);
      final result = await openRecoverableTransferDatabase(path);
      try {
        expect(result.recovered, isTrue);
        final backup = result.recoveryBackupPath!;
        expect(
          await File('$backup/before-open/transfers.sqlite').readAsBytes(),
          damaged,
        );
        final report =
            jsonDecode(await File('$backup/Recovery.json').readAsString())
                as Map;
        expect(report['sqliteResultCode'], 11);
        expect(result.database.list(), isEmpty);
      } finally {
        result.database.close();
      }
    },
  );

  test('new queue and memory queue need no quarantine', () async {
    final result = await openRecoverableTransferDatabase(path);
    try {
      expect(result.recovered, isFalse);
      expect(result.recoveryBackupPath, isNull);
      enqueue(result.database);
      expect(result.database.list(), hasLength(1));
    } finally {
      result.database.close();
    }
    final memory = await openRecoverableTransferDatabase(':memory:');
    try {
      expect(memory.recovered, isFalse);
      expect(memory.database.list(), isEmpty);
    } finally {
      memory.database.close();
    }
    expect(recoveryCopies(), isEmpty);
  });

  test('future schema fails before mutation and releases owner lock', () async {
    final raw = sqlite3.open(path);
    raw.execute('PRAGMA user_version=99');
    raw.close();
    final original = await File(path).readAsBytes();
    await expectLater(openRecoverableTransferDatabase(path), throwsStateError);
    expect(await File(path).readAsBytes(), original);
    expect(recoveryCopies(), isEmpty);
    // A failure must release the process owner registry as well as the OS lock.
    final repairedByUser = sqlite3.open(path);
    repairedByUser.execute('PRAGMA user_version=0');
    repairedByUser.close();
    final reopened = TransferDatabase.open(path);
    reopened.close();
  });

  test('SQLite busy never authorizes resetting metadata', () async {
    final db = TransferDatabase.open(path);
    enqueue(db);
    db.close();
    final held = sqlite3.open(path);
    held.execute('PRAGMA journal_mode=DELETE');
    held.execute('BEGIN EXCLUSIVE');
    try {
      await expectLater(
        openRecoverableTransferDatabase(path),
        throwsA(
          isA<SqliteException>().having(
            (e) => e.resultCode,
            'primary code',
            anyOf(5, 6),
          ),
        ),
      );
      expect(recoveryCopies(), isEmpty);
    } finally {
      held.execute('ROLLBACK');
      held.close();
    }
    final reopened = TransferDatabase.open(path);
    expect(reopened.list().single.id, 'durable-job');
    reopened.close();
  });

  test(
    'read-only metadata propagates permission failure without replacement',
    () async {
      if (Platform.isWindows) return; // Target ACL tests belong to Windows CI.
      final uid = await Process.run('id', ['-u']);
      if (uid.stdout.toString().trim() == '0') return; // Root bypasses chmod.
      final db = TransferDatabase.open(path);
      enqueue(db);
      db.close();
      final original = await File(path).readAsBytes();
      await Process.run('chmod', ['444', path]);
      await Process.run('chmod', ['555', directory.path]);
      try {
        await expectLater(
          openRecoverableTransferDatabase(path),
          throwsA(anyOf(isA<SqliteException>(), isA<FileSystemException>())),
        );
        expect(await File(path).readAsBytes(), original);
        expect(recoveryCopies(), isEmpty);
      } finally {
        await Process.run('chmod', ['755', directory.path]);
        await Process.run('chmod', ['644', path]);
      }
    },
  );

  test(
    'held process owner rejects recovery before any snapshot or mutation',
    () async {
      final original = utf8.encode('still corrupt but owned elsewhere');
      await File(path).writeAsBytes(original);
      final script = await File('${directory.path}/hold_owner.dart')
          .writeAsString('''
import 'dart:convert';
import 'dart:io';
Future<void> main(List<String> args) async {
  final lock = File(args.single).openSync(mode: FileMode.append);
  lock.lockSync(FileLock.exclusive);
  stdout.writeln('locked');
  await stdin.transform(utf8.decoder).first;
  lock.closeSync();
}
''');
      final executable = Platform.resolvedExecutable;
      final child = await Process.start(executable, [
        script.path,
        '$path.owner.lock',
      ]);
      final errors = child.stderr.transform(utf8.decoder).join();
      try {
        expect(
          await child.stdout
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .first
              .timeout(const Duration(seconds: 15)),
          'locked',
        );
        await expectLater(
          openRecoverableTransferDatabase(path),
          throwsStateError,
        );
        expect(await File(path).readAsBytes(), original);
        expect(recoveryCopies(), isEmpty);
      } finally {
        child.stdin.writeln('release');
        await child.stdin.flush();
        await child.stdin.close();
        expect(
          await child.exitCode.timeout(const Duration(seconds: 15)),
          0,
          reason: await errors,
        );
      }
    },
  );

  test(
    'missing database with remaining journals refuses fresh replacement',
    () async {
      await File('$path-wal').writeAsBytes([1, 2, 3]);
      await expectLater(
        openRecoverableTransferDatabase(path),
        throwsStateError,
      );
      expect(await File(path).exists(), isFalse);
      expect(await File('$path-wal').readAsBytes(), [1, 2, 3]);
      expect(recoveryCopies(), isEmpty);
    },
  );

  test(
    'symbolic database, sidecars and owner markers are never followed',
    () async {
      if (Platform.isWindows)
        return; // Creation requires optional target privilege.
      final target = await File(
        '${directory.path}/private.sqlite',
      ).writeAsBytes([5, 8, 13]);
      await Link(path).create(target.path);
      await expectLater(
        openRecoverableTransferDatabase(path),
        throwsA(isA<FileSystemException>()),
      );
      await Link(path).delete();
      final db = TransferDatabase.open(path);
      db.close();
      await Link('$path-wal').create(target.path);
      await expectLater(
        openRecoverableTransferDatabase(path),
        throwsA(isA<FileSystemException>()),
      );
      await Link('$path-wal').delete();
      await File('$path.owner.lock').delete();
      await Link('$path.owner.lock').create(target.path);
      await expectLater(
        openRecoverableTransferDatabase(path),
        throwsA(isA<FileSystemException>()),
      );
      expect(await target.readAsBytes(), [5, 8, 13]);
      expect(recoveryCopies(), isEmpty);
    },
  );
}
