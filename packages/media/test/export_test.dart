import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:studio_media/studio_media.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late List<MediaSegment> segments;
  final processor = MediaProcessor();
  final captureStart = DateTime.utc(2026, 1, 1, 23, 59, 59);

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('studio-export-test-');
    await _run('ffmpeg', [
      '-nostdin',
      '-v',
      'error',
      '-f',
      'lavfi',
      '-i',
      'testsrc2=size=160x90:rate=30:duration=4',
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=997:sample_rate=48000:duration=4',
      '-c:v',
      'libx264',
      '-threads',
      '1',
      '-preset',
      'ultrafast',
      '-g',
      '60',
      '-keyint_min',
      '60',
      '-sc_threshold',
      '0',
      '-bf',
      '0',
      '-c:a',
      'aac',
      p.join(directory.path, "reference's video.mp4"),
    ]);
    await _run('ffmpeg', [
      '-nostdin',
      '-v',
      'error',
      '-i',
      p.join(directory.path, "reference's video.mp4"),
      '-map',
      '0',
      '-c',
      'copy',
      '-f',
      'segment',
      '-segment_time',
      '2',
      '-reset_timestamps',
      '1',
      p.join(directory.path, "part's %03d.mp4"),
    ]);
    segments = [
      for (var i = 0; i < 2; i++)
        MediaSegment(
          path: p.join(
            directory.path,
            "part's ${i.toString().padLeft(3, '0')}.mp4",
          ),
          sequence: i,
          closed: true,
        ),
    ];
  });
  tearDown(() async => directory.delete(recursive: true));

  ExportRecording recording({
    String id = 'one',
    Duration offset = Duration.zero,
    List<MediaSegment>? parts,
  }) => ExportRecording(
    id: id,
    creatorDisplayName: 'Creator / ../../CON',
    startUtc: captureStart.add(offset),
    segments: parts ?? segments,
    audioTrackNames: {0: 'Game audio'},
  );
  ExportRequest request(List<ExportRecording> recordings) => ExportRequest(
    destinationDirectory: p.join(directory.path, 'Export'),
    recordings: recordings,
  );

  test(
    'reconstructs every decoded video frame, extracts only real audio and retains originals',
    () async {
      final before = await _frameHashes(
        p.join(directory.path, "reference's video.mp4"),
      );
      final updates = <(String, int, int)>[];
      final result = await processor.prepareExport(
        request([recording()]),
        onProgress: (phase, completed, total) {
          updates.add((phase, completed, total));
          if (phase == 'Completed')
            expect(
              Directory(p.join(directory.path, 'Export')).existsSync(),
              isTrue,
            );
        },
      );
      final manifest =
          jsonDecode(
                await File(
                  p.join(result.directory.path, 'Recording Manifest.json'),
                ).readAsString(),
              )
              as Map<String, dynamic>;
      final exported =
          (manifest['recordings'] as List).single as Map<String, dynamic>;
      final after = await _frameHashes(
        p.join(result.directory.path, exported['videoFile'] as String),
      );
      expect(after, before);
      expect(after.length, 120);
      expect(exported['videoReencodedForPadding'], false);
      expect(exported['audioReencodedForTimingNormalization'], true);
      expect(exported['videoPresentationStartSeconds'], 0);
      expect(updates.first, ('Validating recordings', 0, 1));
      expect(updates.last, ('Completed', 1, 1));
      expect(updates.where((u) => u.$1 == 'Extracting audio').single.$2, 0);
      expect((exported['audioTracks'] as List).length, 1);
      final track =
          (exported['audioTracks'] as List).single as Map<String, dynamic>;
      expect(
        track['sampleFrames'],
        192000,
      ); // Exact 4s video timeline; no AAC tail.
      expect(track['timeStretching'], false);
      expect(track['encoding'], 'pcm_s16le');
      expect(
        await File(
          p.join(result.directory.path, track['file'] as String),
        ).length(),
        greaterThan(300000),
      );
      expect(
        (exported['segments'] as List).every(
          (s) => (s['sha256'] as String).length == 64,
        ),
        isTrue,
      );
      expect(
        await Future.wait(segments.map((s) => File(s.path).exists())),
        everyElement(isTrue),
      );
    },
  );

  test(
    'aligns an overlapping recording using measured frame-rounded black prefix',
    () async {
      final result = await processor.prepareExport(
        request([
          recording(),
          recording(id: 'two', offset: const Duration(milliseconds: 500)),
        ]),
      );
      final entries =
          result.manifest['recordings'] as List<Map<String, Object?>>;
      expect(entries[1]['actualTimelineOffsetUs'], 500000);
      expect(entries[1]['videoReencodedForPadding'], true);
      final info = await MediaProbe(processor.tools).inspect(
        p.join(result.directory.path, entries[1]['videoFile'] as String),
      );
      expect(info.duration.inMilliseconds, inInclusiveRange(4500, 4570));
      final raw = await _run('ffmpeg', [
        '-nostdin',
        '-v',
        'error',
        '-i',
        info.path,
        '-vf',
        'select=lt(n\\,15),signalstats,metadata=print:file=-',
        '-an',
        '-f',
        'null',
        '-',
      ]);
      // Limited-range H264 black is luma 16; padded frames precede gameplay.
      final luminance = RegExp(
        r'lavfi.signalstats.YAVG=(\S+)',
      ).allMatches(raw).map((m) => double.parse(m.group(1)!)).toList();
      expect(luminance.length, 15);
      expect(luminance, everyElement(closeTo(16, 0.1)));
    },
  );

  test(
    'refuses incomplete or missing parts and never publishes partial exports',
    () async {
      for (final parts in [
        [MediaSegment(path: segments[0].path, sequence: 0, closed: false)],
        [MediaSegment(path: segments[0].path, sequence: 1, closed: true)],
      ]) {
        await expectLater(
          processor.prepareExport(request([recording(parts: parts)])),
          throwsA(isA<MediaException>()),
        );
        expect(
          await Directory(p.join(directory.path, 'Export')).exists(),
          false,
        );
        expect(
          await directory
              .list()
              .where((f) => p.basename(f.path).startsWith('.editing-export-'))
              .length,
          0,
        );
      }
    },
  );

  test(
    'does not concatenate unrelated recordings or overwrite an export',
    () async {
      await expectLater(
        processor.prepareExport(
          request([
            recording(),
            recording(id: 'later', offset: const Duration(hours: 1)),
          ]),
        ),
        throwsA(isA<MediaException>()),
      );
      final target = Directory(p.join(directory.path, 'Export'));
      await target.create();
      final retained = File(p.join(target.path, 'important.txt'));
      await retained.writeAsString('keep');
      await expectLater(
        processor.prepareExport(request([recording()])),
        throwsA(isA<MediaException>()),
      );
      expect(await retained.readAsString(), 'keep');
    },
  );

  test(
    'B-frame segments preserve every decoded video frame after PTS normalization',
    () async {
      final reference = p.join(directory.path, 'bframes.mp4');
      await _run('ffmpeg', [
        '-nostdin',
        '-v',
        'error',
        '-i',
        p.join(directory.path, "reference's video.mp4"),
        '-c:v',
        'libx264',
        '-threads',
        '1',
        '-g',
        '60',
        '-keyint_min',
        '60',
        '-sc_threshold',
        '0',
        '-bf',
        '2',
        '-c:a',
        'copy',
        reference,
      ]);
      await _run('ffmpeg', [
        '-nostdin',
        '-v',
        'error',
        '-i',
        reference,
        '-map',
        '0',
        '-c',
        'copy',
        '-f',
        'segment',
        '-segment_time',
        '2',
        '-segment_time_delta',
        '0.1',
        '-reset_timestamps',
        '1',
        p.join(directory.path, 'bpart%03d.mp4'),
      ]);
      final parts = [
        for (var i = 0; i < 2; i++)
          MediaSegment(
            path: p.join(
              directory.path,
              'bpart${i.toString().padLeft(3, '0')}.mp4',
            ),
            sequence: i,
            closed: true,
          ),
      ];
      final result = await processor.prepareExport(
        request([recording(parts: parts)]),
      );
      final entry =
          (result.manifest['recordings'] as List).single
              as Map<String, Object?>;
      expect(
        await _frameHashes(
          p.join(result.directory.path, entry['videoFile'] as String),
        ),
        await _frameHashes(reference),
      );
      expect(entry['videoPresentationStartSeconds'], 0);
    },
  );

  test('cancellation terminates an active native media process', () async {
    final cancellation = MediaCancellation();
    final running = processor.tools.run('ffmpeg', [
      '-nostdin',
      '-v',
      'error',
      '-f',
      'lavfi',
      '-i',
      'testsrc2=size=1920x1080:rate=60',
      '-t',
      '100000',
      '-f',
      'null',
      '-',
    ], cancellation: cancellation);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    cancellation.cancel();
    await expectLater(running, throwsA(isA<MediaCancelled>()));
  });

  test(
    'rejects corruption and handles already-cancelled work without publication',
    () async {
      final broken = File(p.join(directory.path, 'broken.mp4'));
      await broken.writeAsString('not a video');
      await expectLater(
        MediaProbe(processor.tools).inspect(broken.path),
        throwsA(isA<MediaException>()),
      );
      final cancellation = MediaCancellation()..cancel();
      await expectLater(
        processor.prepareExport(
          request([recording()]),
          cancellation: cancellation,
        ),
        throwsA(isA<MediaCancelled>()),
      );
      expect(await Directory(p.join(directory.path, 'Export')).exists(), false);
    },
  );
}

Future<String> _run(String executable, List<String> arguments) async {
  final result = await Process.run(executable, arguments, runInShell: false);
  if (result.exitCode != 0)
    throw StateError('$executable failed: ${result.stderr}');
  return result.stdout as String;
}

Future<List<String>> _frameHashes(String path) async =>
    (await _run('ffmpeg', [
          '-nostdin',
          '-v',
          'error',
          '-i',
          path,
          '-map',
          '0:v:0',
          '-f',
          'framemd5',
          '-',
        ]))
        .split('\n')
        .where((line) => line.isNotEmpty && !line.startsWith('#'))
        .map((line) => line.split(',').last.trim())
        .toList();
