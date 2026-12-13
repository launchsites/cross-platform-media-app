import 'dart:io';

import 'package:studio_storage/studio_storage.dart';
import 'package:test/test.dart';

void main() {
  late Directory temporary;
  late LocalFolderProvider provider;
  late File source;
  setUp(() async {
    temporary = await Directory.systemTemp.createTemp('studio-index-');
    provider = LocalFolderProvider(
      id: 'selected-folder',
      root: await Directory('${temporary.path}/remote').create(),
    );
    source = await File(
      '${temporary.path}/source.mp4',
    ).writeAsBytes([1, 2, 3, 4]);
  });
  tearDown(() => temporary.delete(recursive: true));

  Future<RemoteFile> segment({
    int sequence = 1,
    String recordingId = 'session-a',
    String? key,
    int? offset,
    Map<String, Object?> recordChanges = const {},
    Map<String, Object?> segmentChanges = const {},
    int schemaVersion = 1,
  }) async {
    final hash = await sha256File(source);
    return provider.upload(
      sourcePath: source.path,
      key: key ?? '$recordingId/Part$sequence.mp4',
      cancellation: CancellationToken(),
      onProgress: (_) {},
      metadata: {
        'schemaVersion': schemaVersion,
        'recording': {
          'id': recordingId,
          'workspaceId': '../untrusted-remote-workspace',
          'creatorName': 'Player',
          'sourceName': 'Gameplay',
          'startUtc': '2026-12-02T23:59:00.000Z',
          'endUtc': null,
          'width': 1920,
          'height': 1080,
          'fps': 60,
          ...recordChanges,
        },
        'segment': {
          'id': '$recordingId-$sequence',
          'recordingId': recordingId,
          'sequence': sequence,
          'path': 'Part$sequence.mp4',
          'startOffsetUs': offset ?? (sequence - 1) * 1000000,
          'endOffsetUs': (offset ?? (sequence - 1) * 1000000) + 1000000,
          'sizeBytes': await source.length(),
          'sha256': hash,
          ...segmentChanges,
        },
      },
    );
  }

  test(
    'rebuilds logical recordings from versioned sidecars without trusting workspace IDs',
    () async {
      await segment(sequence: 2);
      await segment();
      final result = await RemoteRecordingIndex(provider).scan();
      expect(result.issues, isEmpty);
      final recording = result.recordings.single;
      expect(recording.id, 'session-a');
      expect(recording.creatorName, 'Player');
      expect(recording.startUtc, DateTime.utc(2026, 12, 2, 23, 59));
      expect(recording.segments.map((s) => s.sequence), [1, 2]);
      expect(recording.duration, const Duration(seconds: 2));
      expect(recording.sizeBytes, 8);
      expect(recording.hasGaps, isFalse);
      expect(recording.segments.first.remoteFile.providerId, 'selected-folder');
    },
  );

  test(
    'another participant can index and download files with a different local provider ID',
    () async {
      final uploaded = await segment();
      final peer = LocalFolderProvider(
        id: 'other-device-workspace',
        root: provider.root,
      );
      final result = await RemoteRecordingIndex(peer).scan();
      expect(result.issues, isEmpty);
      expect(
        result.recordings.single.segments.single.remoteFile.providerId,
        peer.id,
      );
      final downloaded = await peer.download(
        key: uploaded.key,
        destinationPath: '${temporary.path}/peer.mp4',
        cancellation: CancellationToken(),
        onProgress: (_) {},
      );
      expect(downloaded.providerId, peer.id);
      expect(
        await sha256File(File('${temporary.path}/peer.mp4')),
        uploaded.sha256,
      );
    },
  );

  test(
    'single-file parser repeats schema and hash validation during ingestion',
    () async {
      final file = await segment();
      final parsed = RemoteRecordingIndex.parseFile(
        file,
        providerId: provider.id,
      );
      expect(parsed.id, 'session-a');
      expect(parsed.segments.single.id, 'session-a-1');
      expect(
        () =>
            RemoteRecordingIndex.parseFile(file, providerId: 'wrong-provider'),
        throwsFormatException,
      );
      final changed = RemoteFile(
        providerId: file.providerId,
        key: file.key,
        bytes: file.bytes,
        sha256: '0' * 64,
        createdUtc: file.createdUtc,
        metadata: file.metadata,
      );
      expect(
        () => RemoteRecordingIndex.parseFile(changed, providerId: provider.id),
        throwsFormatException,
      );
    },
  );

  test('ordinary imported files are not mistaken for recordings', () async {
    await provider.upload(
      sourcePath: source.path,
      key: 'finished.mp4',
      cancellation: CancellationToken(),
      onProgress: (_) {},
    );
    final result = await RemoteRecordingIndex(provider).scan();
    expect(result.recordings, isEmpty);
    expect(result.issues, isEmpty);
  });

  test(
    'rejects incompatible metadata schemas and invalid hashes or sizes',
    () async {
      await segment(recordingId: 'future', schemaVersion: 2);
      await segment(recordingId: 'hash', segmentChanges: {'sha256': '0' * 64});
      await segment(recordingId: 'size', segmentChanges: {'sizeBytes': 999});
      final result = await RemoteRecordingIndex(provider).scan();
      expect(result.recordings, isEmpty);
      expect(result.issues, hasLength(3));
    },
  );

  test(
    'rejects untrusted paths and timestamps without explicit timezones',
    () async {
      await segment(
        recordingId: 'traversal',
        segmentChanges: {'path': '../other.mp4'},
      );
      await segment(
        recordingId: 'clock',
        recordChanges: {'startUtc': '2026-12-02T12:00:00'},
      );
      final result = await RemoteRecordingIndex(provider).scan();
      expect(result.recordings, isEmpty);
      expect(result.issues, hasLength(2));
    },
  );

  test(
    'quarantines conflicting recording identities instead of combining footage',
    () async {
      await segment();
      await segment(
        sequence: 2,
        recordChanges: {'creatorName': 'Different player'},
      );
      final result = await RemoteRecordingIndex(provider).scan();
      expect(result.recordings, isEmpty);
      expect(result.issues, hasLength(1));
    },
  );

  test(
    'deduplicates identical published segments under different remote keys',
    () async {
      await segment(key: 'copies/b.mp4');
      await segment(key: 'copies/a.mp4');
      final result = await RemoteRecordingIndex(provider).scan();
      expect(result.recordings.single.segments, hasLength(1));
      expect(
        result.recordings.single.segments.single.remoteFile.key,
        'copies/a.mp4',
      );
      expect(result.issues, isEmpty);
    },
  );

  test(
    'flags missing segments and offset gaps instead of calling them continuous',
    () async {
      await segment();
      await segment(sequence: 3);
      final result = await RemoteRecordingIndex(provider).scan();
      expect(result.recordings.single.hasGaps, isTrue);
      expect(result.recordings.single.segments, hasLength(2));
    },
  );

  test('rejects overlapping capture offsets', () async {
    await segment();
    await segment(sequence: 2, offset: 500000);
    final result = await RemoteRecordingIndex(provider).scan();
    expect(result.recordings, isEmpty);
    expect(result.issues, hasLength(1));
  });

  test('scan limit is explicit and bounded', () async {
    await segment(recordingId: 'first');
    await segment(recordingId: 'second');
    final result = await RemoteRecordingIndex(provider).scan(maximumFiles: 1);
    expect(result.recordings, hasLength(1));
    expect(result.truncated, isTrue);
    expect(
      () => RemoteRecordingIndex(provider).scan(maximumFiles: 0),
      throwsArgumentError,
    );
  });

  test(
    'one corrupt sidecar is reported without hiding later valid recordings',
    () async {
      await segment(recordingId: 'broken');
      final remote = provider.root.path;
      await File(
        '$remote/broken/Part1.mp4.studio.json',
      ).writeAsString('{invalid');
      await segment(recordingId: 'valid');
      final result = await RemoteRecordingIndex(provider).scan();
      expect(result.recordings.single.id, 'valid');
      expect(result.issues, hasLength(1));
    },
  );
  test(
    'invalid stable identities are isolated without hiding another valid recording',
    () async {
      await segment(recordingId: 'valid-recording');
      await segment(
        recordingId: 'invalid-participant',
        recordChanges: {'creatorId': 'alice'},
      );
      await segment(
        recordingId: 'invalid-device',
        recordChanges: {'deviceId': 'gaming-pc'},
      );
      final result = await RemoteRecordingIndex(provider).scan();
      expect(result.recordings.map((record) => record.id), ['valid-recording']);
      expect(result.issues, hasLength(2));
    },
  );
}
