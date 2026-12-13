import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:studio_media/studio_media.dart';
import 'package:test/test.dart';

void main() {
  const tools = MediaToolchain();
  late Directory fixtures, root;
  late File template, source;
  late String target;
  setUpAll(() async {
    fixtures = await Directory.systemTemp.createTemp(
      'finished-resume-fixture-',
    );
    template = File(p.join(fixtures.path, 'finished.mp4'));
    await _run('ffmpeg', [
      '-nostdin',
      '-v',
      'error',
      '-f',
      'lavfi',
      '-i',
      'testsrc2=size=320x180:rate=30:duration=12',
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=997:sample_rate=48000:duration=12',
      '-c:v',
      'libx264',
      '-threads',
      '1',
      '-preset',
      'ultrafast',
      '-g',
      '30',
      '-keyint_min',
      '30',
      '-sc_threshold',
      '0',
      '-bf',
      '0',
      '-c:a',
      'aac',
      template.path,
    ]);
  });
  tearDownAll(() async => fixtures.delete(recursive: true));
  setUp(() async {
    root = await Directory.systemTemp.createTemp('finished-resume-');
    source = await template.copy(p.join(root.path, 'original.mp4'));
    target = p.join(root.path, 'shared-media', 'stable-plan-id');
  });
  tearDown(() async => root.delete(recursive: true));
  Future<FinishedMediaResult> prepare({
    Duration duration = const Duration(seconds: 2),
    int limit = 160000,
    String? path,
    void Function(int, int)? progress,
  }) => const FinishedMediaSegmenter(tools).resumeOrSplit(
    sourcePath: path ?? source.path,
    destinationDirectory: target,
    maximumBytes: limit,
    targetDuration: duration,
    onProgress: progress,
  );
  Future<String> digest(String path) async =>
      (await const MediaProbe(tools).inspect(path)).sha256;

  test(
    'a completed preparation is reused after a crash-before-enqueue without rewriting any part',
    () async {
      final original = await digest(source.path);
      final first = await prepare();
      expect(first.segmented, true);
      expect(first.reused, false);
      final times = {
        for (final part in first.parts)
          part.path: await File(part.path).lastModified(),
      };
      // No queue/enqueue action took place. A fresh process/controller may now
      // recover this exact plan through a fresh segmenter instance.
      final progress = <int>[];
      final resumed = await prepare(
        progress: (completed, total) => progress.add(completed),
      );
      expect(resumed.reused, true);
      expect(resumed.parts.map((p) => p.path), first.parts.map((p) => p.path));
      expect(
        resumed.parts.map((p) => p.sha256),
        first.parts.map((p) => p.sha256),
      );
      for (final part in resumed.parts) {
        expect(await File(part.path).lastModified(), times[part.path]);
      }
      expect(progress.last, resumed.parts.length);
      expect(await digest(source.path), original);
      expect((resumed.manifest['source'] as Map).containsKey('path'), false);
      expect(
        (resumed.manifest['ownership'] as Map).containsKey('request'),
        false,
      );
      await expectLater(
        const FinishedMediaSegmenter(tools).split(
          sourcePath: source.path,
          destinationDirectory: target,
          maximumBytes: 160000,
          targetDuration: const Duration(seconds: 2),
        ),
        throwsA(isA<MediaException>()),
      );
    },
  );

  test(
    'changed configuration, source path or source bytes cannot reuse a completed plan',
    () async {
      final first = await prepare();
      final snapshot = await File(first.parts.first.path).readAsBytes();
      await expectLater(
        prepare(duration: const Duration(seconds: 3)),
        throwsA(isA<MediaException>()),
      );
      await expectLater(prepare(limit: 180000), throwsA(isA<MediaException>()));
      final duplicate = await source.copy(
        p.join(root.path, 'same-bytes-different-path.mp4'),
      );
      await expectLater(
        prepare(path: duplicate.path),
        throwsA(isA<MediaException>()),
      );
      final changed = p.join(root.path, 'changed.mp4');
      await _run('ffmpeg', [
        '-nostdin',
        '-v',
        'error',
        '-i',
        source.path,
        '-map',
        '0',
        '-c',
        'copy',
        '-metadata',
        'comment=changed source bytes',
        changed,
      ]);
      final changedBytes = await File(changed).readAsBytes();
      await source.writeAsBytes(changedBytes);
      await expectLater(prepare(), throwsA(isA<MediaException>()));
      expect(await File(first.parts.first.path).readAsBytes(), snapshot);
      expect(await source.readAsBytes(), changedBytes);
    },
  );

  test(
    'bad manifests and corrupted completed parts are preserved instead of silently replaced',
    () async {
      final first = await prepare();
      final original = await digest(source.path);
      final manifestFile = File(p.join(target, 'Sharing Manifest.json'));
      final originalManifest = await manifestFile.readAsString();
      final manifest = jsonDecode(originalManifest) as Map;
      (manifest['parts'] as List).first['sequence'] = 9;
      final corrupted = jsonEncode(manifest);
      await manifestFile.writeAsString(corrupted);
      await expectLater(prepare(), throwsA(isA<MediaException>()));
      expect(await manifestFile.readAsString(), corrupted);
      await manifestFile.writeAsString(originalManifest);
      final part = File(first.parts.first.path);
      await part.writeAsBytes([1, 2, 3, 4]);
      await expectLater(prepare(), throwsA(isA<MediaException>()));
      expect(await part.readAsBytes(), [1, 2, 3, 4]);
      expect(await digest(source.path), original);
    },
  );

  test(
    'interrupted unpublished owned work restarts safely and refuses unowned files before cleanup',
    () async {
      final original = await digest(source.path);
      await expectLater(
        prepare(
          progress: (completed, total) {
            if (completed == 1)
              throw StateError(
                'Interrupted before manifest publication/enqueue',
              );
          },
        ),
        throwsStateError,
      );
      final work = File('$target.split-work.json');
      expect(await work.exists(), true);
      final receipt = jsonDecode(await work.readAsString()) as Map;
      final stage = Directory(receipt['stageDirectory'] as String);
      expect(await stage.exists(), true);
      final unowned = File(p.join(stage.path, 'important-original.txt'));
      await unowned.writeAsString('keep');
      await expectLater(prepare(), throwsA(isA<MediaException>()));
      expect(await unowned.readAsString(), 'keep');
      expect(await digest(source.path), original);
      await unowned.delete();
      final result = await prepare();
      expect(result.reused, false);
      expect(result.segmented, true);
      expect(await stage.exists(), false);
      expect(await work.exists(), false);
      expect(await digest(source.path), original);
      for (final part in result.parts) {
        expect(
          (await const MediaProbe(tools).inspect(part.path)).sha256,
          part.sha256,
        );
      }
    },
  );
}

Future<void> _run(String program, List<String> args) async {
  final result = await Process.run(program, args, runInShell: false);
  if (result.exitCode != 0) throw StateError('${result.stderr}');
}
