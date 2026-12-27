import 'dart:io';
import 'package:material_ui/material_ui.dart';
import 'package:studio_app/stream_import.dart' show importStream;
import 'package:studio_app/stream_import_downloader.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:studio_media/studio_media.dart';
import 'package:studio_app/stream_import_service.dart';

void main() {
  test(
    'Windows preflight only estimates and budgets merge and resume space',
    () {
      final args = replayArguments(
        ReplayLink.parse('https://twitch.tv/videos/123'),
        'ffmpeg.exe',
        estimate: true,
      );
      expect(args, contains('--simulate'));
      expect(args, isNot(contains('--no-simulate')));
      expect(args, contains('--ignore-config'));
      expect(replayWorkingBytes('size|1000|3000', 0), 2000);
      expect(replayWorkingBytes('size|NA|1000.5', 500), 1502);
      expect(replayWorkingBytes('size|1000|NA', 5000), 1000);
      expect(replayWorkingBytes('size|Infinity|-1', 0), isNull);
      expect(replayWorkingBytes('date|1000|0', 0), isNull);
    },
  );
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'preserve replay start in UTC and fall back to valid publication time',
    () {
      final now = DateTime.utc(2027);
      int? seconds(String line) =>
          replayTime(line, now: now)?.millisecondsSinceEpoch.toInt();
      expect(seconds('date|1517948111|1517950984'), 1517948111000);
      expect(seconds('date|NA|1797983426'), 1797983426000);
      expect(seconds('date|1999999999|1797983426.80'), 1797983426000);
      expect(seconds('date|0|NA'), isNull);
      expect(seconds('date|Infinity|No date'), isNull);
      expect(seconds('not-date|1517948111|1517950984'), isNull);
      expect(replayTime('date|1517948111|1517950984', now: now)!.isUtc, isTrue);
    },
  );
  testWidgets('file-only fallback offers an MP4 and closes without sharing', (
    tester,
  ) async {
    var count = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (ctx) => TextButton(
              onPressed: () => importStream(
                ctx,
                support: Directory.systemTemp,
                workspaceId: 'test',
                ffmpegPath: null,
                publish: (_) async {
                  count++;
                },
              ),
              child: const Text('Import'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Import'));
    await tester.pumpAndSettle();
    expect(find.text('Choose MP4'), findsOneWidget);
    expect(find.text('Download replay'), findsNothing);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(count, 0);
    expect(find.text('Choose MP4'), findsNothing);
  });
  test(
    'tampered or truncated downloader never replaces an existing file',
    () async {
      final dir = await Directory.systemTemp.createTemp('studio-replay-');
      addTearDown(() => dir.delete(recursive: true));
      final tool = ReplayDownloader(dir);
      await tool.home.create(recursive: true);
      await tool.executable.writeAsString('existing');
      for (final expected in [3, 20, 1]) {
        await expectLater(
          tool.stage(Stream.value([1, 2, 3]), expected, (_) {}),
          throwsFormatException,
        );
        expect(await tool.executable.readAsString(), 'existing');
        expect(await tool.verified(), isFalse);
        expect(await tool.home.list().length, 1);
      }
    },
  );
  final testExe = Platform.environment['STUDIO_TEST_DOWNLOADER_EXE'];
  if (testExe != null) {
    test(
      'pinned Windows package stages and verifies from local fixture',
      () async {
        final dir = await Directory.systemTemp.createTemp('studio-replay-');
        addTearDown(() => dir.delete(recursive: true));
        final tool = ReplayDownloader(dir);
        final src = File(testExe);
        await tool.stage(src.openRead(), await src.length(), (_) {});
        expect(await tool.verified(), isTrue);
      },
    );
  }
  test('replay URLs collapse to one source and strip extra inputs', () {
    const id = 'abcdefghijk';
    for (final link in [
      'https://www.youtube.com/watch?v=$id&list=abc',
      'https://youtu.be/$id?t=0',
      'https://m.youtube.com/live/$id',
    ]) {
      expect(ReplayLink.parse(link).url, 'https://www.youtube.com/watch?v=$id');
    }
    expect(
      ReplayLink.parse('https://www.twitch.tv/videos/123?t=3').url,
      'https://www.twitch.tv/videos/123',
    );
    expect(
      ReplayLink.parse(
        'https://kick.com/player/videos/00000000-0000-0000-0000-000000000000',
      ).platform,
      'Kick',
    );
    for (final link in [
      'https://twitch.tv/videos/12%0a3',
      'https://youtube.com.evil/watch?v=$id',
      'https://user@twitch.tv/videos/123',
      'file:///tmp/a.mp4',
      'https://localhost/',
      'https://kick.com/user',
      '--exec=anything',
      'https://youtu.be/$id/extra',
    ]) {
      expect(() => ReplayLink.parse(link), throwsA(isA<ImportFailure>()));
    }
  });
  test(
    'single replay only, fragments must be complete, no user config or plugins',
    () {
      final args = replayArguments(
        ReplayLink.parse('https://twitch.tv/videos/123?secret=1'),
        'C:/Media Tools/ffmpeg.exe',
      );
      expect(
        args,
        containsAll([
          '--no-playlist',
          '--abort-on-unavailable-fragments',
          '--ignore-config',
          '--no-plugin-dirs',
          '--continue',
          '--part',
          '--no-exec',
          'C:/Media Tools/ffmpeg.exe',
        ]),
      );
      expect(args.last, 'https://www.twitch.tv/videos/123');
      expect(args[args.length - 2], '--');
    },
  );
  test('real progress, missing estimates and readable private errors', () {
    expect(ImportProgress.parse('studio|50|100|NA|35')!.fraction, .5);
    expect(ImportProgress.parse('studio|80|NA|100|NA')!.fraction, .8);
    expect(ImportProgress.parse('studio|80|NA|NA|NA')!.fraction, isNull);
    expect(ImportProgress.parse('random line'), isNull);
    expect(downloadProblem('ERROR: sign in required'), contains('account'));
    expect(
      downloadProblem('ERROR: 404 https://address.example'),
      isNot(contains('address.example')),
    );
  });
  test('publication failure, scoped duplicates and real MP4 probe', () async {
    final dir = await Directory.systemTemp.createTemp('studio-import-');
    addTearDown(() => dir.delete(recursive: true));
    final file = File(p.join(dir.path, 'test.mp4'));
    final status = await Process.run('ffmpeg', [
      '-v',
      'error',
      '-f',
      'lavfi',
      '-i',
      'testsrc2=size=64x48:duration=0.3',
      '-f',
      'lavfi',
      '-i',
      'sine=duration=0.3',
      '-c:v',
      'libx264',
      '-threads',
      '1',
      '-c:a',
      'aac',
      file.path,
    ]);
    expect(status.exitCode, 0);
    final imports = <StreamImport>[];
    Future<void> add(String workspace, {bool fail = false}) =>
        StreamImportService(dir, workspace).submit(
          video: file,
          tools: const MediaToolchain(),
          source: 'File',
          name: ' Player ',
          recorded: DateTime.utc(2026, 1, 2),
          publish: (i) async {
            if (fail) throw StateError('unavailable');
            imports.add(i);
          },
        );
    await expectLater(add('a', fail: true), throwsStateError);
    await add('a');
    await expectLater(add('a'), throwsA(isA<ImportFailure>()));
    await add('b');
    expect(imports, hasLength(2));
    expect(imports.first.name, 'Player');
    expect(imports.first.durationSeconds, 1);
    expect(imports.first.toJson()['recordedUtc'], '2026-01-02T00:00:00.000Z');
    expect(imports.first.toJson().containsKey('path'), isFalse);
    await file.writeAsString('not a video');
    await expectLater(add('b'), throwsA(isA<ImportFailure>()));
    expect(imports, hasLength(2));
  });
}
