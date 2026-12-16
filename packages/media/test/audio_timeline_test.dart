import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:studio_media/studio_media.dart';
import 'package:test/test.dart';

void main() {
  const tools = MediaToolchain();
  late Directory directory;
  late String source;
  late List<PcmTimelineSegment> parts;
  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('audio-timeline-test-');
    source = p.join(directory.path, 'reference.mp4');
    await _run('ffmpeg', [
      '-nostdin',
      '-v',
      'error',
      '-f',
      'lavfi',
      '-i',
      'testsrc2=size=160x90:rate=30:duration=8',
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=997:sample_rate=48000:duration=8',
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
      source,
    ]);
    await _run('ffmpeg', [
      '-nostdin',
      '-v',
      'error',
      '-i',
      source,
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
      p.join(directory.path, 'part%03d.mp4'),
    ]);
    parts = [];
    for (var i = 0; i < 4; i++) {
      final path = p.join(
        directory.path,
        'part${i.toString().padLeft(3, '0')}.mp4',
      );
      final metadata =
          jsonDecode(
                await _run('ffprobe', [
                  '-v',
                  'error',
                  '-select_streams',
                  'v:0',
                  '-show_streams',
                  '-of',
                  'json',
                  path,
                ]),
              )
              as Map<String, dynamic>;
      final video =
          (metadata['streams'] as List).single as Map<String, dynamic>;
      parts.add(
        PcmTimelineSegment(
          path: path,
          videoStartSeconds: double.parse('${video['start_time']}'),
          videoDurationSeconds: double.parse('${video['duration']}'),
        ),
      );
    }
  });
  tearDownAll(() async => directory.delete(recursive: true));

  test(
    'direct AAC decode produces exact video timeline samples and carries packet tails across boundaries',
    () async {
      final result = await PcmTimelineExporter(tools).extract(
        segments: parts,
        audioStreamIndex: 0,
        sampleRate: 48000,
        channelCount: 1,
        destinationPath: p.join(directory.path, 'aligned.wav'),
        leadingSilence: const Duration(milliseconds: 500),
      );
      expect(result.sampleFrames, 408000); // 8s content + 0.5s exact prefix.
      expect(result.leadingSilenceFrames, 24000);
      expect(result.sha256.length, 64);
      final bytes = ByteData.sublistView(await File(result.path).readAsBytes());
      final data = Int16List(result.sampleFrames);
      for (var i = 0; i < data.length; i++)
        data[i] = bytes.getInt16(44 + i * 2, Endian.little);
      expect(data.take(24000), everyElement(0));
      // A constant tone has no silent boundary; inspect 5ms windows around all
      // internal segment boundaries, including AAC packet-straddling samples.
      for (final boundary in [120000, 216000, 312000]) {
        for (var offset = -960; offset <= 720; offset += 240) {
          final values = data.sublist(
            boundary + offset,
            boundary + offset + 240,
          );
          final rms = sqrt(
            values.fold(0.0, (sum, value) => sum + value * value) /
                values.length,
          );
          expect(
            rms,
            greaterThan(500),
            reason: 'Unexpected silence near sample ${boundary + offset}',
          );
        }
      }
      for (final boundary in [120000, 216000, 312000]) {
        var current = 0, longest = 0;
        for (final value in data.sublist(boundary - 2400, boundary + 2400)) {
          current = value.abs() < 8 ? current + 1 : 0;
          if (current > longest) longest = current;
        }
        expect(
          longest,
          lessThan(48),
          reason:
              'A silent interval of 1 ms or longer was inserted at an AAC boundary.',
        );
      }
      expect(await File(result.path).length(), 44 + 408000 * 2);
      expect(
        await Future.wait(parts.map((part) => File(part.path).exists())),
        everyElement(true),
      );
    },
  );

  test(
    'container copy concat has AAC tail but exact PCM timeline clips the logical end',
    () async {
      final concat = File(p.join(directory.path, 'parts.ffconcat'));
      await concat.writeAsString(
        'ffconcat version 1.0\n${parts.map((part) => "file '${p.basename(part.path)}'\n").join()}',
      );
      final joined = p.join(directory.path, 'copy-joined.mp4');
      await _run('ffmpeg', [
        '-nostdin',
        '-v',
        'error',
        '-f',
        'concat',
        '-safe',
        '1',
        '-i',
        concat.path,
        '-map',
        '0',
        '-c',
        'copy',
        joined,
      ]);
      final raw = p.join(directory.path, 'naive.pcm');
      await _run('ffmpeg', [
        '-nostdin',
        '-v',
        'error',
        '-i',
        joined,
        '-map',
        '0:a:0',
        '-ac',
        '1',
        '-ar',
        '48000',
        '-f',
        's16le',
        raw,
      ]);
      final naiveFrames = await File(raw).length() ~/ 2;
      final result = await PcmTimelineExporter(tools).extract(
        segments: parts,
        audioStreamIndex: 0,
        sampleRate: 48000,
        channelCount: 1,
        destinationPath: p.join(directory.path, 'exact.wav'),
      );
      expect(result.sampleFrames, 384000);
      // MP4 demuxer versions expose different portions of the final AAC packet.
      // Measure that baseline rather than requiring one historical decoder's
      // 1024-sample tail; the application must still produce exactly 8 seconds.
      final extraFrames = naiveFrames - result.sampleFrames;
      expect(extraFrames, inInclusiveRange(1, 1024));
      print('Measured AAC copy-concat tail: $extraFrames sample frames.');
    },
  );

  test(
    'independently encoded AAC retains delayed signal and honors genuine priming and final padding',
    () async {
      final independent = p.join(directory.path, 'independent-aac.mp4');
      await _run('ffmpeg', [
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
        'sine=frequency=997:sample_rate=48000:duration=1.087',
        '-af',
        'adelay=250:all=1',
        '-c:v',
        'libx264',
        '-threads',
        '1',
        '-preset',
        'ultrafast',
        '-c:a',
        'aac',
        independent,
      ]);
      final original = await File(independent).readAsBytes();
      final probe =
          jsonDecode(
                await _run('ffprobe', [
                  '-v',
                  'error',
                  '-select_streams',
                  'a:0',
                  '-show_packets',
                  '-show_streams',
                  '-of',
                  'json',
                  independent,
                ]),
              )
              as Map;
      final packets = (probe['packets'] as List).cast<Map>();
      final firstSideData = (packets.first['side_data_list'] as List)
          .cast<Map>();
      expect(
        firstSideData.any((item) => (item['skip_samples'] as int? ?? 0) > 0),
        true,
      );
      final stream = (probe['streams'] as List).single as Map;
      expect(stream['duration_ts'], 64176); // 1.087s tone + 0.25s delay.
      expect(stream['start_pts'], 0);
      expect(packets.first['pts'], -1024);
      expect(packets.first['duration'], 1024);
      expect(firstSideData.single['skip_samples'], 1024);
      expect(packets.last['pts'], 63488);
      final lastDuration = packets.last['duration'] as int;
      final lastSideData = (packets.last['side_data_list'] as List? ?? [])
          .cast<Map>();
      final finalDiscard = lastSideData.fold<int>(
        0,
        (total, item) => total + (item['discard_padding'] as int? ?? 0),
      );
      // MOV demuxers may expose a partial last packet or a full AAC block
      // with equivalent discard metadata. Require the exact known logical
      // endpoint in both representations, not just a nominal packet duration.
      // Discard counts refer to the full decoded 1024-sample codec block,
      // even when the demuxer also reports a shortened packet duration.
      expect(
        (lastDuration == 688 && {0, 336}.contains(finalDiscard)) ||
            (lastDuration == 1024 && finalDiscard == 336),
        true,
        reason:
            'Expected partial packet (optional exact discard) or full block with exact 336-sample discard.',
      );
      expect(
        (packets.last['pts'] as int) +
            (finalDiscard == 0 ? lastDuration : 1024) -
            finalDiscard,
        (stream['start_pts'] as int) + (stream['duration_ts'] as int),
      );
      // Real-codec control: retain the complete decoded AAC blocks but remove
      // only initial priming by presentation timestamp. This exposes the336
      // genuine final padding samples even on newer demuxers which auto-trim.
      final untrimmed = File(
        p.join(directory.path, 'independent-aac-full-blocks.pcm'),
      );
      await _run('ffmpeg', [
        '-nostdin',
        '-v',
        'error',
        '-copyts',
        '-flags2:a',
        '+skip_manual',
        '-i',
        independent,
        '-map',
        '0:a:0',
        '-af',
        'atrim=start=0',
        '-ac',
        '1',
        '-ar',
        '48000',
        '-c:a',
        'pcm_s16le',
        '-f',
        's16le',
        untrimmed.path,
      ]);
      final fullBlocks = ByteData.sublistView(await untrimmed.readAsBytes());
      expect(fullBlocks.lengthInBytes ~/ 2, 64512);
      var nonzeroPadding = 0;
      for (var frame = 64176; frame < 64512; frame++) {
        if (fullBlocks.getInt16(frame * 2, Endian.little) != 0)
          nonzeroPadding++;
      }
      expect(nonzeroPadding, greaterThan(0));
      print(
        jsonEncode({
          'fixture':
              'independent AAC LC with genuine priming and partial final packet',
          'logicalFrames': 64176,
          'decodedWholeBlockFrames': 64512,
          'paddingFrames': 336,
          'nonzeroPaddingFrames': nonzeroPadding,
        }),
      );

      final result = await PcmTimelineExporter(tools).extract(
        segments: [
          PcmTimelineSegment(
            path: independent,
            videoStartSeconds: 0,
            videoDurationSeconds: 2,
          ),
        ],
        audioStreamIndex: 0,
        sampleRate: 48000,
        channelCount: 1,
        destinationPath: p.join(directory.path, 'independent-aac.wav'),
      );
      expect(result.sampleFrames, 96000);
      final bytes = ByteData.sublistView(await File(result.path).readAsBytes());
      // Lossy AAC can ring near the deliberate onset; silence well before it
      // must remain, and final encoder padding must not become new content.
      for (var frame = 0; frame < 11000; frame++) {
        expect(bytes.getInt16(44 + frame * 2, Endian.little), 0);
      }
      var energy = 0.0;
      for (var frame = 16000; frame < 20000; frame++) {
        final sample = bytes.getInt16(44 + frame * 2, Endian.little);
        energy += sample * sample;
      }
      expect(sqrt(energy / 4000), greaterThan(500));
      for (var frame = 64176; frame < 96000; frame++) {
        expect(bytes.getInt16(44 + frame * 2, Endian.little), 0);
      }
      expect(await File(independent).readAsBytes(), original);
    },
  );

  test(
    'explicit initial audio PTS offset becomes actual silence without time stretching',
    () async {
      final delayed = p.join(directory.path, 'delayed.mkv');
      await _run('ffmpeg', [
        '-nostdin',
        '-v',
        'error',
        '-f',
        'lavfi',
        '-i',
        'testsrc2=size=160x90:rate=30:duration=2',
        '-itsoffset',
        '0.25',
        '-f',
        'lavfi',
        '-i',
        'sine=frequency=997:sample_rate=48000:duration=1.75',
        '-map',
        '0:v:0',
        '-map',
        '1:a:0',
        '-c:v',
        'libx264',
        '-threads',
        '1',
        '-preset',
        'ultrafast',
        '-c:a',
        'pcm_s16le',
        delayed,
      ]);
      final result = await PcmTimelineExporter(tools).extract(
        segments: [
          PcmTimelineSegment(
            path: delayed,
            videoStartSeconds: 0,
            videoDurationSeconds: 2,
          ),
        ],
        audioStreamIndex: 0,
        sampleRate: 48000,
        channelCount: 1,
        destinationPath: p.join(directory.path, 'delayed.wav'),
      );
      expect(result.sampleFrames, 96000);
      final wav = ByteData.sublistView(await File(result.path).readAsBytes());
      for (var i = 0; i < 11000; i++)
        expect(wav.getInt16(44 + i * 2, Endian.little), 0);
      expect(result.interSegmentSilenceFrames, greaterThanOrEqualTo(11950));
    },
  );

  test(
    'existing output, cancellation and absent track never damage sources',
    () async {
      final target = File(p.join(directory.path, 'retained.wav'));
      await target.writeAsString('keep');
      await expectLater(
        PcmTimelineExporter(tools).extract(
          segments: parts,
          audioStreamIndex: 0,
          sampleRate: 48000,
          channelCount: 1,
          destinationPath: target.path,
        ),
        throwsA(isA<MediaException>()),
      );
      expect(await target.readAsString(), 'keep');
      await expectLater(
        PcmTimelineExporter(tools).extract(
          segments: parts,
          audioStreamIndex: 0,
          sampleRate: 48000,
          channelCount: 1,
          destinationPath: p.join(directory.path, 'cancelled.wav'),
          cancellation: MediaCancellation()..cancel(),
        ),
        throwsA(isA<MediaCancelled>()),
      );
      final missing = p.join(directory.path, 'missing.wav');
      await expectLater(
        PcmTimelineExporter(tools).extract(
          segments: parts,
          audioStreamIndex: 8,
          sampleRate: 48000,
          channelCount: 1,
          destinationPath: missing,
        ),
        throwsA(isA<MediaException>()),
      );
      expect(await File(missing).exists(), false);
    },
  );
}

Future<String> _run(String executable, List<String> arguments) async {
  final result = await Process.run(executable, arguments, runInShell: false);
  if (result.exitCode != 0)
    throw StateError('$executable failed: ${result.stderr}');
  return result.stdout as String;
}
