import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:studio_app/managed_sandbox_paths.dart';
import 'package:studio_app/account_connections.dart';
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';
import 'package:studio_storage/studio_storage.dart';
import 'package:studio_media/studio_media.dart';
import 'package:studio_telegram/studio_telegram.dart';
import '../../../packages/telegram/test/support.dart';

const aId = '11111111-1111-4111-8111-111111111111',
    bId = '22222222-2222-4222-8222-222222222222';
const wId = '33333333-3333-4333-8333-333333333333',
    iId = '44444444-4444-4444-8444-444444444444';
const rId = '55555555-5555-4555-8555-555555555555',
    planId = '66666666-6666-4666-8666-666666666666';
Directory support(Directory c) =>
    Directory(p.join(c.path, 'Library', 'Application Support'));
Directory docs(Directory c) => Directory(p.join(c.path, 'Documents'));
Future<String> inode(File file) async {
  final r = await Process.run(
    'stat',
    Platform.isMacOS ? ['-f', '%i', file.path] : ['-c', '%i', file.path],
  );
  expect(r.exitCode, 0);
  return (r.stdout as String).trim();
}

Future<void> generate(File file) async {
  await const MediaToolchain(timeout: Duration(seconds: 10)).run('ffmpeg', [
    '-nostdin',
    '-v',
    'error',
    '-n',
    '-f',
    'lavfi',
    '-i',
    'testsrc2=size=64x48:rate=30:duration=1',
    '-f',
    'lavfi',
    '-i',
    'sine=frequency=997:sample_rate=48000:duration=1',
    '-c:v',
    'libx264',
    '-threads',
    '1',
    '-preset',
    'ultrafast',
    '-bf',
    '0',
    '-c:a',
    'aac',
    '-shortest',
    file.path,
  ]);
  expect(await file.length(), greaterThan(0));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'Apple recovery resolves both var aliases before and after relocation',
    () async {
      final root = await Directory(
        '/private/var/tmp',
      ).createTemp('studio-alias-');
      try {
        final parent = p.join(root.path, 'Containers', 'Data', 'Application');
        final current = Directory(p.join(parent, bId));
        await support(current).create(recursive: true);
        await docs(current).create(recursive: true);
        final f = File(
          p.join(support(current).path, 'Capture', rId, 'Part004.mp4'),
        );
        await f.parent.create(recursive: true);
        await f.writeAsString('validated');
        for (final physical in [true, false]) {
          final c = physical ? current : Directory(current.path.substring(8));
          final resolver = ManagedSandboxPaths(
            support: support(c),
            documents: docs(c),
          );
          final input = physical ? f.path.substring(8) : f.path;
          final expected = physical ? f.path : f.path.substring(8);
          for (final path in [input, input.replaceFirst(bId, aId)]) {
            expect(resolver.resolve(path), expected);
            expect(resolver.forIO(path), expected);
          }
          expect(
            () => resolver.forIO(input.replaceFirst('/Capture/', '/Secrets/')),
            throwsA(isA<FileSystemException>()),
          );
          final link = Link(p.join(f.parent.path, 'linked-$physical'));
          await link.create(f.path);
          expect(
            () => resolver.forIO(p.join(p.dirname(input), 'linked-$physical')),
            throwsA(isA<FileSystemException>()),
          );
        }
      } finally {
        await root.delete(recursive: true);
      }
    },
    skip: !Platform.isMacOS,
  );
  test(
    'managed relocation refuses foreign, malformed, existing and linked paths',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'managed-path-boundary-',
      );
      try {
        final parent = Directory(
          p.join(root.path, 'Containers', 'Data', 'Application'),
        );
        final a = Directory(p.join(parent.path, aId)),
            b = Directory(p.join(parent.path, bId));
        await support(b).create(recursive: true);
        await docs(b).create(recursive: true);
        final file = File(p.join(support(b).path, 'imports', iId, 'clip.mp4'));
        await file.parent.create(recursive: true);
        await file.writeAsString('known');
        final old = p.join(support(a).path, 'imports', iId, 'clip.mp4');
        final resolver = ManagedSandboxPaths(
          support: support(b),
          documents: docs(b),
        );
        expect(resolver.resolve(old), file.path);
        for (final x in [
          old.replaceFirst('/Containers/', '/foreign/Containers/'),
          old.replaceFirst(aId, 'bad-uuid'),
          old.replaceFirst('/imports/', '/secrets/'),
          old.replaceFirst(iId, 'bad-import-id'),
          p.join(support(a).path, 'imports', iId, '..', 'clip.mp4'),
          '$old\\foreign',
          '$old\n',
          '$old\x7f',
          '/outside/clip.mp4',
        ]) {
          expect(resolver.resolve(x), x);
        }
        await File(old).parent.create(recursive: true);
        await File(old).writeAsString('existing');
        expect(resolver.resolve(old), old);
        expect(() => resolver.forIO(old), throwsA(isA<FileSystemException>()));
        await a.delete(recursive: true);
        await file.parent.rename('${file.parent.path}-kept');
        await Link(file.parent.path).create('${file.parent.path}-kept');
        expect(resolver.resolve(old), old);
        expect(
          await File('${file.parent.path}-kept/clip.mp4').readAsString(),
          'known',
        );
        await b.rename('${b.path}-real');
        await Link(b.path).create('${b.path}-real');
        expect(
          () => ManagedSandboxPaths(support: support(b), documents: docs(b)),
          throwsA(isA<FileSystemException>()),
        );
      } finally {
        await root.delete(recursive: true);
      }
    },
    skip: Platform.isWindows,
  );

  test(
    'relocated generic source without immutable proof refuses before send while fresh explicit sharing remains available',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'unbound-moved-source-',
      );
      final host = TestTdHost(
        Directory(p.join(root.path, 'synthetic-account')),
      );
      final account = await openTestAccount(host, TestSecrets());
      try {
        final source = await File(
          p.join(root.path, 'project.prproj'),
        ).writeAsString('Known generated source');
        final expected = await sha256File(source),
            originalInode = await inode(source);
        final provider = TelegramStorageProvider(
          id: wId,
          account: account,
          chatId: -100100,
          workDirectory: Directory(p.join(root.path, 'work')),
        );
        final metadata = <String, Object?>{
          'schemaVersion': 1,
          'kind': 'sharedFile',
          'displayName': 'project.prproj',
        };
        await expectLater(
          provider.uploadRelocated(
            sourcePath: source.path,
            key: 'shared-files/$iId/project.prproj',
            cancellation: CancellationToken(),
            onProgress: (_) {},
            metadata: metadata,
          ),
          throwsA(isA<ProviderFailure>()),
        );
        expect(host.cloud.messages, isEmpty);
        await provider.upload(
          sourcePath: source.path,
          key: 'shared-files/$iId/project.prproj',
          cancellation: CancellationToken(),
          onProgress: (_) {},
          metadata: metadata,
        );
        expect(host.cloud.messages, hasLength(2));
        expect(await sha256File(source), expected);
        expect(await inode(source), originalInode);
      } finally {
        await account.close();
        await root.delete(recursive: true);
      }
    },
    skip: Platform.isWindows,
  );

  for (final mode in [
    'video',
    'document',
    'changed-document',
    'unbound-document',
    'unhashed-plan',
    'hashed-plan',
  ]) {
    final video = mode == 'video';
    final changed = mode == 'changed-document';
    final unbound = mode == 'unbound-document';
    test(
      'root move ${changed || unbound || mode.endsWith('-plan') ? 'refuses ambiguous' : 'resumes paused'} $mode after JSON ACK and preserves publication identity',
      () async {
        final root = await Directory.systemTemp.createTemp('container-resume-');
        final parent = Directory(
          p.join(root.path, 'Containers', 'Data', 'Application'),
        );
        final a = Directory(p.join(parent.path, aId)),
            b = Directory(p.join(parent.path, bId));
        await support(a).create(recursive: true);
        await docs(a).create(recursive: true);
        final source = File(
          p.join(
            support(a).path,
            'imports',
            iId,
            video ? 'clip.mp4' : 'project.prproj',
          ),
        );
        await source.parent.create(recursive: true);
        if (video) {
          await generate(source);
        } else {
          await source.writeAsString('Synthetic project, never account data.');
        }
        final digest = await sha256File(source),
            beforeInode = await inode(source),
            bytes = await source.length();
        final facts = <String, Object?>{
          'schemaVersion': 1,
          'kind': 'sharedFile',
          'displayName': p.basename(source.path),
          if (video)
            telegramVideoPresentationKey: TelegramVideoPresentation(
              sourceBytes: bytes,
              sourceSha256: digest,
              width: 64,
              height: 48,
              durationSeconds: 1,
            ).toJson(),
        };
        // A stable synthetic account owner is distinct from its media container.
        final peerRoot = Directory(
          p.join(root.path, 'synthetic-account-owner'),
        );
        final hostA = TestTdHost(peerRoot)..denyLink = true;
        final accountA = await openTestAccount(hostA, TestSecrets());
        final workA = Directory(p.join(support(a).path, 'telegram-work', wId));
        final providerA = TelegramStorageProvider(
          id: wId,
          account: accountA,
          chatId: -100100,
          workDirectory: workA,
        );
        final key = 'shared-files/$iId/${p.basename(source.path)}';
        await expectLater(
          providerA.upload(
            sourcePath: source.path,
            key: key,
            cancellation: CancellationToken(),
            onProgress: (_) {},
            metadata: facts,
          ),
          throwsA(isA<ProviderFailure>()),
        );
        expect(hostA.cloud.messages, hasLength(1));
        final plan = workA.listSync().whereType<File>().singleWhere(
          (f) => p.basename(f.path).startsWith('Publication-'),
        );
        final rawPlan = await plan.readAsString(),
            body = jsonDecode(await plan.readAsString()) as Map;
        expect(body['indexProof'], isNotNull);
        expect(body['mediaProof'], isNull);
        final indexBytes = List<int>.from(hostA.cloud.bytes.values.single);
        await accountA.close();
        final queue = TransferDatabase.open(
          p.join(support(a).path, 'transfers.sqlite'),
        );
        final job = queue.enqueue(
          id: 'same-job',
          providerId: wId,
          direction: TransferDirection.upload,
          localPath: source.path,
          remoteKey: key,
          metadata: facts,
        );
        queue.setStatus(job.id, TransferStatus.paused);
        final terminalUpload = queue.enqueue(
          id: 'old-completed',
          providerId: wId,
          direction: TransferDirection.upload,
          localPath: source.path,
          remoteKey: key,
          metadata: facts,
        );
        queue.setStatus(terminalUpload.id, TransferStatus.completed);
        final cached = File(
          p.join(
            support(a).path,
            'shared-files',
            wId,
            sha256.convert(utf8.encode(key)).toString(),
            p.basename(source.path),
          ),
        );
        await cached.parent.create(recursive: true);
        await source.copy(cached.path);
        final cachedInode = await inode(cached);
        final terminalDownload = queue.enqueue(
          id: 'old-download',
          providerId: wId,
          direction: TransferDirection.download,
          localPath: cached.path,
          remoteKey: key,
        );
        final priorRemote = RemoteFile(
          providerId: wId,
          key: key,
          bytes: bytes,
          sha256: digest,
          createdUtc: DateTime.utc(2026),
          metadata: Map<String, Object?>.from(facts)
            ..remove(telegramVideoPresentationKey),
        );
        queue.setStatus(
          terminalDownload.id,
          TransferStatus.completed,
          remote: priorRemote,
        );
        queue.close();
        final db = StudioDatabase.open(
          p.join(support(a).path, 'metadata.sqlite'),
        );
        db.saveWorkspace(
          WorkspaceRecord(
            id: wId,
            name: 'Synthetic QA',
            storageProviderId: 'telegram',
            storageDestinationId: '-100100',
            autoShare: false,
          ),
        );
        db.writeSetting('workspaceId', wId);
        db.writeSetting(
          'imported.${sha256.convert(utf8.encode('old-download'))}',
          true,
        );
        File? segment;
        String? segmentInode;
        if (video) {
          segment = File(
            p.join(support(a).path, 'recordings', rId, 'Part000.mp4'),
          );
          await segment.parent.create(recursive: true);
          await source.copy(segment.path);
          segmentInode = await inode(segment);
          db.beginRecording(
            RecordingRecord(
              id: rId,
              workspaceId: wId,
              creatorName: 'Synthetic',
              sourceName: 'Generated',
              startUtc: DateTime.utc(2026),
              width: 64,
              height: 48,
              fps: 30,
              videoCodec: 'h264',
            ),
          );
          await db.addReadySegment(
            SegmentRecord(
              id: 'segment-0',
              recordingId: rId,
              sequence: 0,
              path: segment.path,
              startOffsetUs: 0,
              endOffsetUs: 1000000,
              sizeBytes: bytes,
              sha256: digest,
            ),
          );
          db.markCaptureComplete(
            rId,
            expectedSegmentCount: 1,
            endUtc: DateTime.utc(2026).add(const Duration(seconds: 1)),
          );
        }
        final now = DateTime.utc(2026).toIso8601String();
        db.writeSetting('sharedVideoPreparations', [
          {
            'schemaVersion': 1,
            'id': planId,
            'workspaceId': wId,
            'storageProviderId': 'telegram',
            'storageDestinationId': '-100100',
            'destinationPath': null,
            'path': source.path,
            'maximumBytes': 65536,
            'bytes': bytes,
            'modifiedUtc': (await source.stat()).modified
                .toUtc()
                .toIso8601String(),
            'sha256': digest,
            'state': 'interrupted',
          },
        ]);
        db.writeSetting('editingRequests', [
          {
            'schemaVersion': 1,
            'id': planId,
            'workspaceId': wId,
            'recordingIds': [rId],
            'destination': p.join(docs(a).path, 'Exports'),
            'createdUtc': now,
            'updatedUtc': now,
            'children': <String, String>{},
            'state': 'interrupted',
          },
        ]);
        db.close();
        final rawDB = sqlite3.open(p.join(support(a).path, 'transfers.sqlite'));
        final metadataBefore = rawDB
            .select(
              "SELECT metadata_json FROM transfer_jobs WHERE id='same-job'",
            )
            .single['metadata_json'];
        rawDB.close();
        await a.rename(b.path);
        final moved = File(
          p.join(support(b).path, 'imports', iId, p.basename(source.path)),
        );
        expect(await inode(moved), beforeInode);
        expect(await sha256File(moved), digest);
        File? keptOriginal;
        if (changed) {
          keptOriginal = await moved.rename('${moved.path}.preserved');
          await File(moved.path).writeAsBytes(List<int>.filled(bytes, 65));
        }
        if (unbound) {
          await File(
            p.join(
              support(b).path,
              'telegram-work',
              wId,
              p.basename(plan.path),
            ),
          ).rename(
            p.join(
              support(b).path,
              'telegram-work',
              wId,
              'PreservedOriginalPlan.json',
            ),
          );
        }
        final hostB = TestTdHost(peerRoot, cloud: hostA.cloud);
        final accountB = await openTestAccount(hostB, TestSecrets());
        final workB = Directory(p.join(support(b).path, 'telegram-work', wId));
        final model = WorkspaceController(
          applicationDirectory: support(b),
          managedSandboxPathsFactory: (directory) =>
              ManagedSandboxPaths(support: directory, documents: docs(b)),
          accountConnectionsFactory: (directory, db) => AccountConnections(
            support: directory,
            readSetting: db.readSetting,
            writeSetting: db.writeSetting,
          )..telegram = accountB,
          recordingEngineFactory: (_) => UnsupportedRecordingEngine(),
        );
        try {
          await model.initialize();
          expect(model.initializationFailed, false, reason: model.error);
          expect(
            model.jobs
                .where((job) => job.id != 'same-job')
                .map((job) => job.status),
            everyElement(TransferStatus.completed),
          );
          expect(
            model.database!.readSetting(
              model.importErrorMarker('old-download'),
            ),
            isNull,
          );
          expect(
            model.connections!.telegramProvider(wId, -100100),
            isA<RelocatedUploadProvider>(),
          );
          expect(
            model.jobs.singleWhere((job) => job.id == 'same-job').status,
            TransferStatus.paused,
          );
          expect(
            model.jobs.singleWhere((job) => job.id == 'same-job').localPath,
            moved.path,
          );
          expect(
            model.jobs.singleWhere((job) => job.id == 'same-job').remoteKey,
            key,
          );
          expect(
            jsonEncode(
              model.jobs.singleWhere((job) => job.id == 'same-job').metadata,
            ),
            jsonEncode(facts),
          );
          final reopened = sqlite3.open(
            p.join(support(b).path, 'transfers.sqlite'),
          );
          expect(
            reopened
                .select(
                  "SELECT metadata_json FROM transfer_jobs WHERE id='same-job'",
                )
                .single['metadata_json'],
            metadataBefore,
          );
          reopened.close();
          final movedPlan = File(p.join(workB.path, p.basename(plan.path)));
          if (!unbound) expect(await movedPlan.readAsString(), rawPlan);
          expect(model.recoverableSharedVideos.single['path'], moved.path);
          expect(
            model.recoverableEditingRequests.single['destination'],
            p.join(docs(b).path, 'Exports'),
          );
          if (mode == 'unhashed-plan' || mode == 'hashed-plan') {
            final saved =
                (model.database!.readSetting('sharedVideoPreparations') as List)
                        .single
                    as Map;
            expect(
              saved['path'],
              source.path,
              reason: 'Projection must not rewrite an unproved persisted path.',
            );
            model.database!.writeSetting('sharedVideoPreparations', [
              {
                ...saved,
                'sha256': mode == 'unhashed-plan' ? null : saved['sha256'],
              },
            ]);
            final oldStat = await moved.stat();
            final kept = await moved.rename('${moved.path}.known-original');
            await moved.writeAsBytes(List<int>.filled(bytes, 65));
            await moved.setLastModified(oldStat.modified);
            expect((await moved.stat()).modified, oldStat.modified);
            await expectLater(
              model.resumeSharedVideo(planId),
              throwsA(isA<StateError>()),
            );
            expect(hostB.cloud.messages, hasLength(1));
            expect(await movedPlan.readAsString(), rawPlan);
            expect(await inode(kept), beforeInode);
            expect(await sha256File(kept), digest);
            return;
          }
          model.transfers!.resume(job.id);
          if (changed || unbound) {
            await expectLater(
              model.transfers!.awaitCompleted([
                job.id,
              ], timeout: const Duration(seconds: 10)),
              throwsA(isA<TransferWaitFailure>()),
            );
            expect(
              model.jobs.singleWhere((job) => job.id == 'same-job').status,
              TransferStatus.failed,
            );
            expect(
              hostB.cloud.messages,
              hasLength(1),
              reason:
                  'No second details or media send on ambiguous/changed source.',
            );
            final preserved = File(
              p.join(
                workB.path,
                unbound ? 'PreservedOriginalPlan.json' : p.basename(plan.path),
              ),
            );
            expect(await preserved.readAsString(), rawPlan);
            final original = keptOriginal ?? moved;
            expect(await inode(original), beforeInode);
            expect(await sha256File(original), digest);
            return;
          }
          await model.transfers!.awaitCompleted([
            job.id,
          ], timeout: const Duration(seconds: 10));
          final complete = jsonDecode(await movedPlan.readAsString()) as Map;
          for (final field in [
            'token',
            'publicationId',
            'file',
            'metadataHash',
            'video',
            'indexSha256',
            'indexBytes',
            'indexProof',
          ]) {
            expect(
              jsonEncode(complete[field]),
              jsonEncode(body[field]),
              reason: field,
            );
          }
          expect(hostB.cloud.messages, hasLength(2));
          expect(
            hostB.cloud.bytes.values.any(
              (v) => jsonEncode(v) == jsonEncode(indexBytes),
            ),
            true,
          );
          expect(
            (hostB.cloud.messages.values.last['content'] as Map)['@type'],
            video ? 'messageVideo' : 'messageDocument',
          );
          final completedJob = model.jobs.singleWhere(
            (job) => job.id == 'same-job',
          );
          final jobCountBeforeCachedRead = model.jobs.length;
          final cachedResult = await model.downloadSharedFile(
            completedJob.remoteFile!,
          );
          expect(
            cachedResult,
            p.join(
              support(b).path,
              'shared-files',
              wId,
              sha256.convert(utf8.encode(key)).toString(),
              p.basename(source.path),
            ),
          );
          expect(
            model.jobs.length,
            jobCountBeforeCachedRead,
            reason: 'A valid moved cache is reused without a new transfer.',
          );
          expect(await inode(File(cachedResult)), cachedInode);
          expect(await sha256File(File(cachedResult)), digest);
          if (video) {
            final resolved = model.database!.segments(rId).single;
            expect(
              resolved.path,
              p.join(support(b).path, 'recordings', rId, 'Part000.mp4'),
            );
            expect(await inode(File(resolved.path)), segmentInode);
            final output = await model.prepareSelectionForEditing({
              rId,
            }, p.join(docs(b).path, 'Exports'));
            final files = Directory(output)
                .listSync(recursive: true)
                .whereType<File>()
                .where((f) => p.extension(f.path) == '.mp4')
                .toList();
            expect(files, isNotEmpty);
            for (final f in files) {
              await const MediaToolchain(
                timeout: Duration(seconds: 10),
              ).run('ffmpeg', [
                '-nostdin',
                '-v',
                'error',
                '-xerror',
                '-err_detect',
                'explode',
                '-i',
                f.path,
                '-map',
                '0',
                '-f',
                'null',
                '-',
              ]);
            }
            expect(await sha256File(File(resolved.path)), digest);
          }
          expect(await inode(moved), beforeInode);
          expect(await sha256File(moved), digest);
        } finally {
          await model.shutdown();
          model.dispose();
          await accountB.close();
          await root.delete(recursive: true);
        }
      },
      skip: Platform.isWindows,
      timeout: const Timeout(Duration(seconds: 45)),
    );
  }
}
