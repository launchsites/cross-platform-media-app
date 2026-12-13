import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_storage/studio_storage.dart';

void main() {
  late Directory directory;
  late WorkspaceController controller;
  late String originalPath;
  late String replacementPath;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('studio-destination-');
    originalPath = (await Directory(
      '${directory.path}/original',
    ).create()).path;
    replacementPath = (await Directory(
      '${directory.path}/replacement',
    ).create()).path;
    final metadata = StudioDatabase.open('${directory.path}/metadata.sqlite');
    final transfers = TransferDatabase.open(
      '${directory.path}/transfers.sqlite',
    );
    final workspace = WorkspaceRecord(
      id: 'friends',
      name: 'Friends',
      destinationPath: originalPath,
      autoShare: true,
    );
    metadata.saveWorkspace(workspace);
    controller = WorkspaceController()
      ..database = metadata
      ..transferDatabase = transfers
      ..workspace = workspace
      ..transfers = TransferQueue(
        database: transfers,
        providers: {
          workspace.id: LocalFolderProvider(
            id: workspace.id,
            root: Directory(originalPath),
          ),
        },
      );
  });
  tearDown(() async {
    await controller.shutdown();
    controller.dispose();
    await directory.delete(recursive: true);
  });

  void addJob(TransferStatus status) {
    final job = controller.transfers!.enqueueUpload(
      id: 'segment-1',
      providerId: 'friends',
      sourcePath: '${directory.path}/footage.mp4',
      remoteKey: 'recording/Part001.mp4',
    );
    controller.transferDatabase!.setStatus(job.id, status);
  }

  for (final status in TransferStatus.values.where(
    (status) => status != TransferStatus.cancelled,
  )) {
    test(
      'destination remains immutable for ${status.name} transfer history',
      () async {
        addJob(status);
        await expectLater(
          controller.saveWorkspace(
            WorkspaceRecord(
              id: 'friends',
              name: 'Friends',
              destinationPath: replacementPath,
              autoShare: true,
            ),
          ),
          throwsStateError,
        );
        expect(
          controller.database!.workspaces.single.destinationPath,
          originalPath,
        );
        expect(controller.workspace!.destinationPath, originalPath);
        expect(controller.transferDatabase!.get('segment-1')!.status, status);
        expect(await Directory(replacementPath).list().toList(), isEmpty);
      },
    );
  }

  test(
    'a recording awaiting final segments keeps its original sharing folder',
    () async {
      controller.database!.beginRecording(
        RecordingRecord(
          id: 'recording-pending',
          workspaceId: 'friends',
          creatorName: 'Player',
          sourceName: 'Capture card',
          startUtc: DateTime.utc(2026, 12, 2),
        ),
      );
      expect(controller.jobs, isEmpty);
      await expectLater(
        controller.saveWorkspace(
          WorkspaceRecord(
            id: 'friends',
            name: 'Friends',
            destinationPath: replacementPath,
            autoShare: true,
          ),
        ),
        throwsStateError,
      );
      expect(controller.workspace!.destinationPath, originalPath);
      await controller.saveWorkspace(
        WorkspaceRecord(
          id: 'friends',
          name: 'Friends',
          destinationPath: originalPath,
          autoShare: false,
        ),
      );
      expect(controller.workspace!.autoShare, isFalse);
    },
  );

  test('removing a destination cannot orphan pending transfers', () async {
    addJob(TransferStatus.paused);
    await expectLater(
      controller.saveWorkspace(WorkspaceRecord(id: 'friends', name: 'Friends')),
      throwsStateError,
    );
    expect(controller.workspace!.destinationPath, originalPath);
  });

  test(
    'appearance or sharing opt-in can change without rebinding paused files',
    () async {
      addJob(TransferStatus.paused);
      await controller.saveWorkspace(
        WorkspaceRecord(
          id: 'friends',
          name: 'Gaming',
          destinationPath: originalPath,
          autoShare: false,
        ),
      );
      expect(controller.workspace!.name, 'Gaming');
      expect(controller.workspace!.autoShare, isFalse);
      expect(
        controller.transferDatabase!.get('segment-1')!.status,
        TransferStatus.paused,
      );
    },
  );

  test(
    'cancelled-only history allows an explicitly chosen replacement folder',
    () async {
      addJob(TransferStatus.cancelled);
      await controller.saveWorkspace(
        WorkspaceRecord(
          id: 'friends',
          name: 'Friends',
          destinationPath: replacementPath,
          autoShare: true,
        ),
      );
      expect(
        controller.database!.workspaces.single.destinationPath,
        replacementPath,
      );
      expect(
        controller.transfers!.providers['friends'],
        isA<LocalFolderProvider>(),
      );
      expect(
        (controller.transfers!.providers['friends'] as LocalFolderProvider)
            .root
            .path,
        replacementPath,
      );
      expect(
        controller.transferDatabase!.get('segment-1')!.status,
        TransferStatus.cancelled,
      );
    },
  );

  test(
    'overlapping workspace saves are rejected while the first edit completes',
    () async {
      final first = controller.saveWorkspace(
        WorkspaceRecord(
          id: 'friends',
          name: 'First',
          destinationPath: replacementPath,
          autoShare: true,
        ),
      );
      await expectLater(
        controller.saveWorkspace(
          WorkspaceRecord(
            id: 'friends',
            name: 'Second',
            destinationPath: originalPath,
            autoShare: true,
          ),
        ),
        throwsStateError,
      );
      await first;
      expect(controller.workspace!.name, 'First');
      expect(controller.busy, isFalse);
    },
  );

  test('an unused workspace destination can be configured normally', () async {
    await controller.saveWorkspace(
      WorkspaceRecord(
        id: 'friends',
        name: 'Friends',
        destinationPath: replacementPath,
        autoShare: true,
      ),
    );
    expect(controller.workspace!.destinationPath, replacementPath);
  });
}
