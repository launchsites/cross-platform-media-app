import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:studio_media/studio_media.dart';
import 'package:test/test.dart';

void main() {
  const tools = MediaToolchain();
  late Directory directory;
  late File privateVideo, hls, concat;
  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('media-demux-safety-');
    privateVideo = File(p.join(directory.path, 'private-capture.mp4'));
    final generated = await Process.run('ffmpeg', [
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
      privateVideo.path,
    ]);
    expect(generated.exitCode, 0, reason: '${generated.stderr}');
    hls = File(p.join(directory.path, 'shared-hls-renamed.mp4'));
    await hls.writeAsString(
      '#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:2\n#EXT-X-MEDIA-SEQUENCE:0\n#EXTINF:2.0,\n${privateVideo.uri}\n#EXT-X-ENDLIST\n',
    );
    concat = File(p.join(directory.path, 'shared-concat-renamed.mp4'));
    await concat.writeAsString(
      "ffconcat version 1.0\nfile '${privateVideo.path.replaceAll('\\', '/')}'\n",
    );
  });
  tearDownAll(() async => directory.delete(recursive: true));

  test(
    'recording probe rejects local-reference playlists renamed MP4',
    () async {
      for (final malicious in [hls, concat]) {
        await expectLater(
          MediaProbe(tools).inspect(malicious.path),
          throwsA(isA<MediaException>()),
        );
      }
    },
  );

  test(
    'automatic helpers reject disguised playlists without publishing private content',
    () async {
      for (final malicious in [hls, concat]) {
        await expectLater(
          MediaThumbnailer(tools).create(
            sourcePath: malicious.path,
            destinationPath: p.join(directory.path, 'must-not-exist.png'),
          ),
          throwsA(isA<MediaException>()),
        );
        await expectLater(
          FinishedMediaSegmenter(tools).split(
            sourcePath: malicious.path,
            destinationDirectory: p.join(
              directory.path,
              'must-not-exist-parts',
            ),
          ),
          throwsA(isA<MediaException>()),
        );
        await expectLater(
          WaveformAligner(tools).align(
            referencePath: malicious.path,
            candidatePath: privateVideo.path,
            analysisDuration: const Duration(seconds: 5),
          ),
          throwsA(isA<MediaException>()),
        );
        await expectLater(
          PcmTimelineExporter(tools).extract(
            segments: [
              PcmTimelineSegment(
                path: malicious.path,
                videoStartSeconds: 0,
                videoDurationSeconds: 2,
              ),
            ],
            audioStreamIndex: 0,
            sampleRate: 48000,
            channelCount: 1,
            destinationPath: p.join(directory.path, 'must-not-exist.wav'),
          ),
          throwsA(isA<MediaException>()),
        );
      }
      expect(
        await File(p.join(directory.path, 'must-not-exist.png')).exists(),
        false,
      );
      expect(
        await File(p.join(directory.path, 'must-not-exist.wav')).exists(),
        false,
      );
      expect(
        await Directory(
          p.join(directory.path, 'must-not-exist-parts'),
        ).exists(),
        false,
      );
    },
  );

  test(
    'Linux syscall evidence: demux denial precedes opening referenced private media',
    () async {
      if (!Platform.isLinux || !await File('/usr/bin/strace').exists()) return;
      for (final malicious in [hls, concat]) {
        final trace = File(
          p.join(directory.path, '${p.basename(malicious.path)}.trace'),
        );
        final result = await Process.run('/usr/bin/strace', [
          '-f',
          '-e',
          'trace=openat,open',
          '-o',
          trace.path,
          'ffprobe',
          '-v',
          'error',
          ...safeMediaInputOptions,
          '-show_format',
          '-of',
          'json',
          malicious.path,
        ]);
        expect(result.exitCode, isNot(0));
        final opened = await trace.readAsString();
        expect(
          opened.contains(privateVideo.path),
          false,
          reason:
              'The referenced private file must never be opened by the restricted demuxer.',
        );
      }
    },
  );
}
