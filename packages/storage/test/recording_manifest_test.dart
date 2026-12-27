import 'dart:convert';
import 'dart:io';

import 'package:studio_storage/studio_storage.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late LocalFolderProvider provider;
  late TransferDatabase database;
  late TransferQueue queue;
  late File media;
  final recording = <String, Object?>{
    'id': 'session-a',
    'workspaceId': 'remote-workspace',
    'creatorId': '11111111-1111-4111-8111-111111111111',
    'deviceId': '22222222-2222-4222-8222-222222222222',
    'creatorName': 'Player',
    'sourceName': 'Gameplay',
    'startUtc': '2026-12-02T23:59:59.000Z',
    'endUtc': '2026-12-03T00:00:01.000Z',
    'width': 1920,
    'height': 1080,
    'fps': 60,
    'captureComplete': true,
  };
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('studio-final-manifest-');
    provider = LocalFolderProvider(
      id: 'folder',
      root: await Directory('${directory.path}/remote').create(),
    );
    database = TransferDatabase.open('${directory.path}/queue.sqlite');
    queue = TransferQueue(
      database: database,
      providers: {provider.id: provider},
    );
    media = await File(
      '${directory.path}/segment.mp4',
    ).writeAsBytes([1, 2, 3, 4]);
  });
  tearDown(() async {
    await queue.close();
    database.close();
    await directory.delete(recursive: true);
  });
  Future<ExpectedRemoteSegment> part(int sequence) async {
    final wanted = ExpectedRemoteSegment(
      id: 'session-a-$sequence',
      recordingId: 'session-a',
      sequence: sequence,
      startOffsetUs: (sequence - 1) * 1000000,
      endOffsetUs: sequence * 1000000,
      sizeBytes: 4,
      sha256: await sha256File(media),
    );
    await provider.upload(
      sourcePath: media.path,
      key: 'session-a/Part$sequence.mp4',
      cancellation: CancellationToken(),
      onProgress: (_) {},
      metadata: {
        'schemaVersion': 1,
        'recording': recording,
        'segment': {...wanted.toJson(), 'path': 'Part$sequence.mp4'},
      },
    );
    return wanted;
  }

  test(
    'highlight recovery requires both the queued batch and the file digest',
    () async {
      final batch = {'version': 1, 'marks': []};
      await media.writeAsString(jsonEncode(batch));
      final hash = await sha256File(media);
      bool check(Map data) => verifiedHighlightBatch(
        path: '/dir/$hash/Highlights.json',
        key: 'shared-files/$hash/Highlights.json',
        metadata: {
          'schemaVersion': 1,
          'kind': 'sharedFile',
          'displayName': 'Highlights.json',
          'studioClips': data,
        },
        digest: hash,
        bytes: media.lengthSync(),
      );
      expect(check(batch), isTrue);
      expect(
        check({
          'version': 1,
          'marks': [1],
        }),
        isFalse,
      );
    },
  );

  test('relocation accepts only the exact queued final manifest', () async {
    final m = RecordingFinalManifest(
      recording: recording,
      expectedSegments: [await part(1)],
      captureComplete: true,
      finalEndOffsetUs: 1000000,
    );
    final f = File(
      '${directory.path}/session-a/Shared Recording Manifest.json',
    );
    await f.parent.create();
    await f.writeAsString(jsonEncode(m.toJson()));
    Future<RecordingFinalManifest?> check({String? path, String? key}) async =>
        RecordingFinalManifest.verifiedCopy(
          path: path ?? f.path,
          key: key ?? 'session-a/Recording Manifest.json',
          metadata: m.toJson(),
          digest: await sha256File(f),
          bytes: await f.length(),
        );
    expect((await check())?.id, m.id);
    expect(await check(key: 'other/Recording Manifest.json'), isNull);
    expect(await check(path: 'other/Shared Recording Manifest.json'), isNull);
    await f.writeAsString(
      jsonEncode(m.toJson()).replaceFirst('Player', 'Change'),
    );
    expect(await check(), isNull);
  });

  Future<void> publish(
    List<ExpectedRemoteSegment> parts, {
    bool captureComplete = true,
  }) async {
    final manifest = RecordingFinalManifest(
      recording: recording,
      expectedSegments: parts,
      captureComplete: captureComplete,
      finalEndOffsetUs: parts.last.endOffsetUs,
    );
    final job = await manifest.enqueueUpload(
      queue: queue,
      providerId: provider.id,
      localFile: File('${directory.path}/final-manifest.json'),
    );
    queue.start();
    await queue.awaitCompleted([job.id]);
  }

  test(
    'contiguous prefix is not declared complete without an authoritative final manifest',
    () async {
      await part(1);
      final result = await RemoteRecordingIndex(provider).scan();
      expect(result.recordings.single.hasGaps, isFalse);
      expect(result.recordings.single.isComplete, isFalse);
    },
  );
  test(
    'final manifest confirms all expected parts and preserves participant device identities across midnight',
    () async {
      final one = await part(1), two = await part(2);
      await publish([one, two]);
      final result = await RemoteRecordingIndex(provider).scan();
      final found = result.recordings.single;
      expect(found.isComplete, isTrue);
      expect(found.captureComplete, isTrue);
      expect(found.expectedSegmentCount, 2);
      expect(found.creatorId, '11111111-1111-4111-8111-111111111111');
      expect(found.deviceId, '22222222-2222-4222-8222-222222222222');
      expect(found.endUtc, DateTime.utc(2026, 12, 3, 0, 0, 1));
      expect(found.duration, const Duration(seconds: 2));
    },
  );
  test(
    'deleted final part is detected rather than treating remaining prefix as complete',
    () async {
      final one = await part(1), two = await part(2);
      await publish([one, two]);
      await File('${provider.root.path}/session-a/Part2.mp4').delete();
      final found = (await RemoteRecordingIndex(
        provider,
      ).scan()).recordings.single;
      expect(found.missingSegmentSequences, [2]);
      expect(found.hasGaps, isTrue);
      expect(found.isComplete, isFalse);
    },
  );
  test(
    'manifest-only recording still reports all unavailable expected files',
    () async {
      final one = await part(1);
      await publish([one]);
      await File('${provider.root.path}/session-a/Part1.mp4').delete();
      final found = (await RemoteRecordingIndex(
        provider,
      ).scan()).recordings.single;
      expect(found.segments, isEmpty);
      expect(found.missingSegmentSequences, [1]);
      expect(found.isComplete, isFalse);
    },
  );
  test('removing final manifest returns completion to unknown', () async {
    final one = await part(1);
    await publish([one]);
    await File(
      '${provider.root.path}/session-a/Recording Manifest.json',
    ).delete();
    final found = (await RemoteRecordingIndex(
      provider,
    ).scan()).recordings.single;
    expect(found.captureComplete, isFalse);
    expect(found.isComplete, isFalse);
  });
  test(
    'an unavailable destination is not interpreted as deleted footage',
    () async {
      await part(1);
      await provider.root.rename('${directory.path}/disconnected');
      final result = await RemoteRecordingIndex(provider).scan();
      expect(result.destinationAvailable, isFalse);
      expect(result.issues, isNotEmpty);
    },
  );
  test(
    'inconsistent final offset and duplicate sequences cannot publish completion',
    () async {
      final one = await part(1);
      expect(
        () => RecordingFinalManifest(
          recording: recording,
          expectedSegments: [one],
          captureComplete: true,
          finalEndOffsetUs: 999,
        ),
        throwsFormatException,
      );
      expect(
        () => RecordingFinalManifest(
          recording: recording,
          expectedSegments: [one, one],
          captureComplete: true,
          finalEndOffsetUs: one.endOffsetUs,
        ),
        throwsFormatException,
      );
    },
  );
  test(
    'manifest writer never replaces original media or unrelated project metadata',
    () async {
      final one = await part(1);
      final manifest = RecordingFinalManifest(
        recording: recording,
        expectedSegments: [one],
        captureComplete: true,
        finalEndOffsetUs: one.endOffsetUs,
      );
      final originalHash = await sha256File(media);
      await expectLater(
        manifest.enqueueUpload(
          queue: queue,
          providerId: provider.id,
          localFile: media,
        ),
        throwsA(isA<ProviderFailure>()),
      );
      expect(await sha256File(media), originalHash);
      final project = await File(
        '${directory.path}/project.json',
      ).writeAsString('{"keep":"project"}');
      await expectLater(
        manifest.enqueueUpload(
          queue: queue,
          providerId: provider.id,
          localFile: project,
        ),
        throwsA(isA<ProviderFailure>()),
      );
      expect(await project.readAsString(), '{"keep":"project"}');
    },
  );
  test(
    'final manifests reject malformed stable participant and device identities',
    () async {
      final one = await part(1);
      for (final field in ['creatorId', 'deviceId']) {
        expect(
          () => RecordingFinalManifest(
            recording: {...recording, field: 'not-a-uuid'},
            expectedSegments: [one],
            captureComplete: true,
            finalEndOffsetUs: one.endOffsetUs,
          ),
          throwsFormatException,
        );
      }
    },
  );
}
