import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:studio_database/studio_database.dart';
import 'package:test/test.dart';

// Byte fixtures test metadata integrity and crash safety only. Playback remains
// the native engine/media validator's separate responsibility.
void main() {
  late Directory root;
  late StudioDatabase db;
  late LocalIdentity identity;
  final started = DateTime.utc(2026, 12, 2, 23, 59, 59, 250);
  RecordingRecord recording({String id = 'recording-1'}) => RecordingRecord(
    id: id,
    workspaceId: 'workspace-1',
    creatorName: 'Player',
    sourceName: 'Gameplay',
    startUtc: started,
    creatorId: identity.participantId,
    deviceId: identity.deviceId,
    videoCodec: 'h264',
    audioTracks: [
      AudioTrackDescription(
        index: 0,
        name: 'HDMI audio',
        role: 'hdmi',
        codec: 'aac',
        sampleRate: 48000,
        channels: 2,
      ),
    ],
    timing: CaptureTiming(
      sourceStart: MediaTimestamp(value: 900000, timescale: 60000),
      hostStart: MediaTimestamp(value: 1000000000, timescale: 1000000),
      confidence: 'deviceClockOnly',
      uncertaintyUs: null,
    ),
    tags: ['Gameplay'],
  );
  Future<SegmentRecord> segment({
    int sequence = 0,
    String id = 'recording-1',
  }) async {
    final bytes = [sequence, 1, 2, 3, 4, 5];
    final file = File('${root.path}/$id-$sequence.mp4');
    await file.writeAsBytes(bytes);
    return SegmentRecord(
      id: '$id-$sequence',
      recordingId: id,
      sequence: sequence,
      path: file.path,
      startOffsetUs: sequence * 1000000,
      endOffsetUs: (sequence + 1) * 1000000,
      sizeBytes: bytes.length,
      sha256: sha256.convert(bytes).toString(),
      videoCodec: 'h264',
      sourceStart: MediaTimestamp(value: sequence * 60000, timescale: 60000),
      sourceEnd: MediaTimestamp(
        value: (sequence + 1) * 60000,
        timescale: 60000,
      ),
    );
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('studio-metadata-v3-');
    db = StudioDatabase.open('${root.path}/metadata.sqlite');
    identity = db.ensureLocalIdentity(
      displayName: 'Player',
      deviceName: 'Test capture device',
      platform: 'test',
    );
    db.saveWorkspace(
      WorkspaceRecord(
        id: 'workspace-1',
        name: 'Friends',
        appearance: WorkspaceAppearance(
          accentArgb: 0xff123456,
          icon: 'controller',
        ),
        participantIds: [identity.participantId],
      ),
    );
  });
  tearDown(() async {
    db.close();
    await root.delete(recursive: true);
  });

  test(
    'native folder references persist sharing without a fabricated local path',
    () {
      final selected = WorkspaceRecord(
        id: 'native-workspace',
        name: 'Files folder',
        storageProviderId: 'nativeFolder',
        storageDestinationId: 'bookmark-uuid',
        autoShare: true,
        appearance: WorkspaceAppearance(icon: 'folder'),
        participantIds: [identity.participantId],
      );
      db.saveWorkspace(selected);
      db.close();
      db = StudioDatabase.open('${root.path}/metadata.sqlite');
      final restored = db.workspaces.firstWhere((w) => w.id == selected.id);
      expect(restored.destinationPath, isNull);
      expect(restored.autoShare, isTrue);
      expect(restored.storageProviderId, 'nativeFolder');
      expect(restored.storageDestinationId, 'bookmark-uuid');
      expect(restored.copyWith(name: 'Renamed').appearance.icon, 'folder');
      expect(restored.copyWith(name: 'Renamed').participantIds, [
        identity.participantId,
      ]);
      expect(
        () => WorkspaceRecord(
          id: 'invalid',
          name: 'Invalid',
          storageProviderId: 'nativeFolder',
          autoShare: true,
        ),
        throwsArgumentError,
      );
    },
  );

  test(
    'participant and device UUIDs survive reopening and display-name changes',
    () {
      final first = identity;
      db.close();
      db = StudioDatabase.open('${root.path}/metadata.sqlite');
      final renamed = db.ensureLocalIdentity(
        displayName: 'Renamed player',
        deviceName: 'Same device',
        platform: 'test',
      );
      expect(renamed.participantId, first.participantId);
      expect(renamed.deviceId, first.deviceId);
      expect(db.participants.single.displayName, 'Renamed player');
      expect(db.devices.single.participantId, first.participantId);
      expect(db.workspaces.single.participantIds, [first.participantId]);
      expect(db.workspaces.single.appearance.icon, 'controller');
    },
  );

  test(
    'actual media clocks codecs tracks and confidence persist losslessly',
    () async {
      final source = recording();
      db.beginRecording(source);
      await db.addReadySegment(await segment());
      db.updateMediaMetadata(
        source.id,
        remoteReferences: [
          RemoteMediaReference(
            providerId: 'folder',
            key: 'recording-1/Part000.mp4',
            providerConfirmed: true,
            integrityVerified: true,
          ),
        ],
      );
      db.close();
      db = StudioDatabase.open('${root.path}/metadata.sqlite');
      final restored = db.recording(source.id)!;
      expect(restored.creatorId, identity.participantId);
      expect(restored.deviceId, identity.deviceId);
      expect(restored.videoCodec, 'h264');
      expect(restored.audioTracks.single.sampleRate, 48000);
      expect(restored.audioTracks.single.role, 'hdmi');
      expect(restored.timing.sourceStart!.value, 900000);
      expect(restored.timing.uncertaintyUs, isNull);
      expect(restored.remoteReferences.single.integrityVerified, isTrue);
      expect(db.segments(source.id).single.sourceEnd!.value, 60000);
      expect(
        () => db.updateMediaMetadata(
          source.id,
          creatorId: '00000000-0000-4000-8000-000000000001',
        ),
        throwsStateError,
      );
    },
  );

  test(
    'declared final part count distinguishes preparing from complete footage',
    () async {
      db.beginRecording(recording());
      await db.addReadySegment(await segment());
      db.markCaptureComplete('recording-1', expectedSegmentCount: 2);
      expect(db.recordingMediaComplete('recording-1'), isFalse);
      expect(db.recording('recording-1')!.status, 'interrupted');
      await db.addReadySegment(await segment(sequence: 1));
      db.reconcileFinalizedMedia('recording-1');
      expect(db.recordingMediaComplete('recording-1'), isTrue);
      expect(db.recording('recording-1')!.status, 'completed');
      expect(
        () => db.markCaptureComplete('recording-1', expectedSegmentCount: 3),
        throwsStateError,
      );
      await expectLater(
        db.addReadySegment(await segment(sequence: 2)),
        throwsStateError,
      );
    },
  );

  test(
    'manifest v2 round-trip rebuilds metadata without enabling sharing',
    () async {
      db.beginRecording(recording());
      await db.addReadySegment(await segment());
      await db.addReadySegment(await segment(sequence: 1));
      db.markCaptureComplete(
        'recording-1',
        expectedSegmentCount: 2,
        endUtc: started.add(const Duration(seconds: 2)),
      );
      final manifest = db.exportManifest('recording-1');
      expect(manifest['schemaVersion'], 2);
      expect((manifest['completion'] as Map)['recordingComplete'], isTrue);
      final restored = StudioDatabase.open('${root.path}/recovered.sqlite');
      try {
        await restored.importManifest(manifest, mediaDirectory: root.path);
        expect(
          restored.recording('recording-1')!.toJson(),
          db.recording('recording-1')!.toJson(),
        );
        expect(restored.recordingMediaComplete('recording-1'), isTrue);
        expect(restored.workspaces.single.autoShare, isFalse);
        expect(restored.workspaces.single.destinationPath, isNull);
        await restored.importManifest(manifest, mediaDirectory: root.path);
        expect(restored.segments('recording-1'), hasLength(2));
      } finally {
        restored.close();
      }
    },
  );

  test(
    'stale manifest order cannot restore provisional UI finalization delay',
    () async {
      db.beginRecording(recording());
      await db.addReadySegment(await segment());
      await db.addReadySegment(await segment(sequence: 1));
      db.finishRecording(
        'recording-1',
        endUtc: started.add(const Duration(seconds: 18)),
      );
      final provisional = db.exportManifest('recording-1');
      db.markCaptureComplete('recording-1', expectedSegmentCount: 2);
      final authoritative = db.exportManifest('recording-1');
      final orders = [
        [provisional, authoritative],
        [authoritative, provisional],
      ];
      for (var index = 0; index < orders.length; index++) {
        final restored = StudioDatabase.open(
          '${root.path}/ordered-$index.sqlite',
        );
        try {
          for (final manifest in orders[index]) {
            await restored.importManifest(manifest, mediaDirectory: root.path);
          }
          expect(
            restored.recording('recording-1')!.endUtc,
            started.add(const Duration(seconds: 2)),
          );
          expect(restored.recordingMediaComplete('recording-1'), isTrue);
        } finally {
          restored.close();
        }
      }
    },
  );

  test(
    'legacy manifest v1 imports unknown identity and completion honestly',
    () async {
      db.beginRecording(recording());
      await db.addReadySegment(await segment());
      final manifest = db.exportManifest('recording-1');
      manifest['schemaVersion'] = 1;
      final item = Map<String, Object?>.from(manifest['recording'] as Map);
      for (final key in [
        'creatorId',
        'deviceId',
        'videoCodec',
        'audioTracks',
        'timing',
        'remoteReferences',
        'tags',
        'expectedSegmentCount',
        'captureComplete',
      ]) {
        item.remove(key);
      }
      manifest['recording'] = item;
      final restored = StudioDatabase.open(
        '${root.path}/legacy-recovered.sqlite',
      );
      try {
        await restored.importManifest(manifest, mediaDirectory: root.path);
        final rec = restored.recording('recording-1')!;
        expect(rec.creatorId, isNull);
        expect(rec.deviceId, isNull);
        expect(rec.videoCodec, 'unknown');
        expect(restored.recordingMediaComplete('recording-1'), isFalse);
        expect(rec.timing.confidence, 'unknown');
      } finally {
        restored.close();
      }
    },
  );

  test(
    'safe scan isolates corrupt manifests and rejects traversal without changing footage',
    () async {
      db.beginRecording(recording());
      final media = await segment();
      await db.addReadySegment(media);
      final manifest = db.exportManifest('recording-1');
      await File(
        '${root.path}/Recording Manifest-good.json',
      ).writeAsString(jsonEncode(manifest));
      await File(
        '${root.path}/Recording Manifest-corrupt.json',
      ).writeAsString('{broken');
      final malicious =
          jsonDecode(jsonEncode(manifest)) as Map<String, dynamic>;
      (malicious['segments'] as List).single['path'] = '../private.mp4';
      await File(
        '${root.path}/Recording Manifest-traversal.json',
      ).writeAsString(jsonEncode(malicious));
      final restored = StudioDatabase.open('${root.path}/scan.sqlite');
      try {
        final result = await restored.recoverManifests(root);
        expect(result.recoveredRecordings, ['recording-1']);
        expect(result.issues, hasLength(2));
        expect(result.truncated, isFalse);
        expect(
          await sha256
              .bind(File(media.path).openRead())
              .first
              .then((v) => v.toString()),
          media.sha256,
        );
      } finally {
        restored.close();
      }
    },
  );

  test(
    'manifest import is atomic when any referenced segment is corrupt',
    () async {
      db.beginRecording(recording());
      await db.addReadySegment(await segment());
      final second = await segment(sequence: 1);
      await db.addReadySegment(second);
      final manifest = db.exportManifest('recording-1');
      await File(second.path).writeAsBytes([9, 9, 9, 9, 9, 9]);
      final restored = StudioDatabase.open('${root.path}/atomic.sqlite');
      try {
        await expectLater(
          restored.importManifest(manifest, mediaDirectory: root.path),
          throwsFormatException,
        );
        expect(restored.recordings(), isEmpty);
        expect(restored.workspaces, isEmpty);
      } finally {
        restored.close();
      }
    },
  );

  test(
    'version two migration preserves metadata and gives unknown facts safe defaults',
    () {
      final path = '${root.path}/version-two.sqlite';
      final raw = sqlite3.open(path);
      raw.execute(
        'CREATE TABLE workspaces(id TEXT PRIMARY KEY,name TEXT NOT NULL,destination_path TEXT,auto_share INTEGER NOT NULL DEFAULT 0,time_zone TEXT NOT NULL)',
      );
      raw.execute(
        'CREATE TABLE settings(key TEXT PRIMARY KEY,value_json TEXT NOT NULL)',
      );
      raw.execute(
        'CREATE TABLE recordings(id TEXT PRIMARY KEY,workspace_id TEXT NOT NULL,creator_name TEXT NOT NULL,source_name TEXT NOT NULL,start_utc TEXT NOT NULL,end_utc TEXT,status TEXT NOT NULL,width INTEGER NOT NULL,height INTEGER NOT NULL,fps REAL NOT NULL)',
      );
      raw.execute(
        'CREATE TABLE segments(id TEXT PRIMARY KEY,recording_id TEXT NOT NULL,sequence INTEGER NOT NULL,path TEXT NOT NULL UNIQUE,start_offset_us INTEGER NOT NULL,end_offset_us INTEGER NOT NULL,size_bytes INTEGER NOT NULL,sha256 TEXT NOT NULL,UNIQUE(recording_id,sequence))',
      );
      raw.execute(
        'CREATE TABLE export_history(id TEXT PRIMARY KEY,created_utc TEXT NOT NULL,destination_path TEXT NOT NULL,manifest_json TEXT NOT NULL)',
      );
      raw.execute(
        "INSERT INTO workspaces VALUES('old-workspace','Existing',NULL,0,'UTC')",
      );
      raw.execute(
        "INSERT INTO recordings VALUES('old-recording','old-workspace','Player','Gameplay','2026-12-02T16:00:00.000Z',NULL,'interrupted',1920,1080,60)",
      );
      raw.execute('PRAGMA user_version=2');
      raw.close();
      final migrated = StudioDatabase.open(path);
      try {
        expect(migrated.schemaVersion, 3);
        expect(migrated.recording('old-recording')!.creatorId, isNull);
        expect(
          migrated.recording('old-recording')!.timing.confidence,
          'unknown',
        );
        expect(migrated.workspaces.single.name, 'Existing');
      } finally {
        migrated.close();
      }
    },
  );

  test(
    'manifest timestamps require real calendar dates and explicit zones',
    () {
      final value = recording().toJson();
      value['startUtc'] = '2026-12-02T16:00:00';
      expect(() => RecordingRecord.fromJson(value), throwsFormatException);
      value['startUtc'] = '2026-02-30T16:00:00Z';
      expect(() => RecordingRecord.fromJson(value), throwsFormatException);
    },
  );

  test(
    'bounded metadata rejects false certainty excessive tracks and final counts',
    () {
      expect(
        () => CaptureTiming(confidence: 'unknown', uncertaintyUs: 0),
        throwsFormatException,
      );
      expect(
        () => MediaTimestamp(value: 1, timescale: 0),
        throwsFormatException,
      );
      expect(
        () => AudioTrackDescription(
          index: 0,
          name: 'Mic',
          role: 'microphone',
          channels: 0,
        ),
        throwsFormatException,
      );
      expect(
        () => recording().copyWith(expectedSegmentCount: 10001),
        throwsFormatException,
      );
      expect(
        () => recording().copyWith(captureComplete: true),
        throwsFormatException,
      );
      expect(
        () => RemoteMediaReference(providerId: 'folder', key: '../escape'),
        throwsFormatException,
      );
    },
  );
}
