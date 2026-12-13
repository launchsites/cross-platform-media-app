import 'dart:convert';
import 'dart:io';

import 'package:studio_storage/studio_storage.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late LocalFolderProvider provider;
  late File source;
  final observed = DateTime.utc(2026, 12, 2, 18);
  final recording = <String, Object?>{
    'id': 'recording-one',
    'workspaceId': 'writer-workspace',
    'creatorName': 'Player One',
    'sourceName': 'Gameplay',
    'creatorId': '11111111-1111-4111-8111-111111111111',
    'deviceId': '22222222-2222-4222-8222-222222222222',
    'startUtc': '2026-12-02T17:59:59.000Z',
    'endUtc': null,
    'width': 1920,
    'height': 1080,
    'fps': 60,
  };
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('studio-snapshot-');
    provider = LocalFolderProvider(
      id: 'local-workspace',
      root: await Directory('${directory.path}/shared').create(),
    );
    source = await File(
      '${directory.path}/source.mp4',
    ).writeAsBytes([1, 2, 3, 4]);
  });
  tearDown(() async {
    await directory.delete(recursive: true);
  });

  Future<ExpectedRemoteSegment> publishPart() async {
    final expected = ExpectedRemoteSegment(
      id: 'recording-one-0',
      recordingId: 'recording-one',
      sequence: 0,
      startOffsetUs: 0,
      endOffsetUs: 1000000,
      sizeBytes: await source.length(),
      sha256: await sha256File(source),
    );
    await provider.upload(
      sourcePath: source.path,
      key: 'recording-one/Part000.mp4',
      cancellation: CancellationToken(),
      onProgress: (_) {},
      metadata: {
        'schemaVersion': 1,
        'recording': recording,
        'segment': {...expected.toJson(), 'path': 'Part000.mp4'},
      },
    );
    return expected;
  }

  Future<RemoteIndexResult> completeIndex() async {
    final part = await publishPart();
    final manifest = RecordingFinalManifest(
      recording: recording,
      expectedSegments: [part],
      captureComplete: true,
      finalEndOffsetUs: 1000000,
    );
    final local = await File(
      '${directory.path}/final.json',
    ).writeAsString(jsonEncode(manifest.toJson()));
    await provider.upload(
      sourcePath: local.path,
      key: 'recording-one/Recording Manifest.json',
      cancellation: CancellationToken(),
      onProgress: (_) {},
      metadata: manifest.toJson(),
    );
    return RemoteRecordingIndex(provider).scan();
  }

  Future<Map<String, Object?>> validJson() async =>
      RemoteIndexSnapshot.fromResult(
        await completeIndex(),
        providerId: provider.id,
        observedUtc: observed,
      ).toJson();

  test(
    'restores original final completion evidence as historical metadata without accessing unavailable storage',
    () async {
      final result = await completeIndex();
      expect(result.finalManifests, hasLength(1));
      final snapshot = RemoteIndexSnapshot.fromResult(
        result,
        providerId: provider.id,
        observedUtc: observed,
      );
      final encoded = snapshot.toJson();
      await provider.root.rename('${directory.path}/offline');
      final restored = RemoteIndexSnapshot.fromJson(
        encoded,
        providerId: provider.id,
      );
      expect(restored.recordings.single.isComplete, isTrue);
      expect(restored.recordings.single.expectedSegmentCount, 1);
      expect(restored.recordings.single.creatorId, recording['creatorId']);
      expect(restored.lastKnownOnly, isTrue);
      expect(restored.observedUtc, observed);
      expect(
        restored.ageAt(observed.add(const Duration(hours: 2))),
        const Duration(hours: 2),
      );
      expect(
        restored.ageAt(observed.subtract(const Duration(minutes: 1))),
        const Duration(minutes: -1),
      );
      expect(
        jsonEncode(encoded).contains(directory.path),
        isFalse,
        reason: 'Only remote relative keys belong in the cache.',
      );
      final files = encoded['files'] as List;
      final proof = files.cast<Map>().singleWhere(
        (f) => (f['metadata'] as Map)['kind'] == 'recordingManifest',
      );
      expect((proof['metadata'] as Map)['schemaVersion'], 1);
      expect((proof['metadata'] as Map)['expectedSegmentCount'], 1);
    },
  );

  test(
    'contiguous cached prefix cannot forge completion without a final manifest',
    () async {
      await publishPart();
      final fresh = await RemoteRecordingIndex(provider).scan();
      final json = RemoteIndexSnapshot.fromResult(
        fresh,
        providerId: provider.id,
        observedUtc: observed,
      ).toJson();
      json['isComplete'] = true;
      json['recordings'] = [
        {'id': 'recording-one', 'isComplete': true},
      ];
      final restored = RemoteIndexSnapshot.fromJson(
        json,
        providerId: provider.id,
      );
      expect(restored.recordings.single.isComplete, isFalse);
      expect(restored.recordings.single.captureComplete, isFalse);
    },
  );

  test(
    'missing referenced parts remain explicitly missing after restart',
    () async {
      await completeIndex();
      await File('${provider.root.path}/recording-one/Part000.mp4').delete();
      final index = await RemoteRecordingIndex(provider).scan();
      final snapshot = RemoteIndexSnapshot.fromResult(
        index,
        providerId: provider.id,
        observedUtc: observed,
      );
      final restored = RemoteIndexSnapshot.fromJson(
        snapshot.toJson(),
        providerId: provider.id,
      );
      expect(restored.recordings.single.isComplete, isFalse);
      expect(restored.recordings.single.missingSegmentSequences, [0]);
      expect(restored.recordings.single.segments, isEmpty);
    },
  );

  test(
    'cross-participant IDs are remapped only by the explicit successful provider scan',
    () async {
      await completeIndex();
      final peer = LocalFolderProvider(
        id: 'peer-workspace',
        root: provider.root,
      );
      final peerIndex = await RemoteRecordingIndex(peer).scan();
      final cached = RemoteIndexSnapshot.fromResult(
        peerIndex,
        providerId: peer.id,
        observedUtc: observed,
      ).toJson();
      expect(
        RemoteIndexSnapshot.fromJson(
          cached,
          providerId: peer.id,
        ).recordings.single.segments.single.remoteFile.providerId,
        peer.id,
      );
      expect(
        () => RemoteIndexSnapshot.fromJson(cached, providerId: provider.id),
        throwsFormatException,
      );
      (cached['files'] as List).first['providerId'] = 'writer-workspace';
      expect(
        () => RemoteIndexSnapshot.fromJson(cached, providerId: peer.id),
        throwsFormatException,
      );
    },
  );

  test(
    'unavailable destinations cannot replace a prior cache with a fresh empty observation',
    () async {
      final valid = await validJson();
      await provider.root.rename('${directory.path}/offline');
      final unavailable = await RemoteRecordingIndex(provider).scan();
      expect(unavailable.destinationAvailable, isFalse);
      expect(
        () => RemoteIndexSnapshot.fromResult(
          unavailable,
          providerId: provider.id,
          observedUtc: observed,
        ),
        throwsFormatException,
      );
      expect(
        RemoteIndexSnapshot.fromJson(valid, providerId: provider.id).recordings,
        hasLength(1),
      );
    },
  );

  test(
    'rejects traversal, absolute paths and corrupted immutable file digests',
    () async {
      final valid = await validJson();
      for (final key in ['../private.mp4', '/private.mp4', r'C:\private.mp4']) {
        final copy = jsonDecode(jsonEncode(valid)) as Map;
        (copy['files'] as List).first['key'] = key;
        expect(
          () => RemoteIndexSnapshot.fromJson(copy, providerId: provider.id),
          throwsFormatException,
        );
      }
      final changed = jsonDecode(jsonEncode(valid)) as Map;
      final part = (changed['files'] as List).cast<Map>().singleWhere(
        (f) => (f['metadata'] as Map).containsKey('segment'),
      );
      part['sha256'] = '0' * 64;
      expect(
        () => RemoteIndexSnapshot.fromJson(changed, providerId: provider.id),
        throwsFormatException,
      );
      final badPath = jsonDecode(jsonEncode(valid)) as Map;
      final segment = (badPath['files'] as List).cast<Map>().singleWhere(
        (f) => (f['metadata'] as Map).containsKey('segment'),
      );
      ((segment['metadata'] as Map)['segment'] as Map)['path'] =
          '../private.mp4';
      expect(
        () => RemoteIndexSnapshot.fromJson(badPath, providerId: provider.id),
        throwsFormatException,
      );
    },
  );

  test(
    'corrupt schema, unsupported recording metadata and inconsistent final proofs invalidate the cache',
    () async {
      final valid = await validJson();
      final future = jsonDecode(jsonEncode(valid)) as Map;
      future['schemaVersion'] = 99;
      expect(
        () => RemoteIndexSnapshot.fromJson(future, providerId: provider.id),
        throwsFormatException,
      );
      final broken = jsonDecode(jsonEncode(valid)) as Map;
      final proof = (broken['files'] as List).cast<Map>().singleWhere(
        (f) => (f['metadata'] as Map)['kind'] == 'recordingManifest',
      );
      (proof['metadata'] as Map)['expectedSegmentCount'] = 2;
      expect(
        () => RemoteIndexSnapshot.fromJson(broken, providerId: provider.id),
        throwsFormatException,
      );
      final unsupported = jsonDecode(jsonEncode(valid)) as Map;
      final part = (unsupported['files'] as List).cast<Map>().singleWhere(
        (f) => (f['metadata'] as Map).containsKey('segment'),
      );
      (part['metadata'] as Map)['schemaVersion'] = 99;
      expect(
        () =>
            RemoteIndexSnapshot.fromJson(unsupported, providerId: provider.id),
        throwsFormatException,
      );
    },
  );

  test(
    'rejects excessive entries, encoded bytes and nested metadata before rebuilding recordings',
    () async {
      final valid = await validJson();
      final entries = jsonDecode(jsonEncode(valid)) as Map;
      entries['files'] = List.filled(
        RemoteIndexSnapshot.maximumEntries + 1,
        (entries['files'] as List).first,
      );
      expect(
        () => RemoteIndexSnapshot.fromJson(entries, providerId: provider.id),
        throwsFormatException,
      );
      final oversized = jsonDecode(jsonEncode(valid)) as Map;
      oversized['unexpected'] =
          'x' * (RemoteIndexSnapshot.maximumSerializedBytes + 1);
      expect(
        () => RemoteIndexSnapshot.fromJson(oversized, providerId: provider.id),
        throwsFormatException,
      );
      Object? nested = 1;
      for (var i = 0; i < RemoteIndexSnapshot.maximumDepth + 1; i++) {
        nested = [nested];
      }
      final deep = jsonDecode(jsonEncode(valid)) as Map;
      deep['unexpected'] = nested;
      expect(
        () => RemoteIndexSnapshot.fromJson(deep, providerId: provider.id),
        throwsFormatException,
      );
    },
  );

  test('observation timestamps need UTC and valid calendar dates', () async {
    final valid = await validJson();
    for (final timestamp in [
      '2026-02-30T10:00:00Z',
      '2026-12-02T18:00:00',
      'not-a-date',
    ]) {
      valid['observedUtc'] = timestamp;
      expect(
        () => RemoteIndexSnapshot.fromJson(valid, providerId: provider.id),
        throwsFormatException,
      );
    }
    expect(
      () => RemoteIndexSnapshot.fromResult(
        const RemoteIndexResult(recordings: [], issues: [], truncated: false),
        providerId: provider.id,
        observedUtc: DateTime(2026),
      ),
      throwsArgumentError,
    );
  });

  test(
    'owned serialization and immutable file metadata prevent caller changes from rewriting cached evidence',
    () async {
      final snapshot = RemoteIndexSnapshot.fromJson(
        await validJson(),
        providerId: provider.id,
      );
      final mutable = snapshot.toJson();
      final part = (mutable['files'] as List).cast<Map>().singleWhere(
        (f) => (f['metadata'] as Map).containsKey('segment'),
      );
      ((part['metadata'] as Map)['recording'] as Map)['creatorName'] =
          'Changed';
      expect(snapshot.recordings.single.creatorName, 'Player One');
      expect(snapshot.toJson(), isNot(equals(mutable)));
      final nested =
          snapshot
                  .recordings
                  .single
                  .segments
                  .single
                  .remoteFile
                  .metadata['recording']
              as Map;
      expect(() => nested['creatorName'] = 'Changed', throwsUnsupportedError);
    },
  );
  test(
    'a destination lost during listing cannot overwrite the cache as an empty successful observation',
    () async {
      final valid = await validJson();
      final interrupted = await RemoteRecordingIndex(
        InterruptedListingProvider(provider),
      ).scan();
      expect(interrupted.destinationAvailable, isFalse);
      expect(
        () => RemoteIndexSnapshot.fromResult(
          interrupted,
          providerId: provider.id,
          observedUtc: observed,
        ),
        throwsFormatException,
      );
      expect(
        RemoteIndexSnapshot.fromJson(
          valid,
          providerId: provider.id,
        ).recordings.single.isComplete,
        isTrue,
      );
    },
  );
}

/// Fault injection only: access succeeds, then the shared drive disappears.
final class InterruptedListingProvider implements StorageProvider {
  InterruptedListingProvider(this.delegate);
  final StorageProvider delegate;
  @override
  String get id => delegate.id;
  @override
  ProviderCapabilities get capabilities => delegate.capabilities;
  @override
  Future<void> checkAvailable() => delegate.checkAvailable();
  @override
  Stream<RemoteFile> list({String prefix = ''}) => Stream.error(
    const ProviderFailure(
      'Sharing drive disconnected during listing.',
      retryable: true,
    ),
  );
  @override
  Future<RemoteFile?> metadata(String key) => delegate.metadata(key);
  @override
  Future<RemoteFile> upload({
    required String sourcePath,
    required String key,
    required CancellationToken cancellation,
    required ProgressCallback onProgress,
    Map<String, Object?> metadata = const {},
  }) => delegate.upload(
    sourcePath: sourcePath,
    key: key,
    cancellation: cancellation,
    onProgress: onProgress,
    metadata: metadata,
  );
  @override
  Future<RemoteFile> download({
    required String key,
    required String destinationPath,
    required CancellationToken cancellation,
    required ProgressCallback onProgress,
  }) => delegate.download(
    key: key,
    destinationPath: destinationPath,
    cancellation: cancellation,
    onProgress: onProgress,
  );
}
