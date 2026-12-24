import 'dart:io';
import 'package:studio_media/studio_media.dart';
import 'package:studio_app/moment_render.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/moments.dart';

void main() {
  final parts = [
    MomentSource(0, 10, 'a', 'First', 'a0', 'r1'),
    MomentSource(3, 8, 'b', 'Second', 'b', 'r2'),
    MomentSource(10, 18, 'a', 'First', 'a1', 'r1'),
    MomentSource(20, 25, 'a', 'First', 'a2', 'r3'),
  ];
  const clips = [Span(2, 11), Span(15, 17)];
  List<int> lengths(List<Map<String, Object>> out) => [
    for (final lane in out)
      (lane['slices'] as List).fold<int>(
        0,
        (n, v) => n + (v['durationUs'] as int),
      ),
  ];
  test('independent clips cross part boundaries and skip absent cameras', () {
    final out = momentOutputs(parts, clips, independent: true, full: false);
    expect(lengths(out), [9, 5, 2]);
    expect(out.first['slices'], [
      {'path': 'a0', 'offsetUs': 2, 'durationUs': 8},
      {'path': 'a1', 'offsetUs': 0, 'durationUs': 1},
    ]);
    expect(out.last['name'], 'Clip 2 First');
  });
  test(
    'full independent videos keep different recordings by one person separate',
    () {
      final out = momentOutputs(
        parts,
        [const Span(0, 25)],
        independent: true,
        full: true,
      );
      expect(lengths(out), [18, 5, 5]);
    },
  );
  test(
    'editing exports pad exactly one common timeline and skip shared gaps',
    () {
      final aligned = momentOutputs(
        parts,
        clips,
        independent: false,
        full: false,
      );
      expect(lengths(aligned), [11, 11]);
      expect((aligned.last['slices'] as List).first['path'], isNull);
      expect(
        lengths(
          momentOutputs(
            parts,
            [const Span(0, 25)],
            independent: false,
            full: true,
          ),
        ),
        [23, 23],
      );
    },
  );
  test('an entirely missing clip is reported', () {
    expect(
      () => momentOutputs(
        parts,
        [...clips, const Span(30, 40)],
        independent: true,
        full: false,
      ),
      throwsStateError,
    );
  });
  test(
    'real files have individual lengths or a common video and voice timeline',
    () async {
      const tools = MediaToolchain();
      final tmp = await Directory.systemTemp.createTemp('studio-export-modes');
      addTearDown(() => tmp.delete(recursive: true));
      final path = '${tmp.path}/sample.mp4';
      await tools.run('ffmpeg', [
        '-loglevel',
        'error',
        '-f',
        'lavfi',
        '-i',
        'color=teal:s=320x180:r=30:d=2',
        '-c:v',
        'libx264',
        path,
      ]);
      final sources = [
        MomentSource(0, 2000000, 'A', 'First', path, 'r1'),
        MomentSource(500000, 1500000, 'B', 'Second', path, 'r2'),
      ];
      for (final independent in [true, false]) {
        final lanes = momentOutputs(
          sources,
          [const Span(0, 2000000)],
          independent: independent,
          full: true,
        );
        final folder = await renderDesktopMoments(
          tmp,
          lanes,
          tools,
          voices: independent
              ? []
              : [
                  {'path': null, 'offsetUs': 0, 'durationUs': 2000000},
                ],
        );
        final files = await Directory(folder).list().toList();
        expect(files, hasLength(independent ? 2 : 3));
        for (final file in files) {
          final duration = await tools.run('ffprobe', [
            '-v',
            'error',
            '-show_entries',
            'format=duration',
            '-of',
            'csv=p=0',
            file.path,
          ]);
          expect(
            double.parse(duration),
            closeTo(
              independent && file.path.endsWith('Second.mp4') ? 1 : 2,
              .08,
            ),
          );
        }
      }
    },
    skip: Platform.environment['STUDIO_MEDIA_TESTS'] != '1',
  );
}
