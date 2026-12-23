import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/moments.dart';
import 'package:studio_app/moment_render.dart';
import 'package:studio_media/studio_media.dart';

void main() {
  final t = DateTime.utc(2026, 1, 1, 23, 55).microsecondsSinceEpoch;
  const m = 60000000;
  test(
    'uncertain replay adds 15 seconds either side and joins overlapping handles once',
    () {
      final original = [
        const Span(0, m),
        const Span(m + 10000000, 2 * m),
        const Span(10 * m, 11 * m),
      ];
      final ranges = withReplayHandles(original, [const Span(0, 2 * m)]);
      expect(ranges.first.start, -15000000);
      expect(ranges[1].end, 2 * m + 15000000);
      expect(ranges.last, original.last);
      expect(original.first.start, 0);
      expect(coveredRanges(ranges, [const Span(0, 11 * m)]).length, 2);
      expect(withReplayHandles(original, []), original);
    },
  );
  test(
    'concurrent, duplicated and damaged updates converge on one interval',
    () {
      final a = HighlightMark(t, t + m, 'A'),
          b = HighlightMark(t + m - 1, t + 2 * m, 'B'),
          c = HighlightMark(t + 2 * m - 1, t + 3 * m, 'A');
      final items = readMarks({
        'version': 1,
        'marks': [
          c.data,
          null,
          ['bad'],
          [-1, 20, 'oops', ''],
          a.data,
          b.data,
          b.data,
        ],
      });
      for (final order in [items, items.reversed]) {
        final clip = mergeMarks(order).single;
        expect(clip.start, t);
        expect(clip.length, 3 * m);
        expect(clip.authors, 'A, B');
        expect(clip.marks.length, 3);
      }
      expect(
        readMarks({
          'version': 2,
          'marks': [a.data],
        }),
        isEmpty,
      );
    },
  );
  test('sessions stay on the first day across a ten minute break', () {
    final days = galleryDays({
      'b': Span(t + 14 * m, t + 15 * m),
      'a': Span(t, t + 4 * m),
      'c': Span(t + 26 * m, t + 30 * m),
    }, (d) => d.day.toString());
    expect(days, {'a': '1', 'b': '1', 'c': '2'});
  });
  test('a late replay fills a gap without re-marking the highlight', () {
    final ranges = [const Span(100, 400)];
    final camera = [const Span(110, 150), const Span(300, 360)];
    expect(coveredRanges(ranges, camera).map((v) => v.length), [40, 60]);
    final merged = coveredRanges(ranges, [...camera, const Span(140, 345)]);
    expect(merged.single.length, 250);
    final slices = timelineSlices(merged, camera);
    expect(slices.map((v) => v.length), [40, 150, 60]);
    expect(slices.map((v) => v.source), [0, null, 1]);
  });
  test('one voice track at once, fallback only through missing time', () {
    final slices = timelineSlices(
      [const Span(0, 400)],
      [const Span(0, 80), const Span(260, 400), const Span(0, 400)],
    );
    expect(slices.map((v) => v.source), [0, 2, 1]);
    expect(slices[1].offset, 80);
  });
  test(
    'actual cross-part render, silent camera, padding, no duplicated time',
    () async {
      final tmp = await Directory.systemTemp.createTemp('highlight-fixture-');
      addTearDown(() => tmp.delete(recursive: true));
      const tools = MediaToolchain();
      final path = '${tmp.path}/camera one.mp4';
      await tools.run('ffmpeg', [
        '-loglevel',
        'error',
        '-f',
        'lavfi',
        '-i',
        'color=red:size=320x180:rate=30:duration=2',
        '-c:v',
        'libx264',
        path,
      ]);
      final folder = await renderDesktopMoments(tmp, [
        {
          'name': 'A',
          'slices': [
            for (final src in [path, null, path])
              {'path': src, 'offsetUs': 500000, 'durationUs': 500000},
          ],
        },
      ], tools);
      final file = (await Directory(folder).list().toList()).single;
      final duration = await tools.run('ffprobe', [
        '-v',
        'error',
        '-show_entries',
        'format=duration',
        '-of',
        'csv=p=0',
        file.path,
      ]);
      expect(double.parse(duration), closeTo(1.5, .1));
      for (final time in ['0.2', '0.75', '1.25']) {
        final rgb = await Process.run('ffmpeg', [
          '-loglevel',
          'error',
          '-ss',
          time,
          '-i',
          file.path,
          '-frames:v',
          '1',
          '-vf',
          'scale=1:1',
          '-f',
          'rawvideo',
          '-pix_fmt',
          'rgb24',
          'pipe:1',
        ], stdoutEncoding: null);
        expect(
          (rgb.stdout as List<int>).first,
          time == '0.75' ? lessThan(15) : greaterThan(200),
        );
      }
    },
    skip: Platform.environment['STUDIO_MEDIA_TESTS'] != '1',
  );
}
