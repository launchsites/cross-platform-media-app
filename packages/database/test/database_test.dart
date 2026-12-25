import 'dart:convert';
import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:studio_database/studio_database.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late StudioDatabase db;
  final start = DateTime.utc(2026, 12, 2, 23, 59, 50);
  RecordingRecord recording({
    String id = 'recording-1',
    String workspaceId = 'workspace-1',
    String creator = 'Player',
    String source = 'Game',
  }) => RecordingRecord(
    id: id,
    workspaceId: workspaceId,
    creatorName: creator,
    sourceName: source,
    startUtc: start,
  );
  Future<SegmentRecord> segment({
    String id = 'segment-1',
    int sequence = 0,
    int startUs = 0,
    int endUs = 5000000,
    List<int> bytes = const [1, 2, 3, 4],
  }) async {
    final path = '${directory.path}/$id.mp4';
    await File(path).writeAsBytes(bytes);
    return SegmentRecord(
      id: id,
      recordingId: 'recording-1',
      sequence: sequence,
      path: path,
      startOffsetUs: startUs,
      endOffsetUs: endUs,
      sizeBytes: bytes.length,
      sha256: sha256.convert(bytes).toString(),
    );
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('studio-database-');
    db = StudioDatabase.open('${directory.path}/metadata.sqlite');
    db.saveWorkspace(WorkspaceRecord(id: 'workspace-1', name: 'Personal'));
  });
  tearDown(() async {
    db.close();
    await directory.delete(recursive: true);
  });

  test(
    'recovery accepts two paths to one file but rejects copies and changed times',
    () async {
      db.useLocalPathResolver((path) => path);
      db.beginRecording(recording());
      final part = await segment();
      await db.addReadySegment(part);
      final alias =
          '${directory.path}/../${directory.uri.pathSegments.reversed.skip(1).first}/segment-1.mp4';
      SegmentRecord retry(String path, {int? end}) => SegmentRecord.fromJson({
        ...part.toJson(),
        if (end != null) 'endOffsetUs': end,
      }, localPath: path);
      await db.addReadySegment(retry(alias));
      expect(db.segments(part.recordingId).single.path, part.path);
      await expectLater(
        db.addReadySegment(retry(alias, end: part.endOffsetUs + 1)),
        throwsStateError,
      );
      final copy = await File(part.path).copy('${directory.path}/other.mp4');
      await expectLater(db.addReadySegment(retry(copy.path)), throwsStateError);
    },
  );

  test('initial migration enables version three and survives reopening', () {
    expect(db.schemaVersion, 3);
    db.writeSetting('appearance', 'dark');
    db.close();
    db = StudioDatabase.open('${directory.path}/metadata.sqlite');
    expect(db.readSetting('appearance'), 'dark');
    expect(db.workspaces.single.name, 'Personal');
  });
  test('version one migrates without discarding recordings or preferences', () {
    db.beginRecording(recording());
    db.writeSetting('chosen-device', 'device-42');
    db.close();
    final raw = sqlite3.open('${directory.path}/metadata.sqlite');
    raw.execute('DROP TABLE workspace_providers');
    raw.execute('DROP TABLE workspace_participants');
    raw.execute('DROP TABLE devices');
    raw.execute('DROP TABLE participants');
    raw.execute('ALTER TABLE workspaces DROP COLUMN appearance_json');
    raw.execute('ALTER TABLE recordings DROP COLUMN media_json');
    raw.execute('ALTER TABLE segments DROP COLUMN media_json');
    raw.execute('DROP TABLE export_history');
    raw.execute('DROP INDEX recordings_workspace_start');
    raw.execute('PRAGMA user_version=1');
    raw.close();
    db = StudioDatabase.open('${directory.path}/metadata.sqlite');
    expect(db.schemaVersion, 3);
    expect(db.recordings().single.id, 'recording-1');
    expect(db.recordings().single.displayTitle, 'Game');
    expect(db.readSetting('chosen-device'), 'device-42');
  });
  test(
    'daily recording names survive rename, reopening and failed inserts',
    () {
      final thursday = DateTime(2026, 12, 3);
      db.beginRecording(recording(), defaultTitleDate: thursday);
      expect(db.recording('recording-1')!.displayTitle, 'Thursday recording 1');
      db.renameRecording('recording-1', '  Great round  ');
      db.updateMediaMetadata('recording-1', videoCodec: 'h264');
      expect(
        () => db.beginRecording(recording(), defaultTitleDate: thursday),
        throwsA(isA<SqliteException>()),
      );
      db.close();
      db = StudioDatabase.open('${directory.path}/metadata.sqlite');
      final renamed = db.recordings(query: 'great round').single;
      expect(renamed.displayTitle, 'Great round');
      expect(renamed.sourceName, 'Game');
      expect(renamed.videoCodec, 'h264');
      db.beginRecording(
        recording(id: 'recording-2'),
        defaultTitleDate: thursday,
      );
      expect(db.recording('recording-2')!.displayTitle, 'Thursday recording 2');
      db.beginRecording(
        recording(id: 'recording-3'),
        defaultTitleDate: DateTime(2026, 12, 10),
      );
      expect(db.recording('recording-3')!.displayTitle, 'Thursday recording 1');
      db.saveWorkspace(
        WorkspaceRecord(id: 'another-workspace', name: 'Friends'),
      );
      db.beginRecording(
        recording(id: 'recording-4', workspaceId: 'another-workspace'),
        defaultTitleDate: thursday,
      );
      expect(db.recording('recording-4')!.displayTitle, 'Thursday recording 1');
    },
  );
  test('future database versions fail without overwriting existing data', () {
    db.close();
    final raw = sqlite3.open('${directory.path}/metadata.sqlite');
    raw.execute('PRAGMA user_version=99');
    raw.close();
    expect(
      () => StudioDatabase.open('${directory.path}/metadata.sqlite'),
      throwsStateError,
    );
    final check = sqlite3.open('${directory.path}/metadata.sqlite');
    expect(check.select('PRAGMA user_version').first.values.first, 99);
    check.execute('PRAGMA user_version=3');
    check.close();
    db = StudioDatabase.open('${directory.path}/metadata.sqlite');
  });
  test('workspace sharing is explicit and persists independently', () {
    expect(
      () => WorkspaceRecord(
        id: 'invalid',
        name: 'No destination',
        autoShare: true,
      ),
      throwsArgumentError,
    );
    db.saveWorkspace(
      WorkspaceRecord(
        id: 'workspace-2',
        name: 'Friends',
        destinationPath: directory.path,
        autoShare: true,
        timeZone: 'Europe/London',
      ),
    );
    expect(db.workspaces.first.name, 'Friends');
    expect(db.workspaces.first.autoShare, isTrue);
    expect(db.workspaces.last.autoShare, isFalse);
  });
  test('foreign keys reject recordings without a workspace', () {
    expect(
      () => db.beginRecording(recording(workspaceId: 'unknown')),
      throwsA(isA<SqliteException>()),
    );
    expect(db.recordings(), isEmpty);
  });
  test(
    'first captured sample replaces pending UI timing and then freezes',
    () async {
      db.beginRecording(recording());
      final actual = start.add(const Duration(milliseconds: 270));
      db.updateCaptureStart(
        'recording-1',
        startUtc: actual,
        width: 1280,
        height: 720,
        fps: 30,
      );
      final updated = db.recording('recording-1')!;
      expect(updated.startUtc, actual);
      expect(updated.width, 1280);
      expect(updated.fps, 30);
      await db.addReadySegment(await segment());
      expect(
        () => db.updateCaptureStart('recording-1', startUtc: start),
        throwsStateError,
      );
      expect(db.recording('recording-1')!.startUtc, actual);
    },
  );

  test('finishing without usable media is never success', () {
    db.beginRecording(recording());
    expect(
      () => db.finishRecording(
        'recording-1',
        endUtc: start.add(const Duration(seconds: 5)),
      ),
      throwsStateError,
    );
    expect(db.recording('recording-1')!.status, 'recording');
  });
  test(
    'ready segment publication is integrity checked and idempotent',
    () async {
      db.beginRecording(recording());
      final media = await segment();
      await db.addReadySegment(media);
      await db.addReadySegment(media);
      expect(db.segments('recording-1'), hasLength(1));
      db.finishRecording(
        'recording-1',
        endUtc: start.add(const Duration(seconds: 5)),
      );
      expect(db.recording('recording-1')!.status, 'completed');
    },
  );
  test('late media reconciliation keeps active capture active', () async {
    db.beginRecording(recording());
    await db.addReadySegment(await segment());
    db.reconcileFinalizedMedia('recording-1');
    expect(db.recording('recording-1')!.status, 'recording');
    expect(db.recording('recording-1')!.endUtc, isNull);
    db.reconcileFinalizedMedia('recording-1', captureEnded: true);
    expect(db.recording('recording-1')!.status, 'completed');
    expect(
      db.recording('recording-1')!.endUtc,
      start.add(const Duration(seconds: 5)),
    );
  });

  test(
    'late final segments extend completed recordings idempotently',
    () async {
      db.beginRecording(recording());
      await db.addReadySegment(await segment());
      db.finishRecording(
        'recording-1',
        endUtc: start.add(const Duration(seconds: 5)),
      );
      await db.addReadySegment(
        await segment(
          id: 'segment-2',
          sequence: 1,
          startUs: 5000000,
          endUs: 10000000,
        ),
      );
      db.reconcileFinalizedMedia('recording-1');
      db.reconcileFinalizedMedia('recording-1');
      expect(db.recording('recording-1')!.status, 'completed');
      expect(
        db.recording('recording-1')!.endUtc,
        start.add(const Duration(seconds: 10)),
      );
      expect(db.recordingIncident('recording-1'), isNull);
    },
  );

  test(
    'recovered failed footage is usable while incident remains visible',
    () async {
      db.beginRecording(recording());
      db.finishRecording(
        'recording-1',
        endUtc: start.add(const Duration(seconds: 6)),
        status: 'failed',
      );
      await db.addReadySegment(await segment());
      db.reconcileFinalizedMedia('recording-1');
      expect(db.recording('recording-1')!.status, 'completed');
      expect(
        db.recording('recording-1')!.endUtc,
        start.add(const Duration(seconds: 6)),
      );
      expect(
        db.recordingIncident('recording-1'),
        containsPair('previousStatus', 'failed'),
      );
      final incident = db.recordingIncident('recording-1');
      db.reconcileFinalizedMedia('recording-1');
      expect(db.recordingIncident('recording-1'), incident);
    },
  );

  test(
    'reconciliation never turns empty interrupted recordings into success',
    () {
      db.beginRecording(recording());
      db.recoverInterruptedRecordings();
      expect(() => db.reconcileFinalizedMedia('recording-1'), throwsStateError);
      expect(db.recording('recording-1')!.status, 'interrupted');
    },
  );

  test('corrupt input fails before metadata publication', () async {
    db.beginRecording(recording());
    final media = await segment();
    await File(media.path).writeAsBytes([4, 3, 2, 1]);
    await expectLater(db.addReadySegment(media), throwsStateError);
    expect(db.segments('recording-1'), isEmpty);
  });
  test('missing media fails before metadata publication', () async {
    db.beginRecording(recording());
    final media = await segment();
    await File(media.path).delete();
    await expectLater(db.addReadySegment(media), throwsStateError);
    expect(db.segments('recording-1'), isEmpty);
  });
  test(
    'overlapping and duplicate sequence segments roll back cleanly',
    () async {
      db.beginRecording(recording());
      await db.addReadySegment(await segment());
      await expectLater(
        db.addReadySegment(
          await segment(
            id: 'segment-2',
            sequence: 1,
            startUs: 4000000,
            endUs: 9000000,
          ),
        ),
        throwsStateError,
      );
      await expectLater(
        db.addReadySegment(
          await segment(
            id: 'segment-3',
            sequence: 0,
            startUs: 5000000,
            endUs: 10000000,
          ),
        ),
        throwsStateError,
      );
      expect(db.segments('recording-1'), hasLength(1));
      await db.addReadySegment(
        await segment(
          id: 'segment-4',
          sequence: 1,
          startUs: 5000000,
          endUs: 10000000,
        ),
      );
      expect(db.segments('recording-1'), hasLength(2));
    },
  );
  test('crash recovery preserves completed media and original files', () async {
    db.beginRecording(recording());
    final media = await segment();
    await db.addReadySegment(media);
    db.close();
    db = StudioDatabase.open('${directory.path}/metadata.sqlite');
    expect(db.recoverInterruptedRecordings(), 1);
    expect(db.recoverInterruptedRecordings(), 0);
    expect(db.recording('recording-1')!.status, 'interrupted');
    expect(db.segments('recording-1'), hasLength(1));
    expect(await File(media.path).exists(), isTrue);
  });
  test('search treats SQL punctuation and wildcards as literal input', () {
    db.beginRecording(recording(source: "Game_% ' OR 1=1 --"));
    db.beginRecording(recording(id: 'recording-2', source: 'Other'));
    expect(db.recordings(query: "' OR 1=1 --").single.id, 'recording-1');
    expect(db.recordings(query: '%').single.id, 'recording-1');
    expect(db.recordings(workspaceId: 'missing'), isEmpty);
  });
  test(
    'midnight recording remains one logical recording with UTC start',
    () async {
      db.beginRecording(recording());
      await db.addReadySegment(await segment());
      db.finishRecording(
        'recording-1',
        endUtc: start.add(const Duration(minutes: 20)),
      );
      expect(db.recordings(), hasLength(1));
      expect(db.recordings().single.startUtc, start);
      expect(db.recordings().single.endUtc!.day, 3);
    },
  );
  test(
    'versioned manifests omit absolute private paths and never overwrite',
    () async {
      db.beginRecording(recording());
      final media = await segment();
      await db.addReadySegment(media);
      final output = '${directory.path}/manifest.json';
      await db.writeManifest('recording-1', output);
      final json = jsonDecode(await File(output).readAsString()) as Map;
      expect(json['schemaVersion'], 2);
      expect((json['segments'] as List).single['path'], 'segment-1.mp4');
      expect(
        await File(output).readAsString(),
        isNot(contains(directory.path)),
      );
      await expectLater(
        db.writeManifest('recording-1', output),
        throwsStateError,
      );
    },
  );
  test(
    'missing local footage can be restored to verified downloaded bytes',
    () async {
      db.beginRecording(recording());
      final original = await segment();
      await db.addReadySegment(original);
      final replacement = await File(
        original.path,
      ).copy('${directory.path}/downloaded.mp4');
      await File(original.path).delete();
      await db.restoreSegmentFile(original.id, replacement.path);
      expect(db.segments('recording-1').single.path, replacement.path);
      expect(db.segments('recording-1').single.sha256, original.sha256);
      db.close();
      db = StudioDatabase.open('${directory.path}/metadata.sqlite');
      expect(db.segments('recording-1').single.path, replacement.path);
      expect(await replacement.exists(), isTrue);
    },
  );

  test(
    'restoration refuses existing originals, corrupt bytes and symbolic links',
    () async {
      db.beginRecording(recording());
      final original = await segment();
      await db.addReadySegment(original);
      final replacement = await File(
        original.path,
      ).copy('${directory.path}/replacement.mp4');
      await expectLater(
        db.restoreSegmentFile(original.id, replacement.path),
        throwsStateError,
      );
      expect(db.segments('recording-1').single.path, original.path);
      expect(await File(original.path).exists(), isTrue);
      await File(original.path).delete();
      await replacement.writeAsBytes([4, 3, 2, 1]);
      await expectLater(
        db.restoreSegmentFile(original.id, replacement.path),
        throwsStateError,
      );
      expect(db.segments('recording-1').single.path, original.path);
      if (!Platform.isWindows) {
        final link = await Link(
          '${directory.path}/linked.mp4',
        ).create(replacement.path);
        await expectLater(
          db.restoreSegmentFile(original.id, link.path),
          throwsStateError,
        );
        expect(await link.exists(), isTrue);
      }
      expect(await replacement.exists(), isTrue);
    },
  );

  test(
    'corrupt local footage can be repaired while retaining both files',
    () async {
      db.beginRecording(recording());
      final original = await segment();
      await db.addReadySegment(original);
      final replacement = await File(
        original.path,
      ).copy('${directory.path}/redownloaded.mp4');
      await File(original.path).writeAsBytes([4, 3, 2, 1]);
      await expectLater(
        db.restoreSegmentFile(original.id, replacement.path),
        throwsStateError,
      );
      await db.restoreSegmentFile(
        original.id,
        replacement.path,
        replaceInvalidExisting: true,
      );
      expect(db.segments('recording-1').single.path, replacement.path);
      expect(await File(original.path).readAsBytes(), [4, 3, 2, 1]);
      expect(await replacement.readAsBytes(), [1, 2, 3, 4]);
      expect(db.segments('recording-1').single.sha256, original.sha256);
    },
  );

  test(
    'repair permission never relocates a valid existing local copy',
    () async {
      db.beginRecording(recording());
      final original = await segment();
      await db.addReadySegment(original);
      final replacement = await File(
        original.path,
      ).copy('${directory.path}/extra-copy.mp4');
      await expectLater(
        db.restoreSegmentFile(
          original.id,
          replacement.path,
          replaceInvalidExisting: true,
        ),
        throwsStateError,
      );
      expect(db.segments('recording-1').single.path, original.path);
      expect(await File(original.path).exists(), isTrue);
      expect(await replacement.exists(), isTrue);
    },
  );

  test(
    'segment replay preserves stronger remote confirmation metadata',
    () async {
      db.beginRecording(recording());
      final original = await segment();
      await db.addReadySegment(original);
      SegmentRecord withRef({required bool verified}) => SegmentRecord(
        id: original.id,
        recordingId: original.recordingId,
        sequence: original.sequence,
        path: original.path,
        startOffsetUs: original.startOffsetUs,
        endOffsetUs: original.endOffsetUs,
        sizeBytes: original.sizeBytes,
        sha256: original.sha256,
        remoteReferences: [
          RemoteMediaReference(
            providerId: 'folder',
            key: 'recording/Part000.mp4',
            providerConfirmed: true,
            integrityVerified: verified,
          ),
        ],
      );
      await db.addReadySegment(withRef(verified: false));
      await db.addReadySegment(withRef(verified: true));
      await db.addReadySegment(original);
      final restored = db.segments('recording-1').single;
      expect(restored.remoteReferences, hasLength(1));
      expect(restored.remoteReferences.single.providerConfirmed, isTrue);
      expect(restored.remoteReferences.single.integrityVerified, isTrue);
    },
  );

  test(
    'final validated media end supersedes a delayed provisional UI stop',
    () async {
      db.beginRecording(recording());
      await db.addReadySegment(await segment(endUs: 4000000));
      db.finishRecording(
        'recording-1',
        endUtc: start.add(const Duration(seconds: 18)),
      );
      await db.addReadySegment(
        await segment(
          id: 'segment-2',
          sequence: 1,
          startUs: 4000000,
          endUs: 8000000,
        ),
      );
      db.markCaptureComplete(
        'recording-1',
        expectedSegmentCount: 2,
        endUtc: start.add(const Duration(seconds: 18)),
      );
      expect(db.recordingMediaComplete('recording-1'), isTrue);
      expect(
        db.recording('recording-1')!.endUtc,
        start.add(const Duration(seconds: 8)),
      );
    },
  );

  test(
    'pending expected parts retain provisional end until media is complete',
    () async {
      db.beginRecording(recording());
      await db.addReadySegment(await segment(endUs: 4000000));
      db.finishRecording(
        'recording-1',
        endUtc: start.add(const Duration(seconds: 18)),
      );
      db.markCaptureComplete('recording-1', expectedSegmentCount: 2);
      db.reconcileFinalizedMedia('recording-1');
      expect(db.recordingMediaComplete('recording-1'), isFalse);
      expect(db.recording('recording-1')!.status, 'interrupted');
      expect(db.recordingIncident('recording-1'), isNull);
      expect(
        db.recording('recording-1')!.endUtc,
        start.add(const Duration(seconds: 18)),
      );
      await db.addReadySegment(
        await segment(
          id: 'segment-2',
          sequence: 1,
          startUs: 4000000,
          endUs: 8000000,
        ),
      );
      db.reconcileFinalizedMedia('recording-1');
      expect(db.recordingMediaComplete('recording-1'), isTrue);
      expect(
        db.recording('recording-1')!.endUtc,
        start.add(const Duration(seconds: 8)),
      );
    },
  );

  test(
    'recovery preserves the confirmed active UUID and interrupts only stale rows',
    () async {
      db.saveWorkspace(
        WorkspaceRecord(id: 'workspace-2', name: 'Another workspace'),
      );
      db.beginRecording(recording());
      db.beginRecording(
        recording(id: 'stale-recording', workspaceId: 'workspace-2'),
      );
      final media = await segment();
      await db.addReadySegment(media);
      db.beginRecording(recording(id: 'failed-recording'));
      db.finishRecording(
        'failed-recording',
        endUtc: start.add(const Duration(seconds: 1)),
        status: 'failed',
      );
      expect(
        db.recoverInterruptedRecordings(exceptRecordingId: 'recording-1'),
        1,
      );
      expect(db.recording('recording-1')!.status, 'recording');
      expect(db.recording('stale-recording')!.status, 'interrupted');
      expect(db.recording('failed-recording')!.status, 'failed');
      expect(db.segments('recording-1'), hasLength(1));
      expect(await File(media.path).exists(), isTrue);
      expect(
        db.recoverInterruptedRecordings(exceptRecordingId: 'recording-1'),
        0,
      );
    },
  );

  test(
    'unknown active UUID cannot change recording state across workspaces',
    () {
      db.saveWorkspace(
        WorkspaceRecord(id: 'workspace-2', name: 'Another workspace'),
      );
      db.beginRecording(recording());
      db.beginRecording(
        recording(id: 'other-recording', workspaceId: 'workspace-2'),
      );
      expect(
        () => db.recoverInterruptedRecordings(
          exceptRecordingId: 'unknown-recording',
        ),
        throwsStateError,
      );
      expect(db.recordings().map((r) => r.status), everyElement('recording'));
      expect(
        () => db.recoverInterruptedRecordings(exceptRecordingId: '../invalid'),
        throwsFormatException,
      );
      expect(db.recordings().map((r) => r.status), everyElement('recording'));
    },
  );

  test(
    'confirmed surviving native capture resumes a saved prefix without changing media',
    () async {
      db.beginRecording(recording());
      final part = await segment();
      await db.addReadySegment(part);
      db.finishRecording(
        'recording-1',
        endUtc: start.add(const Duration(seconds: 5)),
      );
      final resumed = db.resumeConfirmedRecording('recording-1');
      expect(resumed.status, 'recording');
      expect(resumed.endUtc, isNull);
      expect(resumed.startUtc, start);
      expect(db.segments('recording-1').single.path, part.path);
      expect(db.segments('recording-1').single.sha256, part.sha256);
      expect(await File(part.path).exists(), isTrue);
      expect(db.resumeConfirmedRecording('recording-1').status, 'recording');
    },
  );

  test(
    'confirmed interrupted prefix can resume but strong final metadata cannot reopen',
    () async {
      db.beginRecording(recording());
      await db.addReadySegment(await segment());
      db.recoverInterruptedRecordings();
      expect(db.resumeConfirmedRecording('recording-1').status, 'recording');
      db.markCaptureComplete('recording-1', expectedSegmentCount: 1);
      final before = db.recording('recording-1')!.toJson();
      expect(
        () => db.resumeConfirmedRecording('recording-1'),
        throwsStateError,
      );
      expect(db.recording('recording-1')!.toJson(), before);
    },
  );

  test('failed unknown or expected-count prefixes are never reopened', () {
    db.beginRecording(recording());
    db.finishRecording(
      'recording-1',
      endUtc: start.add(const Duration(seconds: 1)),
      status: 'failed',
    );
    expect(() => db.resumeConfirmedRecording('recording-1'), throwsStateError);
    expect(db.recording('recording-1')!.status, 'failed');
    expect(() => db.resumeConfirmedRecording('missing'), throwsStateError);
    db.beginRecording(
      recording(id: 'expected').copyWith(expectedSegmentCount: 2),
    );
    expect(() => db.resumeConfirmedRecording('expected'), throwsStateError);
    expect(db.recording('expected')!.expectedSegmentCount, 2);
  });

  test('invalid metadata is rejected before any SQL mutation', () {
    expect(
      () => WorkspaceRecord(id: '../escape', name: 'Invalid'),
      throwsFormatException,
    );
    expect(() => WorkspaceRecord(id: 'valid', name: ''), throwsFormatException);
    expect(
      () => RecordingRecord(
        id: 'valid',
        workspaceId: 'workspace-1',
        creatorName: 'Player',
        sourceName: 'Game',
        startUtc: DateTime(2026),
      ),
      throwsArgumentError,
    );
    expect(
      () => SegmentRecord(
        id: 'valid',
        recordingId: 'recording-1',
        sequence: 0,
        path: '../escape.mp4',
        startOffsetUs: 0,
        endOffsetUs: 10,
        sizeBytes: 1,
        sha256: 'a' * 64,
      ),
      throwsFormatException,
    );
    expect(() => recording().toJson()['startUtc'], returnsNormally);
  });
}
