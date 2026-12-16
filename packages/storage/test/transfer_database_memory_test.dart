import 'dart:io';

import 'package:sqlite3/sqlite3.dart';
import 'package:studio_storage/studio_storage.dart';
import 'package:test/test.dart';

final class _NoFileSystem extends IOOverrides {
  final calls = <String>[];
  Never _deny(String operation) {
    calls.add(operation);
    throw StateError('An in-memory transfer database requested $operation.');
  }

  @override
  File createFile(String path) => _deny('File');
  @override
  Directory createDirectory(String path) => _deny('Directory');
  @override
  Link createLink(String path) => _deny('Link');
  @override
  Directory getCurrentDirectory() => _deny('current directory');
  @override
  Directory getSystemTempDirectory() => _deny('temporary directory');
  @override
  void setCurrentDirectory(String path) => _deny('change directory');
  @override
  Future<FileStat> stat(String path) => _deny('stat');
  @override
  FileStat statSync(String path) => _deny('statSync');
  @override
  Future<FileSystemEntityType> fseGetType(String path, bool followLinks) =>
      _deny('type');
  @override
  FileSystemEntityType fseGetTypeSync(String path, bool followLinks) =>
      _deny('typeSync');
}

void _enqueue(TransferDatabase database, String key) {
  database.enqueue(
    id: 'same-job-id',
    providerId: 'synthetic-provider',
    direction: TransferDirection.upload,
    localPath: 'generated-source.mp4',
    remoteKey: key,
  );
}

void main() {
  setUpAll(() {
    // Native SQLite loading is not part of TransferDatabase's filesystem policy.
    // Warm the provisioned library before denying every Dart filesystem access.
    final native = sqlite3.openInMemory();
    native.close();
  });

  test(
    'simultaneous memory databases have independent schemas and jobs without filesystem ownership',
    () {
      final guard = _NoFileSystem();
      IOOverrides.runWithIOOverrides(() {
        final opened = <TransferDatabase>[];
        try {
          final first = TransferDatabase.open(':memory:');
          opened.add(first);
          final second = TransferDatabase.open(':memory:');
          opened.add(second);
          _enqueue(first, 'first.mp4');
          _enqueue(second, 'second.mp4');
          first.setStatus('same-job-id', TransferStatus.paused);
          expect(first.list().single.remoteKey, 'first.mp4');
          expect(first.get('same-job-id')!.status, TransferStatus.paused);
          expect(second.list().single.remoteKey, 'second.mp4');
          expect(second.get('same-job-id')!.status, TransferStatus.waiting);
          expect(first.pendingCount, 1);
          expect(second.pendingCount, 1);
        } finally {
          for (final database in opened) {
            database.close();
          }
        }
      }, guard);
      expect(guard.calls, isEmpty);
    },
  );

  test(
    'memory close is idempotent and reopening never inherits another memory database',
    () {
      final guard = _NoFileSystem();
      IOOverrides.runWithIOOverrides(() {
        final opened = <TransferDatabase>[];
        try {
          final first = TransferDatabase.open(':memory:');
          opened.add(first);
          final survivor = TransferDatabase.open(':memory:');
          opened.add(survivor);
          _enqueue(first, 'closed.mp4');
          _enqueue(survivor, 'survives.mp4');
          first.close();
          first.close();
          final fresh = TransferDatabase.open(':memory:');
          opened.add(fresh);
          expect(fresh.list(), isEmpty);
          expect(fresh.pendingCount, 0);
          expect(survivor.list().single.remoteKey, 'survives.mp4');
          _enqueue(fresh, 'new.mp4');
          expect(fresh.list().single.remoteKey, 'new.mp4');
          expect(survivor.list().single.remoteKey, 'survives.mp4');
        } finally {
          for (final database in opened) {
            database.close();
          }
        }
      }, guard);
      expect(guard.calls, isEmpty);
    },
  );
}
