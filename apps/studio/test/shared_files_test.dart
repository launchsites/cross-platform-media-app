import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_storage/studio_storage.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';

final class SharedFilesParticipant {
  SharedFilesParticipant._(this.model, this.root, this.provider);
  final WorkspaceController model;
  final Directory root;
  final LocalFolderProvider provider;
  static Future<SharedFilesParticipant> open(
    Directory root,
    Directory shared,
    String id,
    String name,
  ) async {
    await root.create(recursive: true);
    final db = StudioDatabase.open(p.join(root.path, 'metadata.sqlite'));
    final workspace = WorkspaceRecord(
      id: id,
      name: 'Friends',
      destinationPath: shared.path,
      autoShare: false,
    );
    db.saveWorkspace(workspace);
    db.writeSetting('creatorName', name);
    db.writeSetting('workspaceId', id);
    db.close();
    final provider = LocalFolderProvider(id: id, root: shared);
    final model = WorkspaceController(
      applicationDirectory: root,
      recordingEngineFactory: (_) => UnsupportedRecordingEngine(),
      ffmpegExecutable: p.join(root.path, 'nonexistent-ffmpeg'),
      ffprobeExecutable: p.join(root.path, 'nonexistent-ffprobe'),
    );
    await model.initialize();
    expect(model.error, isNull);
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (model.indexing) {
      if (DateTime.now().isAfter(deadline)) {
        throw StateError('Initial shared-folder scan did not settle.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    return SharedFilesParticipant._(model, root, provider);
  }

  Future<void> close() async {
    await model.shutdown();
    model.dispose();
  }

  Future<void> finishUploads() async {
    await model.transfers!.awaitCompleted(
      model.jobs
          .where((job) => job.direction == TransferDirection.upload)
          .map((job) => job.id),
      timeout: const Duration(seconds: 15),
    );
  }
}

void main() {
  late Directory root, shared;
  late SharedFilesParticipant sender, receiver;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('studio-shared-artifacts-');
    shared = await Directory(p.join(root.path, 'shared')).create();
    sender = await SharedFilesParticipant.open(
      Directory(p.join(root.path, 'sender')),
      shared,
      'sender-workspace',
      'Player One',
    );
    receiver = await SharedFilesParticipant.open(
      Directory(p.join(root.path, 'receiver')),
      shared,
      'receiver-workspace',
      'Player Two',
    );
  });
  tearDown(() async {
    await sender.close();
    await receiver.close();
    await root.delete(recursive: true);
  });
  Future<File> project({String name = 'Editing Project.prproj'}) =>
      File(p.join(sender.root.path, name)).writeAsBytes([
        0x3c,
        0x50,
        0x72,
        0x6f,
        0x6a,
        0x65,
        0x63,
        0x74,
        0x3e,
        0,
        255,
        10,
        0x3c,
        0x2f,
        0x50,
        0x3e,
      ]);
  void expectNoMediaIngestion() {
    expect(sender.model.database!.recordings(), isEmpty);
    expect(receiver.model.database!.recordings(), isEmpty);
    expect(receiver.model.remoteRecordings, isEmpty);
    expect(receiver.model.error, isNull);
    for (final job in receiver.model.jobs.where(
      (job) => job.direction == TransferDirection.download,
    )) {
      expect(
        receiver.model.database!.readSetting(
          receiver.model.importMarker(job.id),
        ),
        isTrue,
      );
      expect(
        receiver.model.database!.readSetting(
          receiver.model.importErrorMarker(job.id),
        ),
        isNull,
      );
    }
  }

  test(
    'manual project sharing with automatic sharing off reaches another participant byte-for-byte without a decoder',
    () async {
      final source = await project();
      final hash = await sha256File(source);
      expect(sender.model.workspace!.autoShare, isFalse);
      expect(sender.model.jobs, isEmpty);
      expect(await File(sender.model.ffmpegPath).exists(), isFalse);
      expect(await File(receiver.model.ffprobePath).exists(), isFalse);
      await sender.model.shareFile(source.path);
      await sender.finishUploads();
      expect(sender.model.workspace!.autoShare, isFalse);
      expect(sender.model.jobs.single.status, TransferStatus.completed);
      await receiver.model.synchronizeLibrary();
      final remote = receiver.model.sharedFiles.single;
      expect(remote.providerId, 'receiver-workspace');
      expect(remote.metadata['kind'], 'sharedFile');
      expect(remote.metadata['displayName'], 'Editing Project.prproj');
      expect(
        remote.metadata['creatorId'],
        sender.model.identity!.participantId,
      );
      final local = await receiver.model.downloadSharedFile(remote);
      expect(p.extension(local), '.prproj');
      expect(await File(local).readAsBytes(), await source.readAsBytes());
      expect(await sha256File(File(local)), hash);
      expect(await sha256File(source), hash);
      expect(
        receiver.model.jobs.single.metadata['expectedRemoteFile'],
        isA<Map>(),
      );
      expectNoMediaIngestion();
      expect(
        (await Directory(
          p.dirname(local),
        ).list().toList()).where((f) => p.extension(f.path) == '.wav'),
        isEmpty,
      );
    },
  );

  test(
    'empty text is a completed ordinary file with confirmed zero bytes rather than an empty recording',
    () async {
      final source = await File(
        p.join(sender.root.path, 'Notes.txt'),
      ).writeAsBytes([]);
      await sender.model.shareFile(source.path);
      await sender.finishUploads();
      await receiver.model.synchronizeLibrary();
      final remote = receiver.model.sharedFiles.single;
      expect(remote.bytes, 0);
      final local = await receiver.model.downloadSharedFile(remote);
      expect(await File(local).exists(), isTrue);
      expect(await File(local).length(), 0);
      final job = receiver.model.jobs.single;
      expect(job.status, TransferStatus.completed);
      expect(job.totalBytes, 0);
      expect(job.transferredBytes, 0);
      expect(job.remoteFile!.sha256, await sha256File(source));
      expectNoMediaIngestion();
    },
  );

  test(
    'a cached descriptor reuses only independently validated local project bytes while the sharing folder is unavailable',
    () async {
      final source = await project();
      await sender.model.shareFile(source.path);
      await sender.finishUploads();
      await receiver.model.synchronizeLibrary();
      final remote = receiver.model.sharedFiles.single;
      final downloaded = await receiver.model.downloadSharedFile(remote);
      final modified = await File(downloaded).lastModified();
      final count = receiver.model.jobs.length;
      final cached = receiver.model.database!.readSetting(
        receiver.model.workspaceSettingKey(
          'remoteIndex',
          receiver.model.workspace!.id,
        ),
      );
      final snapshot = RemoteIndexSnapshot.fromJson(
        cached,
        providerId: receiver.model.workspace!.id,
      );
      expect(snapshot.lastKnownOnly, isTrue);
      expect(snapshot.sharedFiles, hasLength(1));
      await shared.rename(p.join(root.path, 'offline'));
      await receiver.model.synchronizeLibrary();
      expect(receiver.model.sharedIndexOffline, isTrue);
      expect(receiver.model.sharedFiles, hasLength(1));
      final reused = await receiver.model.downloadSharedFile(
        snapshot.sharedFiles.single,
      );
      expect(reused, downloaded);
      expect(receiver.model.jobs.length, count);
      expect(await File(reused).lastModified(), modified);
      expect(await sha256File(File(reused)), await sha256File(source));
      expectNoMediaIngestion();
    },
  );

  test(
    'damaged shared copy is preserved and its verified replacement is reused after reopening offline',
    () async {
      final source = await project();
      final original = await source.readAsBytes();
      final damaged = [...original]..[0] ^= 0xff;
      await sender.model.shareFile(source.path);
      await sender.finishUploads();
      await receiver.model.synchronizeLibrary();
      final remote = receiver.model.sharedFiles.single;

      final canonical = await receiver.model.downloadSharedFile(remote);
      await File(canonical).writeAsBytes(damaged, flush: true);
      final restored = await receiver.model.downloadSharedFile(remote);
      expect(restored, isNot(canonical));
      expect(await File(restored).readAsBytes(), original);
      expect(await File(canonical).readAsBytes(), damaged);
      final firstRestorationJobs = receiver.model.jobs.length;

      expect(await receiver.model.downloadSharedFile(remote), restored);
      expect(receiver.model.jobs.length, firstRestorationJobs);

      // A completed job alone does not prove its saved bytes are still valid.
      await File(restored).writeAsBytes(damaged, flush: true);
      final latest = await receiver.model.downloadSharedFile(remote);
      expect(latest, isNot(anyOf(canonical, restored)));
      expect(await File(latest).readAsBytes(), original);
      final latestJobs = receiver.model.jobs.length;

      final receiverRoot = receiver.root;
      await receiver.close();
      await shared.rename(p.join(root.path, 'offline'));
      receiver = await SharedFilesParticipant.open(
        receiverRoot,
        shared,
        'receiver-workspace',
        'Player Two',
      );
      expect(receiver.model.sharedIndexOffline, isTrue);
      final cached = receiver.model.sharedFiles.single;
      expect(await receiver.model.downloadSharedFile(cached), latest);
      expect(receiver.model.jobs.length, latestJobs);
      expect(await File(canonical).readAsBytes(), damaged);
      expect(await File(restored).readAsBytes(), damaged);
      expect(await File(latest).readAsBytes(), original);
      expect(await source.readAsBytes(), original);
      expectNoMediaIngestion();
    },
  );

  test(
    'clean shared refresh clears its stale provider notice and preserves unrelated guidance',
    () async {
      await shared.rename(p.join(root.path, 'offline'));
      await receiver.model.synchronizeLibrary();
      expect(receiver.model.sharedIndexOffline, isTrue);
      expect(receiver.model.notice, contains('sharing folder is unavailable'));
      await Directory(p.join(root.path, 'offline')).rename(shared.path);
      await receiver.model.synchronizeLibrary();
      expect(receiver.model.sharedIndexOffline, isFalse);
      expect(receiver.model.notice, isNull);
      receiver.model.notice = 'Recording stopped. Completed footage is safe.';
      await receiver.model.synchronizeLibrary();
      expect(
        receiver.model.notice,
        'Recording stopped. Completed footage is safe.',
      );
    },
  );

  test(
    'portable sharing filename normalization preserves the original project and its extension',
    () async {
      final source = await project(name: 'Final:rough?cut.prproj');
      final bytes = await source.readAsBytes();
      await sender.model.shareFile(source.path);
      await sender.finishUploads();
      await receiver.model.synchronizeLibrary();
      final remote = receiver.model.sharedFiles.single;
      expect(remote.metadata['displayName'], 'Final_rough_cut.prproj');
      expect(p.basename(remote.key), 'Final_rough_cut.prproj');
      final downloaded = await receiver.model.downloadSharedFile(remote);
      expect(p.basename(downloaded), 'Final_rough_cut.prproj');
      expect(await File(downloaded).readAsBytes(), bytes);
      expect(await source.exists(), isTrue);
      expect(p.basename(source.path), 'Final:rough?cut.prproj');
      expect(await source.readAsBytes(), bytes);
      expectNoMediaIngestion();
    },
    skip: Platform.isWindows
        ? 'Windows cannot create a local filename containing a colon.'
        : false,
  );

  test(
    'legacy shared-folder projects without new captions download without recording ingestion',
    () async {
      final source = await project();
      await sender.provider.upload(
        sourcePath: source.path,
        key: 'shared-files/legacy/project.prproj',
        cancellation: CancellationToken(),
        onProgress: (_) {},
      );
      await receiver.model.synchronizeLibrary();
      final remote = receiver.model.sharedFiles.single;
      expect(remote.metadata, isEmpty);
      final downloaded = await receiver.model.downloadSharedFile(remote);
      expect(await File(downloaded).readAsBytes(), await source.readAsBytes());
      expectNoMediaIngestion();
    },
  );
}
