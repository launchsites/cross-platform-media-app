import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_storage/studio_storage.dart';

/// Real SQLite, folder transfers and FFmpeg media validation. No recording
/// engine or storage implementation is substituted in these integration checks.
final class IngestionHarness {
  IngestionHarness._(this.root, this.model, this.provider);
  final Directory root;
  final WorkspaceController model;
  final LocalFolderProvider provider;

  static Future<IngestionHarness> open(Directory root) async {
    final remote = Directory(p.join(root.path, 'shared'));
    final downloads = Directory(p.join(root.path, 'downloads'));
    await remote.create(recursive: true);
    await downloads.create(recursive: true);
    final db = StudioDatabase.open(p.join(root.path, 'metadata.sqlite'));
    final transferDb = TransferDatabase.open(
      p.join(root.path, 'transfers.sqlite'),
    );
    final workspace = WorkspaceRecord(
      id: 'workspace-1',
      name: 'Friends',
      destinationPath: remote.path,
    );
    db.saveWorkspace(workspace);
    final provider = LocalFolderProvider(id: workspace.id, root: remote);
    final queue = TransferQueue(
      database: transferDb,
      providers: {workspace.id: provider},
    );
    queue.recoverInterrupted();
    queue.start();
    final model =
        WorkspaceController(
            ffmpegExecutable: 'ffmpeg',
            ffprobeExecutable: 'ffprobe',
          )
          ..database = db
          ..transferDatabase = transferDb
          ..transfers = queue
          ..workspace = workspace
          ..support = root
          ..loading = false;
    return IngestionHarness._(root, model, provider);
  }

  Future<RemoteFile> publish(
    File source, {
    String recordingId = 'recording-1',
    int sequence = 0,
    String creator = 'Player',
    bool validMetadata = true,
    Map<String, Object?> recordChanges = const {},
    Map<String, Object?> segmentChanges = const {},
  }) async {
    final size = await source.length();
    final digest = await sha256File(source);
    return provider.upload(
      sourcePath: source.path,
      key: '$recordingId/part-$sequence.mp4',
      cancellation: CancellationToken(),
      onProgress: (_) {},
      metadata: validMetadata
          ? {
              'schemaVersion': 1,
              'recording': {
                ...RecordingRecord(
                  id: recordingId,
                  workspaceId: 'remote-workspace',
                  creatorName: creator,
                  sourceName: 'Gameplay',
                  startUtc: DateTime.utc(2026, 12, 2, 16),
                  width: 64,
                  height: 64,
                  fps: 30,
                ).toJson(),
                ...recordChanges,
              },
              'segment': {
                'id': '$recordingId-$sequence',
                'recordingId': recordingId,
                'sequence': sequence,
                'path': 'part-$sequence.mp4',
                'startOffsetUs': sequence * 200000,
                'endOffsetUs': (sequence + 1) * 200000,
                'sizeBytes': size,
                'sha256': digest,
                ...segmentChanges,
              },
            }
          : {'schemaVersion': 99, 'recording': 'invalid'},
    );
  }

  Future<TransferJob> download(RemoteFile remote, {String? jobId}) async {
    final id = jobId ?? 'download-${remote.key.replaceAll('/', '-')}';
    model.transfers!.enqueueDownload(
      id: id,
      providerId: provider.id,
      remoteKey: remote.key,
      destinationPath: p.join(
        root.path,
        'downloads',
        '${model.importMarker(id)}.mp4',
      ),
      expectedFile: remote,
    );
    final deadline = DateTime.now().add(const Duration(seconds: 15));
    while (DateTime.now().isBefore(deadline)) {
      final job = model.jobs.firstWhere((job) => job.id == id);
      if (job.terminal) {
        expect(job.status, TransferStatus.completed, reason: job.error);
        return job;
      }
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    throw StateError(
      'The real folder transfer did not complete within 15 seconds.',
    );
  }

  Future<void> close() async {
    await model.shutdown();
    model.dispose();
  }
}

void main() {
  late Directory fixtureDirectory;
  late File fixture;
  late Directory root;
  late IngestionHarness harness;
  setUpAll(() async {
    fixtureDirectory = await Directory.systemTemp.createTemp(
      'studio-ingestion-fixture-',
    );
    fixture = File(p.join(fixtureDirectory.path, 'known.mp4'));
    final generated = await Process.run('ffmpeg', [
      '-v',
      'error',
      '-nostdin',
      '-n',
      '-f',
      'lavfi',
      '-i',
      'testsrc2=size=64x64:rate=30:duration=0.2',
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=440:sample_rate=48000:duration=0.2',
      '-c:v',
      'libx264',
      '-threads',
      '1',
      '-preset',
      'ultrafast',
      '-pix_fmt',
      'yuv420p',
      '-c:a',
      'aac',
      '-shortest',
      fixture.path,
    ], runInShell: false);
    expect(generated.exitCode, 0, reason: generated.stderr.toString());
    expect(await fixture.length(), greaterThan(0));
  });
  tearDownAll(() async {
    await fixtureDirectory.delete(recursive: true);
  });
  setUp(() async {
    root = await Directory.systemTemp.createTemp('studio-ingestion-');
    harness = await IngestionHarness.open(root);
  });
  tearDown(() async {
    await harness.close();
    await root.delete(recursive: true);
  });

  test('two downloaded parts extend one completed logical recording', () async {
    final first = await harness.download(await harness.publish(fixture));
    await harness.model.reconcileDownloads();
    final db = harness.model.database!;
    expect(db.recordings().single.status, 'completed');
    expect(
      db.recordings().single.endUtc,
      DateTime.utc(2026, 12, 2, 16).add(const Duration(microseconds: 200000)),
    );
    final second = await harness.download(
      await harness.publish(fixture, sequence: 1),
    );
    await harness.model.reconcileDownloads();
    expect(db.recordings(), hasLength(1));
    expect(db.segments('recording-1').map((segment) => segment.sequence), [
      0,
      1,
    ]);
    expect(
      db.recordings().single.endUtc,
      DateTime.utc(2026, 12, 2, 16).add(const Duration(microseconds: 400000)),
    );
    expect(db.readSetting(harness.model.importMarker(first.id)), isTrue);
    expect(db.readSetting(harness.model.importMarker(second.id)), isTrue);
  });

  test(
    'completed ingestion markers survive reopening without duplicate media',
    () async {
      final job = await harness.download(
        await harness.publish(fixture),
        jobId: 'download-${'x' * 180}',
      );
      await harness.model.reconcileDownloads();
      final original = harness.model.database!.segments('recording-1').single;
      final modified = await File(original.path).lastModified();
      await harness.close();
      harness = await IngestionHarness.open(root);
      await harness.model.reconcileDownloads();
      expect(harness.model.database!.segments('recording-1'), hasLength(1));
      expect(
        harness.model.database!.readSetting(harness.model.importMarker(job.id)),
        isTrue,
      );
      expect(await File(original.path).lastModified(), modified);
      expect(await sha256File(File(original.path)), original.sha256);
    },
  );

  test(
    'unsupported completed metadata cannot block a following valid download',
    () async {
      final bad = await harness.download(
        await harness.publish(
          fixture,
          recordingId: 'bad-recording',
          validMetadata: false,
        ),
      );
      final good = await harness.download(
        await harness.publish(fixture, recordingId: 'good-recording'),
      );
      await harness.model.reconcileDownloads();
      final db = harness.model.database!;
      expect(db.recording('bad-recording'), isNull);
      expect(
        db.readSetting(harness.model.importErrorMarker(bad.id)),
        isNotNull,
      );
      expect(db.recording('good-recording')!.status, 'completed');
      expect(db.readSetting(harness.model.importMarker(good.id)), isTrue);
      expect(await File(bad.localPath).exists(), isTrue);
      expect(await File(good.localPath).exists(), isTrue);
    },
  );

  test(
    'redownloading missing footage repairs its local path without duplication',
    () async {
      final remote = await harness.publish(fixture);
      await harness.download(remote);
      await harness.model.reconcileDownloads();
      final before = harness.model.database!.segments('recording-1').single;
      await File(before.path).delete();
      final restored = await harness.download(remote, jobId: 'restored-file');
      await harness.model.reconcileDownloads();
      final segments = harness.model.database!.segments('recording-1');
      expect(segments, hasLength(1));
      expect(segments.single.path, restored.localPath);
      expect(segments.single.sha256, before.sha256);
      expect(
        harness.model.database!.readSetting(
          harness.model.importMarker(restored.id),
        ),
        isTrue,
      );
      expect(await sha256File(File(restored.localPath)), before.sha256);
    },
  );

  test(
    'conflicting recording identity preserves the original library entry',
    () async {
      await harness.download(await harness.publish(fixture));
      await harness.model.reconcileDownloads();
      final original = harness.model.database!.segments('recording-1').single;
      final conflict = await harness.download(
        await harness.publish(
          fixture,
          sequence: 1,
          creator: 'Different creator',
        ),
      );
      await harness.model.reconcileDownloads();
      final db = harness.model.database!;
      expect(db.recording('recording-1')!.creatorName, 'Player');
      expect(db.segments('recording-1'), hasLength(1));
      expect(db.segments('recording-1').single.sha256, original.sha256);
      expect(
        db.readSetting(harness.model.importErrorMarker(conflict.id)),
        isNotNull,
      );
      expect(await File(conflict.localPath).exists(), isTrue);
      expect(await sha256File(File(original.path)), original.sha256);
    },
  );
  test(
    'actual resolution frame rate and presentation duration override untrusted metadata while a valid recording still imports',
    () async {
      final bad = <TransferJob>[];
      bad.add(
        await harness.download(
          await harness.publish(
            fixture,
            recordingId: 'wrong-dimensions',
            recordChanges: {'width': 128},
          ),
        ),
      );
      bad.add(
        await harness.download(
          await harness.publish(
            fixture,
            recordingId: 'wrong-frame-rate',
            recordChanges: {'fps': 60},
          ),
        ),
      );
      bad.add(
        await harness.download(
          await harness.publish(
            fixture,
            recordingId: 'wrong-duration',
            segmentChanges: {'endOffsetUs': 1000000},
          ),
        ),
      );
      final good = await harness.download(
        await harness.publish(fixture, recordingId: 'verified-good'),
      );
      await harness.model.reconcileDownloads();
      final db = harness.model.database!;
      for (final job in bad) {
        final id =
            (job.remoteFile!.metadata['recording'] as Map)['id'] as String;
        expect(db.recording(id), isNull);
        expect(
          db.readSetting(harness.model.importErrorMarker(job.id)),
          isNotNull,
        );
        expect(db.readSetting(harness.model.importMarker(job.id)), isNot(true));
        expect(
          await File(job.localPath).exists(),
          isTrue,
          reason: 'Rejected footage is retained for recovery.',
        );
      }
      expect(db.recording('verified-good')!.status, 'completed');
      expect(db.readSetting(harness.model.importMarker(good.id)), isTrue);
    },
  );

  test(
    'a different container renamed MP4 is retained but rejected without blocking the next genuine MP4',
    () async {
      final disguised = File(p.join(root.path, 'disguised.mp4'));
      final remux = await Process.run('ffmpeg', [
        '-v',
        'error',
        '-nostdin',
        '-n',
        '-i',
        fixture.path,
        '-map',
        '0',
        '-c',
        'copy',
        '-f',
        'matroska',
        disguised.path,
      ], runInShell: false);
      expect(remux.exitCode, 0, reason: remux.stderr.toString());
      final rejected = await harness.download(
        await harness.publish(disguised, recordingId: 'wrong-container'),
      );
      final good = await harness.download(
        await harness.publish(fixture, recordingId: 'real-mp4'),
      );
      await harness.model.reconcileDownloads();
      final db = harness.model.database!;
      expect(db.recording('wrong-container'), isNull);
      expect(
        db.readSetting(harness.model.importErrorMarker(rejected.id)),
        isNotNull,
      );
      expect(await File(rejected.localPath).exists(), isTrue);
      expect(db.recording('real-mp4')!.status, 'completed');
      expect(db.readSetting(harness.model.importMarker(good.id)), isTrue);
    },
  );
}
