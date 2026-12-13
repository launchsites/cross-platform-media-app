import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:studio_media/studio_media.dart';
import 'package:test/test.dart';

void main() {
  test(
    'reports actual MP4 versus Matroska containers independently of their names',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'container-identity-',
      );
      try {
        final mp4 = p.join(directory.path, 'capture.mp4');
        var result = await Process.run('ffmpeg', [
          '-nostdin',
          '-v',
          'error',
          '-f',
          'lavfi',
          '-i',
          'testsrc2=size=160x90:rate=30:duration=2',
          '-f',
          'lavfi',
          '-i',
          'sine=frequency=997:sample_rate=48000:duration=2',
          '-c:v',
          'libx264',
          '-threads',
          '1',
          '-preset',
          'ultrafast',
          '-c:a',
          'aac',
          mp4,
        ]);
        expect(result.exitCode, 0, reason: '${result.stderr}');
        final mkv = p.join(directory.path, 'capture.mkv');
        result = await Process.run('ffmpeg', [
          '-nostdin',
          '-v',
          'error',
          '-i',
          mp4,
          '-map',
          '0',
          '-c',
          'copy',
          mkv,
        ]);
        expect(result.exitCode, 0, reason: '${result.stderr}');
        final disguised = await File(
          mkv,
        ).copy(p.join(directory.path, 'mislabeled.mp4'));
        const probe = MediaProbe(MediaToolchain());
        final actualMP4 = await probe.inspect(mp4);
        final actualMKV = await probe.inspect(disguised.path);
        expect(actualMP4.containerName.split(','), contains('mov'));
        expect(actualMP4.videoDuration, const Duration(seconds: 2));
        expect(
          actualMP4.duration,
          greaterThanOrEqualTo(actualMP4.videoDuration!),
        );
        expect(actualMKV.containerName.split(','), contains('matroska'));
        expect(actualMKV.containerName.split(','), isNot(contains('mov')));
        expect(actualMKV.video.single.width, 160);
        expect(actualMKV.video.single.height, 90);
        expect(actualMKV.video.single.frameRate, 30);
        expect(actualMKV.video.single.codec, 'h264');
        expect(actualMKV.audio.single.codec, 'aac');
      } finally {
        await directory.delete(recursive: true);
      }
    },
  );

  test(
    'manually constructed media retains unknown container and video timing',
    () {
      const info = MediaInfo(
        path: 'unused',
        duration: Duration(seconds: 2),
        streams: [],
        bytes: 1,
        sha256: 'unused',
      );
      expect(info.containerName, 'unknown');
      expect(info.videoDuration, isNull);
    },
  );
}
