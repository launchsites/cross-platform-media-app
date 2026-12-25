import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_media/studio_media.dart';
import 'package:studio_storage/studio_storage.dart';

// Reuse the explicitly test-only event engine, never a production substitute.
import 'recording_lifecycle_test.dart' show LifecycleTestEngine, waitUntil;

import 'fixture_media_tools.dart';

void main() {
  late Directory fixtureDirectory, root, shared;
  late File fixture;
  late Duration duration;
  final controllers = <WorkspaceController>[];
  final engines = <WorkspaceController, LifecycleTestEngine>{};
  final start = DateTime.utc(2026, 12, 3, 14);
  setUpAll(() async {
    fixtureDirectory = await Directory.systemTemp.createTemp(
      'studio-startup-fixture-',
    );
    fixture = File(p.join(fixtureDirectory.path, 'actual.mp4'));
    final result = await Process.run('ffmpeg', [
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
    expect(result.exitCode, 0, reason: result.stderr.toString());
    duration = (await MediaProbe(
      MediaToolchain(ffmpegPath: 'ffmpeg', ffprobePath: 'ffprobe'),
    ).inspect(fixture.path, fullDecode: true)).duration;
  });
  tearDownAll(() async => fixtureDirectory.delete(recursive: true));
  setUp(() async {
    root = await Directory.systemTemp.createTemp('studio-controller-recovery-');
    shared = await Directory(p.join(root.path, 'sharing')).create();
  });
  tearDown(() async {
    for (final controller in controllers.reversed) {
      await controller.shutdown();
      controller.dispose();
    }
    controllers.clear();
    engines.clear();
    await root.delete(recursive: true);
  });

  WorkspaceController newController() {
    late WorkspaceController controller;
    controller = WorkspaceController(
      applicationDirectory: root,
      recordingEngineFactory: (support) {
        final engine = LifecycleTestEngine(support, fixture, duration, start);
        engines[controller] = engine;
        return engine;
      },
      ffmpegExecutable: fixtureMediaTool('ffmpeg'),
      ffprobeExecutable: fixtureMediaTool('ffprobe'),
    );
    controllers.add(controller);
    return controller;
  }

  for (final scenario in [
    'duplicate',
    'different channel',
    'ambiguous',
    'sharing off',
  ]) {
    test('Telegram workspace recovery: $scenario', () async {
      final db = StudioDatabase.open(p.join(root.path, 'metadata.sqlite'));
      for (final id in [
        'owner',
        if (scenario == 'ambiguous') 'other',
        'selected',
      ]) {
        db.saveWorkspace(
          WorkspaceRecord(
            id: id,
            name: 'Friends',
            storageProviderId: 'telegram',
            autoShare: id != 'selected' || scenario != 'sharing off',
            storageDestinationId:
                id == 'selected' && scenario == 'different channel'
                ? '-100101'
                : '-100100',
          ),
        );
        if (id != 'selected') {
          db.beginRecording(
            RecordingRecord(
              id: 'take-$id',
              workspaceId: id,
              creatorName: 'Player',
              sourceName: 'Console',
              startUtc: start,
            ),
          );
        }
      }
      db.writeSetting('workspaceId', 'selected');
      db.close();
      final controller = newController();
      await controller.initialize();
      expect(controller.error, isNull);
      final expected = scenario == 'duplicate' ? 'owner' : 'selected';
      expect(controller.workspace!.id, expected);
      expect(controller.database!.readSetting('workspaceId'), expected);
      expect(
        controller.database!.recording('take-owner')!.workspaceId,
        'owner',
      );
      expect(
        controller.database!.workspaces.length,
        scenario == 'ambiguous' ? 3 : 2,
      );
    });
  }

  Future<
    ({String id, String workspaceId, SegmentRecord part, String manifestPath})
  >
  recordLocally() async {
    final controller = newController();
    await controller.initialize();
    expect(controller.error, isNull);
    await controller.saveWorkspace(
      WorkspaceRecord(
        id: controller.workspace!.id,
        name: 'Private local recordings',
        destinationPath: shared.path,
        autoShare: false,
      ),
    );
    await controller.reconnect();
    await controller.selectSource(
      LifecycleTestEngine.source,
      selectedFormat: LifecycleTestEngine.source.formats.single,
      rate: 30,
    );
    await controller.start();
    final id = controller.activeRecordingId!;
    await engines[controller]!.publishPart();
    await waitUntil(() => controller.database!.segments(id).length == 1);
    await controller.stop();
    final part = controller.database!.segments(id).single;
    final manifestPath = p.join(
      p.dirname(part.path),
      'Recording Final Manifest.json',
    );
    await waitUntil(() => File(manifestPath).existsSync());
    expect(controller.database!.recordingMediaComplete(id), isTrue);
    final bytes = await StudioDatabase.readManifestBytes(manifestPath);
    final manifest = jsonDecode(utf8.decode(bytes)) as Map;
    expect((manifest['completion'] as Map)['captureComplete'], isTrue);
    expect((manifest['completion'] as Map)['expectedSegmentCount'], 1);
    expect((manifest['completion'] as Map)['recordingComplete'], isTrue);
    expect(
      controller.jobs,
      isEmpty,
      reason: 'Local recording must not imply sharing consent.',
    );
    final workspaceId = controller.workspace!.id;
    await controller.shutdown();
    return (
      id: id,
      workspaceId: workspaceId,
      part: part,
      manifestPath: manifestPath,
    );
  }

  Future<void> expectSafeLocalRecording(
    WorkspaceController controller,
    String id,
    SegmentRecord originalPart,
  ) async {
    final record = controller.database!.recording(id)!;
    expect(record.captureComplete, isTrue);
    expect(record.expectedSegmentCount, 1);
    expect(record.status, 'completed');
    expect(record.startUtc, start);
    expect(record.endUtc, start.add(duration));
    expect(controller.database!.recordingMediaComplete(id), isTrue);
    final part = controller.database!.segments(id).single;
    // A Windows temp directory can be provided as an 8.3 alias and restored
    // from the manifest as its full path. Both must identify the same file.
    expect(
      await FileSystemEntity.identical(part.path, originalPart.path),
      isTrue,
    );
    expect(part.sha256, originalPart.sha256);
    expect(await sha256File(File(part.path)), originalPart.sha256);
    expect(controller.jobs, isEmpty);
    expect(
      await LocalFolderProvider(
        id: 'independent-audit',
        root: shared,
      ).list().toList(),
      isEmpty,
    );
  }

  test(
    'corrupt metadata rebuilds authoritative offline recording from its final manifest without sharing',
    () async {
      final saved = await recordLocally();
      final finalBytes = await StudioDatabase.readManifestBytes(
        saved.manifestPath,
      );
      final broken = utf8.encode('preserve corrupted recording index exactly');
      await File(
        p.join(root.path, 'metadata.sqlite'),
      ).writeAsBytes(broken, flush: true);
      final controller = newController();
      await controller.initialize();
      expect(controller.error, isNull);
      expect(controller.notice, contains('rebuilt from saved manifests'));
      await expectSafeLocalRecording(controller, saved.id, saved.part);
      final restoredWorkspace = controller.database!.workspaces.singleWhere(
        (w) => w.id == saved.workspaceId,
      );
      expect(restoredWorkspace.autoShare, isFalse);
      expect(
        restoredWorkspace.destinationPath,
        isNull,
        reason:
            'Recovered manifests must not restore sharing destinations or consent.',
      );
      expect(controller.database!.readSetting('sharing.${saved.id}'), isNull);
      expect(
        await StudioDatabase.readManifestBytes(saved.manifestPath),
        finalBytes,
      );
      final quarantine = root.listSync().singleWhere(
        (f) => p.basename(f.path).startsWith('metadata.sqlite.corrupt-'),
      );
      expect(
        await File(
          p.join(quarantine.path, 'before-open', 'metadata.sqlite'),
        ).readAsBytes(),
        broken,
      );
      expect(
        await File(
          p.join(quarantine.path, 'after-failed-open', 'metadata.sqlite'),
        ).readAsBytes(),
        broken,
      );
    },
  );

  test(
    'corrupt transfer queue retains media and metadata without claiming old jobs were restored',
    () async {
      final saved = await recordLocally();
      final bytes = await StudioDatabase.readManifestBytes(saved.manifestPath);
      final beforeRecording =
          (jsonDecode(utf8.decode(bytes)) as Map)['recording'];
      final oldQueue = TransferDatabase.open(
        p.join(root.path, 'transfers.sqlite'),
      );
      oldQueue.enqueue(
        id: 'previous-manual-file-selection',
        providerId: saved.workspaceId,
        direction: TransferDirection.upload,
        localPath: saved.part.path,
        remoteKey: 'shared-files/previous-manual.mp4',
      );
      oldQueue.setStatus(
        'previous-manual-file-selection',
        TransferStatus.paused,
      );
      oldQueue.close();
      final broken = utf8.encode('preserve corrupted transfer queue exactly');
      await File(
        p.join(root.path, 'transfers.sqlite'),
      ).writeAsBytes(broken, flush: true);
      final controller = newController();
      await controller.initialize();
      expect(controller.error, isNull);
      expect(controller.notice, contains('reselect any other files'));
      await expectSafeLocalRecording(controller, saved.id, saved.part);
      expect(controller.workspace!.destinationPath, shared.path);
      expect(controller.workspace!.autoShare, isFalse);
      expect(
        controller.jobs.any(
          (job) => job.id == 'previous-manual-file-selection',
        ),
        isFalse,
      );
      final quarantine = root.listSync().singleWhere(
        (f) => p.basename(f.path).startsWith('transfers.sqlite.corrupt-'),
      );
      expect(
        await File(
          p.join(quarantine.path, 'before-open', 'transfers.sqlite'),
        ).readAsBytes(),
        broken,
      );
      expect(
        await File(
          p.join(quarantine.path, 'after-failed-open', 'transfers.sqlite'),
        ).readAsBytes(),
        broken,
      );
      expect(
        controller.database!.recording(saved.id)!.toJson(),
        beforeRecording,
      );
      expect(await File(saved.manifestPath).exists(), isTrue);
      expect(
        root.listSync().where(
          (f) => p.basename(f.path).startsWith('metadata.sqlite.corrupt-'),
        ),
        isEmpty,
      );
    },
  );

  test(
    'future metadata schema fails safely and same-controller retry releases queue ownership',
    () async {
      final saved = await recordLocally();
      final metadataPath = p.join(root.path, 'metadata.sqlite');
      final raw = sqlite3.open(metadataPath);
      final supportedVersion =
          raw.select('PRAGMA user_version').first.values.first as int;
      raw.execute('PRAGMA user_version=99');
      raw.close();
      final futureBytes = await File(metadataPath).readAsBytes();
      final controller = newController();
      await controller.initialize();
      expect(controller.loading, isFalse);
      expect(controller.error, contains('newer application'));
      expect(controller.database, isNull);
      expect(controller.transferDatabase, isNull);
      expect(controller.transfers, isNull);
      expect(await File(metadataPath).readAsBytes(), futureBytes);
      expect(
        root.listSync().where((f) => f.path.contains('.corrupt-')),
        isEmpty,
      );
      final independentOwner = TransferDatabase.open(
        p.join(root.path, 'transfers.sqlite'),
      );
      independentOwner.close();
      final repaired = sqlite3.open(metadataPath);
      repaired.execute('PRAGMA user_version=$supportedVersion');
      repaired.close();
      await controller.initialize();
      expect(controller.error, isNull);
      await expectSafeLocalRecording(controller, saved.id, saved.part);
      final sameDatabase = controller.database;
      await controller.initialize();
      expect(
        identical(controller.database, sameDatabase),
        isTrue,
        reason: 'Ready initialization must not create another queue owner.',
      );
    },
  );
}
