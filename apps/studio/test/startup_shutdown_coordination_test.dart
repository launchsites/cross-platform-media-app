import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';
import 'package:studio_storage/studio_storage.dart';

// Real filesystem/SQLite/queue lifecycle. The production unsupported-host engine
// avoids asserting any Windows/iPad capture behavior on this Linux test host.
void main() {
  late Directory root;
  final models = <WorkspaceController>[];
  setUp(() async {
    root = await Directory.systemTemp.createTemp('studio-startup-shutdown-');
    final db = StudioDatabase.open(p.join(root.path, 'metadata.sqlite'));
    db.saveWorkspace(WorkspaceRecord(id: 'friends', name: 'Friends'));
    db.close();
  });
  tearDown(() async {
    for (final model in models.reversed) {
      await model.shutdown();
      // Clean up resources even when this test reproduces a startup leak in an
      // older implementation whose idempotent shutdown has already returned.
      await model.connections?.close();
      await model.transfers?.close();
      await model.recorder?.dispose();
      try {
        model.transferDatabase?.close();
      } catch (_) {
        /* Already closed. */
      }
      try {
        model.database?.close();
      } catch (_) {
        /* Already closed. */
      }
      model.dispose();
    }
    models.clear();
    await root.delete(recursive: true);
  });
  WorkspaceController controller() {
    final model = WorkspaceController(
      applicationDirectory: root,
      recordingEngineFactory: (_) => UnsupportedRecordingEngine(),
      ffmpegExecutable: 'ffmpeg',
      ffprobeExecutable: 'ffprobe',
    );
    models.add(model);
    return model;
  }

  test(
    'closing during startup leaves the real persistent queue available for immediate restart',
    () async {
      final kept = await File(
        p.join(root.path, 'important-project.bin'),
      ).writeAsBytes([1, 2, 3]);
      final model = controller();
      final opening = model.initialize();
      await model.shutdown();
      await opening;
      TransferDatabase? reopened;
      try {
        reopened = TransferDatabase.open(p.join(root.path, 'transfers.sqlite'));
        expect(reopened.list(), isEmpty);
      } finally {
        reopened?.close();
      }
      expect(model.connections, isNull);
      expect(await kept.readAsBytes(), [1, 2, 3]);
      final restart = controller();
      await restart.initialize();
      expect(restart.initializationFailed, isFalse);
      expect(restart.error, isNull);
      expect(restart.workspace!.id, 'friends');
    },
  );

  test(
    'concurrent initialize callers wait for the same actual readiness boundary',
    () async {
      final model = controller();
      final first = model.initialize();
      final second = model.initialize();
      try {
        await second;
        expect(model.loading, isFalse);
        expect(model.database, isNotNull);
        expect(model.transferDatabase, isNotNull);
        expect(model.initializationFailed, isFalse);
      } finally {
        await first;
      }
    },
  );

  test(
    'closing after SQLite opens drains startup before releasing its owner lock',
    () async {
      final model = controller();
      Future<void>? closing;
      model.addListener(() {
        if (closing == null && model.transferDatabase != null) {
          closing = model.shutdown();
        }
      });
      await model.initialize();
      expect(closing, isNotNull);
      await closing;
      final reopened = TransferDatabase.open(
        p.join(root.path, 'transfers.sqlite'),
      );
      try {
        expect(reopened.list(), isEmpty);
      } finally {
        reopened.close();
      }
      expect(model.connections, isNull);
    },
  );

  test(
    'a closed controller cannot reopen resources through a late initialization action',
    () async {
      final model = controller();
      await model.shutdown();
      await expectLater(model.initialize(), throwsStateError);
      expect(model.database, isNull);
      expect(model.transferDatabase, isNull);
      expect(model.connections, isNull);
    },
  );
}
