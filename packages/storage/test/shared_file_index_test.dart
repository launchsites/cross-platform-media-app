import 'dart:convert';
import 'dart:io';

import 'package:studio_storage/studio_storage.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late LocalFolderProvider writer, reader;
  late File project;
  const creatorId = '11111111-1111-4111-8111-111111111111';
  const displayName = 'Editing Project.capcut';
  final observed = DateTime.utc(2026, 12, 2, 20);
  Map<String, Object?> sharedMetadata() => {
    'schemaVersion': 1,
    'kind': 'sharedFile',
    'displayName': displayName,
    'creatorId': creatorId,
    'creatorName': 'Player One',
  };
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('studio-shared-files-');
    final shared = await Directory('${directory.path}/shared').create();
    writer = LocalFolderProvider(id: 'writer-workspace', root: shared);
    reader = LocalFolderProvider(id: 'reader-workspace', root: shared);
    project = await File(
      '${directory.path}/project.capcut',
    ).writeAsString('{"project":{"clips":[1,2]}}');
  });
  tearDown(() async {
    await directory.delete(recursive: true);
  });
  Future<RemoteFile> upload({
    String key = 'shared-files/project-1/Editing Project.capcut',
    Map<String, Object?>? metadata,
    File? source,
  }) => writer.upload(
    sourcePath: (source ?? project).path,
    key: key,
    cancellation: CancellationToken(),
    onProgress: (_) {},
    metadata: metadata ?? sharedMetadata(),
  );

  test(
    'ordinary project files are discoverable and downloadable without being mistaken for recordings',
    () async {
      final originalHash = await sha256File(project);
      await upload();
      final index = await RemoteRecordingIndex(reader).scan();
      expect(index.recordings, isEmpty);
      expect(index.issues, isEmpty);
      expect(index.sharedFiles, hasLength(1));
      final file = index.sharedFiles.single;
      expect(file.providerId, reader.id);
      expect(file.metadata['displayName'], displayName);
      expect(file.metadata['creatorId'], creatorId);
      expect(
        RemoteRecordingIndex.parseSharedFile(file, providerId: reader.id),
        same(file),
      );
      final destination = '${directory.path}/downloaded.capcut';
      await reader.download(
        key: file.key,
        destinationPath: destination,
        cancellation: CancellationToken(),
        onProgress: (_) {},
      );
      expect(await sha256File(File(destination)), originalHash);
      expect(await sha256File(project), originalHash);
    },
  );

  test(
    'legacy shared-files prefix discovers previously uploaded files without new metadata',
    () async {
      await upload(key: 'shared-files/legacy/project.zip', metadata: const {});
      final index = await RemoteRecordingIndex(reader).scan();
      expect(index.sharedFiles.single.key, 'shared-files/legacy/project.zip');
      expect(index.recordings, isEmpty);
      expect(index.issues, isEmpty);
    },
  );

  test(
    'recording segments and final manifests remain separate even under a legacy shared-files prefix',
    () async {
      final recording = <String, Object?>{
        'id': 'capture-one',
        'workspaceId': 'writer-workspace',
        'creatorName': 'Player One',
        'sourceName': 'Gameplay',
        'startUtc': '2026-12-02T19:00:00.000Z',
        'endUtc': null,
        'width': 64,
        'height': 64,
        'fps': 30,
      };
      final expected = ExpectedRemoteSegment(
        id: 'capture-one-0',
        recordingId: 'capture-one',
        sequence: 0,
        startOffsetUs: 0,
        endOffsetUs: 1000000,
        sizeBytes: await project.length(),
        sha256: await sha256File(project),
      );
      await upload(
        key: 'shared-files/capture/Part000.mp4',
        metadata: {
          'schemaVersion': 1,
          'recording': recording,
          'segment': {...expected.toJson(), 'path': 'Part000.mp4'},
        },
      );
      final finalManifest = RecordingFinalManifest(
        recording: recording,
        expectedSegments: [expected],
        captureComplete: true,
        finalEndOffsetUs: 1000000,
      );
      final source = await File(
        '${directory.path}/final.json',
      ).writeAsString(jsonEncode(finalManifest.toJson()));
      await upload(
        key: 'shared-files/capture/Recording Manifest.json',
        metadata: finalManifest.toJson(),
        source: source,
      );
      await upload();
      final index = await RemoteRecordingIndex(reader).scan();
      expect(index.recordings.single.isComplete, isTrue);
      expect(index.finalManifests, hasLength(1));
      expect(index.sharedFiles, hasLength(1));
      expect(index.sharedFiles.single.key, contains('project-1'));
      final restored = RemoteIndexSnapshot.fromJson(
        RemoteIndexSnapshot.fromResult(
          index,
          providerId: reader.id,
          observedUtc: observed,
        ).toJson(),
        providerId: reader.id,
      );
      expect(restored.recordings.single.isComplete, isTrue);
      expect(restored.sharedFiles, hasLength(1));
    },
  );

  test(
    'generic files survive offline cache restore as immutable last-known references',
    () async {
      await upload();
      final index = await RemoteRecordingIndex(reader).scan();
      final cache = RemoteIndexSnapshot.fromResult(
        index,
        providerId: reader.id,
        observedUtc: observed,
      ).toJson();
      await reader.root.rename('${directory.path}/offline');
      final restored = RemoteIndexSnapshot.fromJson(
        cache,
        providerId: reader.id,
      );
      expect(restored.lastKnownOnly, isTrue);
      expect(restored.recordings, isEmpty);
      expect(restored.sharedFiles.single.sha256, await sha256File(project));
      expect(restored.sharedFiles.single.providerId, reader.id);
      expect(() => restored.sharedFiles.clear(), throwsUnsupportedError);
      expect(
        () => restored.sharedFiles.single.metadata['displayName'] = 'Changed',
        throwsUnsupportedError,
      );
      expect(jsonEncode(cache).contains(directory.path), isFalse);
    },
  );

  test(
    'malicious remote keys are rejected by live parsing and cached generic file validation',
    () async {
      final valid = await upload();
      final unsafe = RemoteFile(
        providerId: reader.id,
        key: '../secret.capcut',
        bytes: valid.bytes,
        sha256: valid.sha256,
        createdUtc: valid.createdUtc,
        metadata: sharedMetadata(),
      );
      expect(
        () =>
            RemoteRecordingIndex.parseSharedFile(unsafe, providerId: reader.id),
        throwsFormatException,
      );
      final parsed = RemoteRecordingIndex.parseFiles([
        unsafe,
      ], providerId: reader.id);
      expect(parsed.sharedFiles, isEmpty);
      expect(parsed.issues, hasLength(1));
      final index = await RemoteRecordingIndex(reader).scan();
      final cached = RemoteIndexSnapshot.fromResult(
        index,
        providerId: reader.id,
        observedUtc: observed,
      ).toJson();
      (cached['files'] as List).single['key'] = r'C:\private.capcut';
      expect(
        () => RemoteIndexSnapshot.fromJson(cached, providerId: reader.id),
        throwsFormatException,
      );
    },
  );

  test(
    'unsupported shared-file schemas, unsafe display names and invalid stable creator IDs stay out of the library',
    () async {
      await upload(
        key: 'shared-files/bad-schema/file.capcut',
        metadata: {...sharedMetadata(), 'schemaVersion': 99},
      );
      await upload(
        key: 'shared-files/bad-name/file.capcut',
        metadata: {...sharedMetadata(), 'displayName': '../private.capcut'},
      );
      await upload(
        key: 'shared-files/bad-identity/file.capcut',
        metadata: {...sharedMetadata(), 'creatorId': 'not-an-identity'},
      );
      await upload(
        key: 'shared-files/legacy-bad-name/file.capcut',
        metadata: {'displayName': '../private.capcut'},
      );
      await upload(
        key: 'shared-files/legacy-bad-schema/file.capcut',
        metadata: {'schemaVersion': 99},
      );
      final index = await RemoteRecordingIndex(reader).scan();
      expect(index.sharedFiles, isEmpty);
      expect(index.recordings, isEmpty);
      expect(index.issues, hasLength(5));
    },
  );

  test(
    'empty ordinary files remain byte-exact artifacts without inventing playable media',
    () async {
      final empty = await File('${directory.path}/empty.txt').writeAsBytes([]);
      await upload(
        key: 'shared-files/empty/empty.txt',
        source: empty,
        metadata: {...sharedMetadata(), 'displayName': 'empty.txt'},
      );
      final index = await RemoteRecordingIndex(reader).scan();
      expect(index.sharedFiles.single.bytes, 0);
      final restored = RemoteIndexSnapshot.fromJson(
        RemoteIndexSnapshot.fromResult(
          index,
          providerId: reader.id,
          observedUtc: observed,
        ).toJson(),
        providerId: reader.id,
      );
      expect(restored.recordings, isEmpty);
      expect(restored.sharedFiles.single.bytes, 0);
      final output = '${directory.path}/download-empty.txt';
      await reader.download(
        key: restored.sharedFiles.single.key,
        destinationPath: output,
        cancellation: CancellationToken(),
        onProgress: (_) {},
      );
      expect(await File(output).exists(), isTrue);
      expect(await File(output).length(), 0);
    },
  );
}
