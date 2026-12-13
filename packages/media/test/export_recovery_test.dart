import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:studio_media/studio_media.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory, registry;
  late File source;
  late ExportRequest request;
  late MediaProcessor processor;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('export-recovery-test-');
    registry = Directory(p.join(directory.path, 'private-recovery'));
    source = File(p.join(directory.path, 'original.mp4'));
    final generated = await Process.run('ffmpeg', [
      '-nostdin',
      '-v',
      'error',
      '-f',
      'lavfi',
      '-i',
      'testsrc2=size=64x64:rate=30:duration=1',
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
      source.path,
    ]);
    expect(generated.exitCode, 0, reason: '${generated.stderr}');
    request = _request(source.path, p.join(directory.path, 'Editing'));
    processor = MediaProcessor(recoveryDirectory: registry);
  });
  tearDown(() async => directory.delete(recursive: true));
  Future<void> interrupt() async {
    await expectLater(
      processor.prepareExport(
        request,
        onProgress: (phase, completed, total) {
          if (phase == 'Recording prepared' && completed == 1)
            throw StateError('Injected interruption after durable checkpoint');
        },
      ),
      throwsStateError,
    );
  }

  Future<Map<String, dynamic>> journal() async =>
      jsonDecode(
            await File(
              p.join(registry.path, 'stable-export.json'),
            ).readAsString(),
          )
          as Map<String, dynamic>;

  test(
    'a same-size original replacement during processing prevents publication and retains checkpoints',
    () async {
      final original = await source.readAsBytes();
      var replaced = false;
      await expectLater(
        processor.prepareExport(
          request,
          onProgress: (phase, _, _) {
            if (phase == 'Publishing export') {
              final changed = original.toList();
              changed[changed.length - 1] ^= 1;
              source.writeAsBytesSync(changed, flush: true);
              replaced = true;
            }
          },
        ),
        throwsA(isA<MediaException>()),
      );
      expect(replaced, true);
      expect(Directory(request.destinationDirectory).existsSync(), false);
      final saved = await journal();
      expect(saved['state'], 'interrupted');
      expect((saved['checkpoints'] as Map), hasLength(2));
      expect(Directory(saved['stage'] as String).existsSync(), true);

      // Restoring the original permits the same operation to recover its
      // already-validated media rather than overwriting or losing that work.
      await source.writeAsBytes(original, flush: true);
      final phases = <String>[];
      final result = await processor.prepareExport(
        request,
        onProgress: (phase, _, _) => phases.add(phase),
      );
      expect(
        phases.where((phase) => phase == 'Recovered recording'),
        hasLength(2),
      );
      expect(await result.directory.exists(), true);
      expect(await source.readAsBytes(), original);
    },
  );

  test(
    'resumes validated recording checkpoints and reuses a published receipt without overwriting files',
    () async {
      final original = await source.readAsBytes();
      await interrupt();
      final report = await processor.recoverInterruptedExports();
      expect(report.pending, hasLength(1));
      expect(report.pending.single.completedRecordings, 1);
      final data = await journal();
      final checkpoint = (data['checkpoints'] as Map)['0'] as Map;
      final first = (checkpoint['files'] as List).first as Map;
      final retained = File(
        p.join(data['stage'] as String, first['name'] as String),
      );
      final modified = await retained.lastModified();
      final phases = <String>[];
      final restarted = MediaProcessor(recoveryDirectory: registry);
      final result = await restarted.prepareExport(
        request,
        onProgress: (phase, _, _) => phases.add(phase),
      );
      expect(phases, contains('Recovered recording'));
      expect(
        await File(
          p.join(result.directory.path, first['name'] as String),
        ).lastModified(),
        modified,
      );
      expect((result.manifest['recordings'] as List), hasLength(2));
      final complete = await restarted.prepareExport(request);
      expect(complete.directory.path, result.directory.path);
      expect(
        await File(
          p.join(result.directory.path, first['name'] as String),
        ).lastModified(),
        modified,
      );
      expect(
        (await restarted.recoverInterruptedExports()).published,
        hasLength(1),
      );
      await expectLater(
        restarted.discardInterruptedExport('stable-export'),
        throwsA(isA<MediaException>()),
      );
      expect(await source.readAsBytes(), original);
    },
  );

  test(
    'actual process death releases the lease and a new process reuses the flushed checkpoint',
    () async {
      final worker = File(p.join(directory.path, 'worker.dart'));
      final signal = File(p.join(directory.path, 'checkpoint-ready'));
      await worker.writeAsString(_workerSource);
      var cursor = Directory.current;
      while (!await File(
        p.join(cursor.path, '.dart_tool', 'package_config.json'),
      ).exists()) {
        if (cursor.parent.path == cursor.path)
          throw StateError('Workspace package configuration not found.');
        cursor = cursor.parent;
      }
      final child = await Process.start(Platform.resolvedExecutable, [
        '--packages=${p.join(cursor.path, '.dart_tool', 'package_config.json')}',
        worker.path,
        jsonEncode({
          'source': source.path,
          'target': request.destinationDirectory,
          'registry': registry.path,
          'signal': signal.path,
        }),
      ]);
      final errors = StringBuffer();
      child.stdout.drain<void>();
      child.stderr.transform(utf8.decoder).listen(errors.write);
      try {
        final deadline = DateTime.now().add(const Duration(seconds: 45));
        while (!await signal.exists()) {
          if (DateTime.now().isAfter(deadline))
            throw StateError('Worker checkpoint missing: $errors');
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        // Another app window cannot start writing into the active worker's stage.
        await expectLater(
          processor.prepareExport(request),
          throwsA(isA<MediaException>()),
        );
        child.kill(
          Platform.isWindows ? ProcessSignal.sigterm : ProcessSignal.sigkill,
        );
        await child.exitCode;
        final data = await journal();
        expect((data['checkpoints'] as Map).length, 1);
        final phases = <String>[];
        final result = await MediaProcessor(recoveryDirectory: registry)
            .prepareExport(
              request,
              onProgress: (phase, _, _) => phases.add(phase),
            );
        expect(phases, contains('Recovered recording'));
        expect(await result.directory.exists(), true);
      } finally {
        child.kill();
        await child.exitCode;
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'an incomplete checkpoint file inventory is rebuilt from original media',
    () async {
      await interrupt();
      final data = await journal();
      final checkpoint = (data['checkpoints'] as Map)['0'] as Map;
      final inventory = checkpoint['files'] as List;
      expect(inventory, hasLength(2));
      checkpoint['files'] = [inventory.first];
      await File(
        p.join(registry.path, 'stable-export.json'),
      ).writeAsString(jsonEncode(data), flush: true);
      final phases = <String>[];
      final result = await processor.prepareExport(
        request,
        onProgress: (phase, _, _) => phases.add(phase),
      );
      expect(phases, isNot(contains('Recovered recording')));
      for (final entry in result.manifest['recordings'] as List) {
        expect(
          await File(
            p.join(result.directory.path, entry['videoFile'] as String),
          ).exists(),
          true,
        );
        for (final audio in entry['audioTracks'] as List) {
          expect(
            await File(
              p.join(result.directory.path, audio['file'] as String),
            ).exists(),
            true,
          );
        }
      }
    },
  );

  test('a checkpoint cannot impersonate another recording index', () async {
    await interrupt();
    final data = await journal();
    final checkpoint = (data['checkpoints'] as Map)['0'] as Map;
    (checkpoint['entry'] as Map)['id'] = 'two';
    await File(
      p.join(registry.path, 'stable-export.json'),
    ).writeAsString(jsonEncode(data), flush: true);
    final phases = <String>[];
    final result = await processor.prepareExport(
      request,
      onProgress: (phase, _, _) => phases.add(phase),
    );
    expect(phases, isNot(contains('Recovered recording')));
    expect(
      (result.manifest['recordings'] as List).map((entry) => entry['id']),
      ['one', 'two'],
    );
  });

  test(
    'published manifests must retain their validated recording and file bindings',
    () async {
      final result = await processor.prepareExport(request);
      final manifestFile = File(
        p.join(result.directory.path, 'Recording Manifest.json'),
      );
      final original = await manifestFile.readAsString();
      final manifest = jsonDecode(original) as Map;
      final entries = manifest['recordings'] as List;
      (entries.first as Map)['videoFile'] = (entries.last as Map)['videoFile'];
      await manifestFile.writeAsString(jsonEncode(manifest), flush: true);
      await expectLater(
        processor.prepareExport(request),
        throwsA(isA<MediaException>()),
      );
      final report = await processor.recoverInterruptedExports();
      expect(report.published, isEmpty);
      expect(report.issues, isNotEmpty);
      expect(await source.exists(), true);
      expect(await result.directory.exists(), true);
      await manifestFile.writeAsString(original, flush: true);
      expect(
        (await processor.prepareExport(request)).directory.path,
        result.directory.path,
      );
    },
  );

  test(
    'corrupted checkpoint rebuilds from originals; changed settings cannot silently reuse a request',
    () async {
      await interrupt();
      final data = await journal();
      final first =
          (((data['checkpoints'] as Map)['0'] as Map)['files'] as List).first
              as Map;
      await File(
        p.join(data['stage'] as String, first['name'] as String),
      ).writeAsBytes([1, 2, 3]);
      final changed = _request(
        source.path,
        request.destinationDirectory,
        offset: const Duration(milliseconds: 5),
      );
      await expectLater(
        processor.prepareExport(changed),
        throwsA(isA<MediaException>()),
      );
      final phases = <String>[];
      final result = await processor.prepareExport(
        request,
        onProgress: (phase, _, _) => phases.add(phase),
      );
      expect(phases, isNot(contains('Recovered recording')));
      final record = (result.manifest['recordings'] as List).first as Map;
      expect(
        (await MediaProbe(const MediaToolchain()).inspect(
          p.join(result.directory.path, record['videoFile'] as String),
        )).videoDuration,
        const Duration(seconds: 1),
      );
    },
  );

  test(
    'cleanup of an older owned stage never removes a newer export at the same destination',
    () async {
      await interrupt();
      final old = await journal();
      final newer = ExportRequest(
        exportId: 'newer-export',
        resumeInterrupted: false,
        destinationDirectory: request.destinationDirectory,
        recordings: request.recordings
            .map(
              (r) => ExportRecording(
                id: r.id,
                creatorDisplayName: r.creatorDisplayName,
                startUtc: r.startUtc,
                manualOffset: const Duration(milliseconds: 10),
                segments: r.segments,
              ),
            )
            .toList(),
      );
      final result = await processor.prepareExport(newer);
      final exported = (result.manifest['recordings'] as List).first as Map;
      final video = File(
        p.join(result.directory.path, exported['videoFile'] as String),
      );
      final retained = await video.readAsBytes();
      final report = await processor.recoverInterruptedExports(
        cleanupStaleAfter: Duration.zero,
      );
      expect(report.cleanedExportIds, contains('stable-export'));
      expect(await Directory(old['stage'] as String).exists(), false);
      expect(await video.readAsBytes(), retained);
      expect(report.published.single.exportId, 'newer-export');
    },
  );

  test('a cancelled recovery scan never starts stale cleanup', () async {
    await interrupt();
    final data = await journal();
    final stage = Directory(data['stage'] as String);
    final cancellation = MediaCancellation()..cancel();
    await expectLater(
      processor.recoverInterruptedExports(
        cleanupStaleAfter: Duration.zero,
        cancellation: cancellation,
      ),
      throwsA(isA<MediaCancelled>()),
    );
    expect(await stage.exists(), true);
    expect(await source.exists(), true);
    expect((await processor.recoverInterruptedExports()).pending, hasLength(1));
  });

  test(
    'stale cleanup refuses unknown files, symlinks and missing originals',
    () async {
      await interrupt();
      final data = await journal();
      final stage = Directory(data['stage'] as String);
      final unowned = File(p.join(stage.path, 'important-original.txt'));
      await unowned.writeAsString('keep');
      var report = await processor.recoverInterruptedExports(
        cleanupStaleAfter: Duration.zero,
      );
      expect(report.cleanedExportIds, isEmpty);
      expect(report.issues, isNotEmpty);
      expect(await unowned.readAsString(), 'keep');
      await unowned.delete();
      if (!Platform.isWindows) {
        final link = Link(p.join(stage.path, 'unexpected-link'));
        await link.create(source.path);
        report = await processor.recoverInterruptedExports(
          cleanupStaleAfter: Duration.zero,
        );
        expect(report.cleanedExportIds, isEmpty);
        expect(await source.exists(), true);
        await link.delete();
      }
      final relocated = await source.rename(
        p.join(directory.path, 'original-relocated.mp4'),
      );
      report = await processor.recoverInterruptedExports(
        cleanupStaleAfter: Duration.zero,
      );
      expect(report.cleanedExportIds, isEmpty);
      expect(await stage.exists(), true);
      await relocated.rename(source.path);
      report = await processor.recoverInterruptedExports(
        cleanupStaleAfter: Duration.zero,
      );
      expect(report.cleanedExportIds, ['stable-export']);
      expect(await stage.exists(), false);
      expect(await source.exists(), true);
    },
  );
}

ExportRequest _request(
  String source,
  String target, {
  Duration offset = Duration.zero,
}) => ExportRequest(
  exportId: 'stable-export',
  destinationDirectory: target,
  recordings: [
    for (final id in ['one', 'two'])
      ExportRecording(
        id: id,
        creatorDisplayName: id,
        startUtc: DateTime.utc(2026, 12, 3),
        manualOffset: offset,
        segments: [MediaSegment(path: source, sequence: 0, closed: true)],
      ),
  ],
);
const _workerSource = r'''
import 'dart:convert';import 'dart:io';import 'package:studio_media/studio_media.dart';
Future<void> main(List<String> args) async {
 final data=jsonDecode(args.single) as Map<String,dynamic>;
 final request=ExportRequest(exportId:'stable-export',destinationDirectory:data['target'] as String,recordings:[
  for(final id in ['one','two']) ExportRecording(id:id,creatorDisplayName:id,startUtc:DateTime.utc(2026,12,3),
   segments:[MediaSegment(path:data['source'] as String,sequence:0,closed:true)])]);
 await MediaProcessor(recoveryDirectory:Directory(data['registry'] as String)).prepareExport(request,
  onProgress:(phase,completed,total) {
   if(phase=='Recording prepared' && completed==1) {
    File(data['signal'] as String).writeAsStringSync('checkpoint durable',flush:true);
    stdin.readLineSync();
   }
  });
}
''';
