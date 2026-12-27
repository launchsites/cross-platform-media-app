import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:studio_app/upload_cleanup.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_storage/studio_storage.dart';

void main() {
  test('desktop recovery requires a complete distinct local OBS journal', () {
    final root = Directory('captures').absolute;
    final file = File(p.join(root.path, 'obs', 'game.mkv')).absolute;
    final entry = {
      'path': file.path,
      'root': file.parent.path,
      'sizeBytes': 30,
      'sha256': 'a' * 64,
    };
    expect(obsRecoveryFiles(root, [entry], 1)!.single.path, file.path);
    expect(obsRecoveryFiles(root, [entry], 2), isNull);
    expect(obsRecoveryFiles(root, [entry, entry], 2), isNull);
    expect(
      obsRecoveryFiles(root, [
        {...entry, 'sha256': 'bad'},
      ], 1),
      isNull,
    );
    final outside = File(p.join(root.path, 'export', 'game.mkv')).absolute;
    expect(
      obsRecoveryFiles(root, [
        {...entry, 'path': outside.path, 'root': outside.parent.path},
      ], 1),
      isNull,
    );
  });
  final now = DateTime.utc(2026);
  final part = SegmentRecord(
    id: 'segment',
    recordingId: 'game',
    sequence: 0,
    path: File('game/Part001.mp4').absolute.path,
    startOffsetUs: 0,
    endOffsetUs: 1000000,
    sizeBytes: 3,
    sha256: 'a' * 64,
  );
  const key = 'game/Part000.mp4';
  const manifest = 'game/Recording Manifest.json';
  RemoteFile file(String name, {String? hash}) => RemoteFile(
    providerId: 'channel',
    key: name,
    bytes: 3,
    sha256: hash ?? part.sha256,
    createdUtc: now,
  );
  TransferJob job(
    String name, {
    TransferStatus state = TransferStatus.completed,
    String? hash,
    DateTime? finished,
    String? transferId,
    TransferDirection direction = TransferDirection.upload,
  }) => TransferJob(
    id: transferId ?? name,
    providerId: 'channel',
    direction: direction,
    localPath: part.path,
    remoteKey: name,
    status: state,
    transferredBytes: 3,
    totalBytes: 3,
    bytesPerSecond: 0,
    attempts: 1,
    createdUtc: now,
    updatedUtc: finished ?? now,
    nextAttemptUtc: null,
    metadata: const {},
    remoteFile: file(name, hash: hash),
  );
  test(
    'receipt reuse needs the correct digest, workspace, file and completion time',
    () async {
      final dir = await Directory.systemTemp.createTemp();
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/Part001.mp4');
      await file.writeAsBytes([1, 2, 3]);
      final after = DateTime.now().toUtc().add(const Duration(seconds: 3));
      Future<FileStat?> check({
        String provider = 'channel',
        String? hash,
        DateTime? at,
        TransferStatus status = TransferStatus.completed,
      }) => uploadedPartSnapshot(
        part: part,
        path: file.path,
        provider: provider,
        jobs: [
          job(
            key,
            transferId: part.id,
            finished: at ?? after,
            hash: hash,
            state: status,
          ),
        ],
      );
      expect(await check(), isNotNull);
      expect(await check(provider: 'other'), isNull);
      expect(await check(hash: 'b' * 64), isNull);
      expect(await check(at: DateTime.utc(2001)), isNull);
      expect(await check(status: TransferStatus.waiting), isNull);
      await file.writeAsBytes([1, 2]);
      expect(await check(), isNull);
    },
  );
  test(
    'only completed downloads in the same gallery with intact receipts qualify',
    () {
      const voice = 'shared-files/session/Voices.wav';
      final remote = file(voice);
      final cached = job(voice, direction: TransferDirection.download);
      expect(replaceableSharedDownload(cached, remote, 'channel'), isTrue);
      expect(replaceableSharedDownload(job(voice), remote, 'channel'), isFalse);
      expect(replaceableSharedDownload(cached, remote, 'elsewhere'), isFalse);
      expect(
        replaceableSharedDownload(
          cached,
          file(voice, hash: 'b' * 64),
          'channel',
        ),
        isFalse,
      );
      expect(
        replaceableSharedDownload(
          job(
            voice,
            state: TransferStatus.paused,
            direction: TransferDirection.download,
          ),
          remote,
          'channel',
        ),
        isFalse,
      );
      expect(
        replaceableSharedDownload(
          cached,
          RemoteFile(
            providerId: 'channel',
            key: voice,
            bytes: 3,
            sha256: part.sha256,
            createdUtc: now,
            metadata: const {'studioGift': true},
          ),
          'channel',
        ),
        isFalse,
      );
    },
  );
  bool eligible(List<TransferJob> jobs, {bool complete = true}) =>
      verifiedUpload(
        remote: RemoteRecording(
          id: 'game',
          creatorName: 'test',
          sourceName: 'test',
          startUtc: now,
          endUtc: now.add(const Duration(seconds: 1)),
          width: 1280,
          height: 720,
          fps: 60,
          hasGaps: false,
          isComplete: complete,
          captureComplete: true,
          expectedSegmentCount: 1,
          segments: [
            RemoteSegment(
              id: 'segment',
              recordingId: 'game',
              sequence: 0,
              startOffsetUs: 0,
              endOffsetUs: 1000000,
              sizeBytes: 3,
              sha256: part.sha256,
              remoteFile: file(key),
            ),
          ],
        ),
        parts: [part],
        jobs: jobs,
        provider: 'channel',
      );
  test(
    'only completed matching receipts and complete online manifests qualify',
    () {
      expect(
        eligible([
          job(key),
          job(manifest),
          job('other/Part000.mp4', state: TransferStatus.waiting),
        ]),
        isTrue,
      );
      expect(eligible([job(key)]), isFalse);
      expect(eligible([job(key), job(manifest)], complete: false), isFalse);
      expect(eligible([job(key, hash: 'b' * 64), job(manifest)]), isFalse);
      for (final state in [
        TransferStatus.waiting,
        TransferStatus.paused,
        TransferStatus.failed,
        TransferStatus.uploading,
      ]) {
        expect(eligible([job(key, state: state), job(manifest)]), isFalse);
      }
    },
  );
  test(
    'closed recovery file needs matching local journal and timing',
    () async {
      final tmp = await Directory.systemTemp.createTemp('storage-test');
      addTearDown(() => tmp.delete(recursive: true));
      final folder = await Directory(p.join(tmp.path, 'game')).create();
      final path = p.join(folder.path, 'Part001.mp4');
      final source = await File(
        p.join(folder.path, 'Part001.fragmented.mp4'),
      ).writeAsBytes([1, 2, 3]);
      final journal = File('${source.path}.json');
      expect(await recoveryCopy(path, part), isNull);
      final j = {
        'file': 'Part001.fragmented.mp4.partial',
        'schemaVersion': 1,
        'sequence': 1,
        'committedBytes': 3,
        'startSeconds': 0,
        'endSeconds': 1,
      };
      await journal.writeAsString(jsonEncode(j));
      expect((await recoveryCopy(path, part))?.path, source.path);
      for (final change in [
        {'sequence': 2},
        {'committedBytes': 2},
        {'endSeconds': 3},
        {'file': 'other'},
      ]) {
        await journal.writeAsString(jsonEncode({...j, ...change}));
        expect(await recoveryCopy(path, part), isNull);
      }
      expect(await source.readAsBytes(), [1, 2, 3]);
    },
  );
}
