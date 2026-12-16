import 'dart:convert';
import 'dart:io';

import 'package:sqlite3/sqlite3.dart';
import 'package:studio_database/studio_database.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  late String path;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('studio-db-startup-recovery-');
    path = '${root.path}/metadata.sqlite';
  });
  tearDown(() async {
    if (await root.exists()) await root.delete(recursive: true);
  });
  List<FileSystemEntity> quarantines() =>
      root.listSync().where((file) => file.path.contains('.corrupt-')).toList();
  test(
    'actual corrupt bytes are quarantined intact and a fresh usable database is returned',
    () async {
      final original = utf8.encode(
        'not a SQLite database; preserve every original byte',
      );
      await File(path).writeAsBytes(original);
      final wal = [9, 8, 7, 6];
      final shm = [1, 3, 5, 7];
      await File('$path-wal').writeAsBytes(wal);
      await File('$path-shm').writeAsBytes(shm);
      final result = await openRecoverableDatabase(path);
      try {
        expect(result.recovered, isTrue);
        expect(result.recoveryBackupPath, isNotNull);
        expect(quarantines(), hasLength(1));
        final backup = result.recoveryBackupPath!;
        expect(
          await File('$backup/before-open/metadata.sqlite').readAsBytes(),
          original,
        );
        expect(
          await File('$backup/before-open/metadata.sqlite-wal').readAsBytes(),
          wal,
        );
        expect(
          await File('$backup/before-open/metadata.sqlite-shm').readAsBytes(),
          shm,
        );
        expect(
          await File('$backup/after-failed-open/metadata.sqlite').readAsBytes(),
          original,
        );
        result.database.saveWorkspace(
          WorkspaceRecord(id: 'local', name: 'Recovered local recording'),
        );
        expect(
          result.database.workspaces.single.name,
          'Recovered local recording',
        );
        expect(result.database.schemaVersion, 3);
      } finally {
        result.database.close();
      }
    },
  );
  test(
    'healthy metadata reopens normally without quarantine or retained transient copies',
    () async {
      var db = StudioDatabase.open(path);
      db.saveWorkspace(
        WorkspaceRecord(id: 'personal', name: 'Existing recordings'),
      );
      db.writeSetting('appearance', 'dark');
      db.close();
      final result = await openRecoverableDatabase(path);
      db = result.database;
      try {
        expect(result.recovered, isFalse);
        expect(result.recoveryBackupPath, isNull);
        expect(db.workspaces.single.name, 'Existing recordings');
        expect(db.readSetting('appearance'), 'dark');
        expect(quarantines(), isEmpty);
        expect(
          root.listSync().where((item) => item.path.contains('.startup-')),
          isEmpty,
        );
      } finally {
        db.close();
      }
    },
  );
  test('normal migrations do not count as corruption recovery', () async {
    final raw = sqlite3.open(path);
    raw.execute(
      'CREATE TABLE workspaces(id TEXT PRIMARY KEY,name TEXT NOT NULL,destination_path TEXT,auto_share INTEGER NOT NULL DEFAULT 0,time_zone TEXT NOT NULL)',
    );
    raw.execute(
      'CREATE TABLE settings(key TEXT PRIMARY KEY,value_json TEXT NOT NULL)',
    );
    raw.execute(
      'CREATE TABLE recordings(id TEXT PRIMARY KEY,workspace_id TEXT NOT NULL,creator_name TEXT NOT NULL,source_name TEXT NOT NULL,start_utc TEXT NOT NULL,end_utc TEXT,status TEXT NOT NULL,width INTEGER NOT NULL,height INTEGER NOT NULL,fps REAL NOT NULL)',
    );
    raw.execute(
      'CREATE TABLE segments(id TEXT PRIMARY KEY,recording_id TEXT NOT NULL,sequence INTEGER NOT NULL,path TEXT NOT NULL UNIQUE,start_offset_us INTEGER NOT NULL,end_offset_us INTEGER NOT NULL,size_bytes INTEGER NOT NULL,sha256 TEXT NOT NULL,UNIQUE(recording_id,sequence))',
    );
    raw.execute(
      'CREATE TABLE export_history(id TEXT PRIMARY KEY,created_utc TEXT NOT NULL,destination_path TEXT NOT NULL,manifest_json TEXT NOT NULL)',
    );
    raw.execute(
      "INSERT INTO workspaces VALUES('old','Keep existing',NULL,0,'UTC')",
    );
    raw.execute('PRAGMA user_version=2');
    raw.close();
    final result = await openRecoverableDatabase(path);
    try {
      expect(result.recovered, isFalse);
      expect(result.database.schemaVersion, 3);
      expect(result.database.workspaces.single.name, 'Keep existing');
      expect(quarantines(), isEmpty);
    } finally {
      result.database.close();
    }
  });
  test(
    'future schema is preserved without quarantine or replacement',
    () async {
      final raw = sqlite3.open(path);
      raw.execute('PRAGMA user_version=99');
      raw.close();
      final before = await File(path).readAsBytes();
      await expectLater(openRecoverableDatabase(path), throwsStateError);
      expect(await File(path).exists(), isTrue);
      expect(quarantines(), isEmpty);
      final check = sqlite3.open(path);
      expect(check.select('PRAGMA user_version').first.values.first, 99);
      check.close();
      expect(await File(path).readAsBytes(), before);
    },
  );
  test('a SQLite busy lock never authorizes quarantine', () async {
    final seeded = StudioDatabase.open(path);
    seeded.writeSetting('busy-lock-preserved', 'original metadata');
    seeded.close();
    final before = await File(path).readAsBytes();
    final held = sqlite3.open(path);
    held.execute('BEGIN IMMEDIATE');
    try {
      await expectLater(
        openRecoverableDatabase(path),
        throwsA(
          anyOf([
            isA<SqliteException>().having(
              (e) => e.resultCode,
              'resultCode',
              anyOf(5, 6),
            ),
            // Windows may deny the safety snapshot's SHM copy before SQLite
            // reports BUSY/LOCKED. Both paths must preserve the original DB.
            if (Platform.isWindows)
              isA<FileSystemException>().having(
                (error) => error.osError?.errorCode,
                'Windows sharing/lock violation',
                anyOf(32, 33),
              ),
          ]),
        ),
      );
      expect(await File(path).exists(), isTrue);
      expect(await File(path).readAsBytes(), before);
      expect(quarantines(), isEmpty);
    } finally {
      held.execute('ROLLBACK');
      held.close();
    }
    final retry = await openRecoverableDatabase(path);
    try {
      expect(retry.recovered, isFalse);
      expect(retry.recoveryBackupPath, isNull);
      expect(
        retry.database.readSetting('busy-lock-preserved'),
        'original metadata',
      );
      expect(quarantines(), isEmpty);
    } finally {
      retry.database.close();
    }
  });
  test('read-only files never authorize quarantine', () async {
    if (Platform.isWindows) return; // Windows ACL checks belong to target CI.
    final seeded = StudioDatabase.open(path);
    seeded.close();
    final before = await File(path).readAsBytes();
    await Process.run('chmod', ['444', path], runInShell: false);
    try {
      await expectLater(
        openRecoverableDatabase(path),
        throwsA(anyOf(isA<SqliteException>(), isA<FileSystemException>())),
      );
      expect(await File(path).exists(), isTrue);
      expect(quarantines(), isEmpty);
      expect(await File(path).readAsBytes(), before);
    } finally {
      await Process.run('chmod', ['644', path], runInShell: false);
    }
  });
  test(
    'new metadata and in-memory databases need no corruption replacement',
    () async {
      final fresh = await openRecoverableDatabase(path);
      try {
        expect(fresh.recovered, isFalse);
        expect(fresh.recoveryBackupPath, isNull);
      } finally {
        fresh.database.close();
      }
      final memory = await openRecoverableDatabase(':memory:');
      try {
        expect(memory.recovered, isFalse);
        expect(memory.database.schemaVersion, 3);
      } finally {
        memory.database.close();
      }
      expect(quarantines(), isEmpty);
    },
  );
}
