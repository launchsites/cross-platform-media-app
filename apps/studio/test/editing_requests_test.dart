import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_database/studio_database.dart';
import 'package:uuid/uuid.dart';

// These are real SQLite registry/recovery tests. The controller's media/export
// pipeline remains responsible for validating an actual completed export; no
// recording engine, provider or media-processing substitute is installed here.
void main() {
  late Directory root;
  final models = <WorkspaceController>[];
  setUp(() async {
    root = await Directory.systemTemp.createTemp('studio-editing-requests-');
  });
  tearDown(() async {
    for (final model in models.reversed) {
      await model.shutdown();
      model.dispose();
    }
    models.clear();
    await root.delete(recursive: true);
  });

  WorkspaceController open({String workspaceId = 'friends'}) {
    final db = StudioDatabase.open(p.join(root.path, 'metadata.sqlite'));
    if (db.workspaces.isEmpty) {
      db.saveWorkspace(WorkspaceRecord(id: 'friends', name: 'Friends'));
      db.saveWorkspace(WorkspaceRecord(id: 'other', name: 'Other workspace'));
    }
    final value = WorkspaceController()
      ..database = db
      ..support = root
      ..workspace = db.workspaces.singleWhere((row) => row.id == workspaceId)
      ..loading = false;
    models.add(value);
    return value;
  }

  List<Map<String, dynamic>> pending(WorkspaceController model) =>
      (model.database!.readSetting('editingRequests') as List? ?? [])
          .map((value) => Map<String, dynamic>.from(value as Map))
          .toList();

  test(
    'selection and child UUIDs survive interruption and SQLite reopening',
    () async {
      final model = open();
      final destination = p.join(root.path, 'Editing session');
      final plan = model.beginEditingRequest({
        'recording-b',
        'recording-a',
      }, destination);
      final id = plan['id'] as String;
      expect(id, matches(_uuid));
      expect(plan['recordingIds'], ['recording-a', 'recording-b']);
      expect(plan['workspaceId'], 'friends');
      expect(plan['state'], 'preparing');
      final first = model.childEditingExportId('session:recording-a');
      expect(first, matches(_uuid));
      expect(model.childEditingExportId('session:recording-a'), first);
      final second = model.childEditingExportId('session:recording-b');
      expect(second, isNot(first));
      expect(
        () => (plan['recordingIds'] as List).add('unexpected'),
        throwsUnsupportedError,
      );
      await model.shutdown();

      final reopened = open();
      reopened.recoverEditingRequests();
      expect(reopened.recoverableEditingRequests.single['id'], id);
      expect(
        reopened.recoverableEditingRequests.single['state'],
        'interrupted',
      );
      final resumed = reopened.beginEditingRequest(
        {'recording-a', 'recording-b'},
        destination,
        resumeRequestId: id,
      );
      expect(resumed['id'], id);
      expect(resumed['createdUtc'], plan['createdUtc']);
      expect(reopened.childEditingExportId('session:recording-a'), first);
      expect(reopened.childEditingExportId('session:recording-b'), second);
      reopened.interruptEditingRequest();
      expect(reopened.recoverableEditingRequests.single['id'], id);
      expect(
        await Directory(destination).exists(),
        isFalse,
        reason: 'The registry itself never creates export folders.',
      );
    },
  );

  test(
    'resume rejects changed workspace, selection or destination without replacing the saved plan',
    () async {
      final model = open();
      final destination = p.join(root.path, 'Export');
      final plan = model.beginEditingRequest({'recording-a'}, destination);
      final id = plan['id'] as String;
      final child = model.childEditingExportId('whole-selection');
      model.interruptEditingRequest();
      final before = jsonEncode(pending(model));
      expect(
        () => model.beginEditingRequest(
          {'different-recording'},
          destination,
          resumeRequestId: id,
        ),
        throwsStateError,
      );
      expect(
        () => model.beginEditingRequest(
          {'recording-a'},
          p.join(root.path, 'Changed folder'),
          resumeRequestId: id,
        ),
        throwsStateError,
      );
      model.workspace = model.database!.workspaces.singleWhere(
        (row) => row.id == 'other',
      );
      expect(model.recoverableEditingRequests, isEmpty);
      expect(
        () => model.beginEditingRequest(
          {'recording-a'},
          destination,
          resumeRequestId: id,
        ),
        throwsStateError,
      );
      expect(() => model.dismissEditingRequest(id), throwsStateError);
      expect(jsonEncode(pending(model)), before);
      model.workspace = model.database!.workspaces.singleWhere(
        (row) => row.id == 'friends',
      );
      model.beginEditingRequest(
        {'recording-a'},
        destination,
        resumeRequestId: id,
      );
      expect(model.childEditingExportId('whole-selection'), child);
    },
  );

  test(
    'completed requests have durable history and dismissal removes metadata only',
    () async {
      final model = open();
      final original = await File(
        p.join(root.path, 'preserved-original.bin'),
      ).writeAsBytes([1, 2, 3]);
      final destination = await Directory(
        p.join(root.path, 'Existing export'),
      ).create();
      final output = await File(
        p.join(destination.path, 'kept-export.txt'),
      ).writeAsString('An existing export is preserved.');
      final plan = model.beginEditingRequest({'recording-a'}, destination.path);
      final child = model.childEditingExportId('session-one');
      model.completeEditingRequest(destination.path);
      expect(pending(model), isEmpty);
      final history =
          model.database!.readSetting('editingRequestHistory.${plan['id']}')
              as Map;
      expect(history['state'], 'completed');
      expect(history['output'], destination.path);
      expect((history['children'] as Map)['session-one'], child);
      expect(
        () => model.childEditingExportId('untracked-child'),
        throwsStateError,
      );
      expect(
        () => model.beginEditingRequest(
          {'recording-a'},
          destination.path,
          resumeRequestId: plan['id'] as String,
        ),
        throwsStateError,
      );

      final cancelled = model.beginEditingRequest({
        'recording-b',
      }, p.join(root.path, 'Pending export'));
      expect(
        () => model.dismissEditingRequest(cancelled['id'] as String),
        throwsStateError,
        reason: 'An active operation is not hidden underneath its controller.',
      );
      model.interruptEditingRequest();
      model.dismissEditingRequest(cancelled['id'] as String);
      expect(model.recoverableEditingRequests, isEmpty);
      expect(
        (model.database!.readSetting('editingRequestHistory.${cancelled['id']}')
            as Map)['state'],
        'cancelled',
      );
      expect(await original.readAsBytes(), [1, 2, 3]);
      expect(await output.readAsString(), 'An existing export is preserved.');
      expect(
        (model.database!.readSetting('editingRequestHistory.${plan['id']}')
            as Map)['state'],
        'completed',
      );
    },
  );

  test(
    'the global 50-request bound preserves existing recoverable selections',
    () async {
      final model = open();
      final preserved = await File(
        p.join(root.path, 'preserved-stage.bin'),
      ).writeAsBytes([9, 8, 7]);
      final ids = <String>[];
      for (var index = 0; index < 50; index++) {
        final plan = model.beginEditingRequest({
          'recording-$index',
        }, p.join(root.path, 'Export $index'));
        ids.add(plan['id'] as String);
        model.interruptEditingRequest();
      }
      expect(pending(model), hasLength(50));
      expect(
        () => model.beginEditingRequest({
          'additional',
        }, p.join(root.path, 'New export')),
        throwsStateError,
      );
      expect(pending(model).map((row) => row['id']), ids);
      model.dismissEditingRequest(ids.first);
      final replacement = model.beginEditingRequest({
        'additional',
      }, p.join(root.path, 'New export'));
      expect(replacement['id'], isNot(ids.first));
      expect(pending(model), hasLength(50));
      expect(
        (model.database!.readSetting('editingRequestHistory.${ids.first}')
            as Map)['state'],
        'cancelled',
      );
      expect(await preserved.readAsBytes(), [9, 8, 7]);
    },
  );

  test('startup honors a terminal archive committed just before a crash', () async {
    final model = open();
    final destination = p.join(root.path, 'Finished export');
    final plan = model.beginEditingRequest({'recording-a'}, destination);
    model.childEditingExportId('whole-selection');
    final saved = pending(model).single;
    // Simulate the narrow boundary after terminal history is durable and before
    // its stale preparing row is retired. No fake media completion is inferred.
    model.database!.writeSetting('editingRequestHistory.${plan['id']}', {
      ...saved,
      'state': 'completed',
      'output': destination,
      'completedUtc': DateTime.now().toUtc().toIso8601String(),
    });
    await model.shutdown();
    final reopened = open();
    reopened.recoverEditingRequests();
    expect(reopened.recoverableEditingRequests, isEmpty);
    expect(pending(reopened), isEmpty);
    expect(
      (reopened.database!.readSetting('editingRequestHistory.${plan['id']}')
          as Map)['state'],
      'completed',
    );
  });

  test(
    'untrusted rows are isolated and preserved without following their paths',
    () async {
      final model = open();
      final destination = p.join(root.path, 'Safe export');
      final plan = model.beginEditingRequest({'recording-a'}, destination);
      model.interruptEditingRequest();
      final preserved = await File(
        p.join(root.path, 'do-not-touch.bin'),
      ).writeAsBytes([7, 6, 5]);
      final invalid = <Object?>[
        {
          ...plan,
          'id': const Uuid().v4(),
          'destination': '${root.path}/../escaped',
        },
        {
          ...plan,
          'id': const Uuid().v4(),
          'recordingIds': ['../escaped'],
        },
        {
          ...plan,
          'id': const Uuid().v4(),
          'children': {'bad-child': 'not-a-uuid'},
        },
        'not an editing request',
      ];
      model.database!.writeSetting('editingRequests', [plan, ...invalid]);
      model.recoverEditingRequests();
      expect(model.recoverableEditingRequests.single['id'], plan['id']);
      expect(pending(model), hasLength(1));
      expect(
        model.database!.readSetting('editingRequestsRecoveryIssue'),
        contains('Original recordings'),
      );
      final inspection = sqlite3.open(
        p.join(root.path, 'metadata.sqlite'),
        mode: OpenMode.readOnly,
      );
      try {
        final archived = inspection.select(
          "SELECT value_json FROM settings WHERE key LIKE 'editingRequests.quarantined.%'",
        );
        expect(archived, hasLength(1));
        final raw = jsonDecode(archived.single['value_json'] as String) as List;
        expect(raw, hasLength(5));
        expect((raw[1] as Map)['destination'], '${root.path}/../escaped');
      } finally {
        inspection.close();
      }
      expect(await preserved.readAsBytes(), [7, 6, 5]);
      expect(await Directory(destination).exists(), isFalse);
    },
  );

  test(
    'invalid input and mismatched terminal identity cannot overwrite a recoverable request',
    () async {
      final model = open();
      for (final destination in [
        'relative-folder',
        '${root.path}/../escape',
        '${root.path}\\..\\escape',
        p.rootPrefix(root.path),
        '${root.path}/bad\x00name',
      ]) {
        expect(
          () => model.beginEditingRequest({'recording-a'}, destination),
          throwsArgumentError,
        );
      }
      expect(
        () => model.beginEditingRequest({}, p.join(root.path, 'Export')),
        throwsArgumentError,
      );
      final destination = p.join(root.path, 'Export');
      final plan = model.beginEditingRequest({'recording-a'}, destination);
      expect(
        () =>
            model.completeEditingRequest(p.join(root.path, 'Unrelated output')),
        throwsArgumentError,
      );
      expect(pending(model).single['state'], 'preparing');
      model.database!.writeSetting('editingRequestHistory.${plan['id']}', {
        ...plan,
        'recordingIds': ['a-different-selection'],
        'state': 'completed',
        'output': destination,
      });
      model.interruptEditingRequest();
      model.recoverEditingRequests();
      expect(model.recoverableEditingRequests.single['recordingIds'], [
        'recording-a',
      ]);
      expect(model.recoverableEditingRequests.single['state'], 'interrupted');
    },
  );
}

final _uuid = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);
