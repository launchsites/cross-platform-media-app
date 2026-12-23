import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:studio_media/studio_media.dart';
import 'package:test/test.dart';

void main() {
  const tools = MediaToolchain();
  late Directory folder;
  late String video;
  setUpAll(() async {
    folder = await Directory.systemTemp.createTemp('media-utility-tests-');
    video = p.join(folder.path, 'finished video.mp4');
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
      video,
    ]);
  });
  tearDownAll(() async => folder.delete(recursive: true));

  test(
    'decodes actual thumbnail pixels and preserves an existing destination',
    () async {
      final thumbnailer = MediaThumbnailer(tools);
      final first = await thumbnailer.create(
        sourcePath: video,
        destinationPath: p.join(folder.path, 'first.png'),
        width: 160,
        position: const Duration(seconds: 1),
      );
      final second = await thumbnailer.create(
        sourcePath: video,
        destinationPath: p.join(folder.path, 'second.png'),
        width: 160,
        position: const Duration(seconds: 3),
      );
      expect(first.width, 160);
      expect(first.height, 90);
      final bytes = await File(first.path).readAsBytes();
      expect(bytes.take(8), [137, 80, 78, 71, 13, 10, 26, 10]);
      expect(await File(second.path).readAsBytes(), isNot(bytes));
      expect(first.sourceSha256.length, 64);
      await expectLater(
        thumbnailer.create(sourcePath: video, destinationPath: first.path),
        throwsA(isA<MediaException>()),
      );
      expect(await File(first.path).readAsBytes(), bytes);
    },
  );

  test(
    'finds a real decoded common-audio offset despite gain differences',
    () async {
      const rate = 16000, offset = 12000;
      final samples = _varyingAudio(12 * rate, 1234);
      final candidate = Float64List.fromList(
        samples.skip(offset).map((v) => v * 0.3).toList(),
      );
      final referencePath = p.join(folder.path, 'reference.wav');
      final candidatePath = p.join(folder.path, 'candidate.wav');
      await _writeWav(referencePath, samples, rate);
      await _writeWav(candidatePath, candidate, rate);
      final result = await WaveformAligner(tools).align(
        referencePath: referencePath,
        candidatePath: candidatePath,
        searchRadius: const Duration(seconds: 2),
        analysisDuration: const Duration(seconds: 12),
      );
      expect(result.accepted, isTrue, reason: result.reason);
      expect(result.candidateTimelineOffset!.inMilliseconds, closeTo(750, 5));
      expect(result.confidence, greaterThan(0.9));
      expect(result.suggestedManualAdjustment!.inMilliseconds, closeTo(750, 5));
      expect(result.overlap.inSeconds, greaterThanOrEqualTo(10));
    },
  );

  test(
    'Gallery extracts the requested frame without ffprobe and falls back to the opening frame',
    () async {
      final thumbnailer = MediaThumbnailer(
        MediaToolchain(
          ffprobePath: p.join(folder.path, 'ffprobe-not-installed'),
          timeout: const Duration(seconds: 5),
        ),
      );
      final original = await File(video).stat();
      Future<List<int>> preview(String name, Duration time) async {
        final path = await thumbnailer.createPreview(
          sourcePath: video,
          destinationPath: p.join(folder.path, '$name.png'),
          width: 160,
          position: time,
        );
        return File(path).readAsBytes();
      }

      final atTwoSeconds = await preview(
        'gallery-preview',
        const Duration(seconds: 2),
      );
      final first = await preview('gallery-first', Duration.zero);
      final fallback = await preview(
        'gallery-fallback',
        const Duration(seconds: 90),
      );
      expect(atTwoSeconds.take(8), [137, 80, 78, 71, 13, 10, 26, 10]);
      expect(atTwoSeconds, isNot(first));
      expect(fallback, first);
      final current = await File(video).stat();
      expect(current.size, original.size);
      expect(current.modified, original.modified);
    },
  );

  test('silent, periodic and unrelated audio retain manual timing', () async {
    final aligner = WaveformAligner(tools);
    final silent = await aligner.alignPcm(
      referenceSamples: List.filled(16000 * 8, 0),
      candidateSamples: List.filled(16000 * 8, 0),
      searchRadius: const Duration(seconds: 1),
    );
    expect(silent.accepted, false);
    expect(silent.candidateTimelineOffset, isNull);
    final periodic = List<double>.generate(
      16000 * 8,
      (i) =>
          (0.15 + 0.1 * sin(i / 16000 * 2 * pi)) *
          sin(i / 16000 * 997 * 2 * pi),
    );
    final ambiguous = await aligner.alignPcm(
      referenceSamples: periodic,
      candidateSamples: periodic,
      searchRadius: const Duration(seconds: 2),
    );
    expect(ambiguous.accepted, false);
    final unrelated = await aligner.alignPcm(
      referenceSamples: _varyingAudio(16000 * 8, 55),
      candidateSamples: _varyingAudio(16000 * 8, 999),
      searchRadius: const Duration(seconds: 1),
    );
    expect(unrelated.accepted, false);
    expect(unrelated.suggestedManualAdjustment, isNull);
  });

  test(
    'windowed PCM alignment accounts for pre-trimmed native audio',
    () async {
      final samples = _varyingAudio(16000 * 12, 77);
      final result = await WaveformAligner(tools).alignPcm(
        referenceSamples: samples.sublist(16000 * 2),
        candidateSamples: samples.sublist(16000 * 2),
        referenceWindowStart: const Duration(seconds: 2),
        candidateWindowStart: const Duration(seconds: 1),
        expectedOffset: const Duration(seconds: 1),
        searchRadius: const Duration(seconds: 1),
      );
      expect(result.accepted, true, reason: result.reason);
      expect(result.candidateTimelineOffset, const Duration(seconds: 1));
      expect(result.suggestedManualAdjustment, Duration.zero);
    },
  );

  test(
    'creates independently playable bounded-size parts with identical video frames',
    () async {
      final result = await FinishedMediaSegmenter(tools).split(
        sourcePath: video,
        destinationDirectory: p.join(folder.path, 'playable parts'),
        maximumBytes: 160000,
        targetDuration: const Duration(seconds: 2),
      );
      expect(result.segmented, true);
      expect(result.parts.length, greaterThan(1));
      final original = await _hashes(video);
      final reconstructed = <String>[];
      for (final part in result.parts) {
        expect(part.bytes, lessThanOrEqualTo(160000));
        expect(part.sha256.length, 64);
        reconstructed.addAll(await _hashes(part.path));
        await _run('ffmpeg', [
          '-nostdin',
          '-v',
          'error',
          '-xerror',
          '-i',
          part.path,
          '-map',
          '0',
          '-f',
          'null',
          '-',
        ]);
      }
      expect(reconstructed, original);
      expect(original.length, 360);
      expect(await File(video).exists(), true);
      expect(
        await File(
          p.join(result.directory!.path, 'Sharing Manifest.json'),
        ).exists(),
        true,
      );
    },
  );

  test('small finished media remains byte-for-byte original', () async {
    final result = await FinishedMediaSegmenter(tools).split(
      sourcePath: video,
      destinationDirectory: p.join(folder.path, 'unused'),
      maximumBytes: 1800000000,
    );
    expect(result.segmented, false);
    expect(result.parts.single.path, video);
    expect(result.directory, isNull);
    expect(await Directory(p.join(folder.path, 'unused')).exists(), false);
  });

  test(
    'oversized keyframe groups fail without publishing invalid fragments',
    () async {
      final longGop = p.join(folder.path, 'long-gop.mp4');
      await _run('ffmpeg', [
        '-nostdin',
        '-v',
        'error',
        '-i',
        video,
        '-map',
        '0',
        '-c:v',
        'libx264',
        '-threads',
        '1',
        '-preset',
        'ultrafast',
        '-g',
        '1000',
        '-keyint_min',
        '1000',
        '-sc_threshold',
        '0',
        '-bf',
        '0',
        '-c:a',
        'copy',
        longGop,
      ]);
      final destination = p.join(folder.path, 'too-large');
      await expectLater(
        FinishedMediaSegmenter(tools).split(
          sourcePath: longGop,
          destinationDirectory: destination,
          maximumBytes: 65536,
        ),
        throwsA(isA<MediaException>()),
      );
      expect(await Directory(destination).exists(), false);
      expect(await File(longGop).exists(), true);
    },
  );

  test('cancelled utility work never publishes output', () async {
    final cancellation = MediaCancellation()..cancel();
    final destination = p.join(folder.path, 'cancelled.png');
    await expectLater(
      MediaThumbnailer(tools).create(
        sourcePath: video,
        destinationPath: destination,
        cancellation: cancellation,
      ),
      throwsA(isA<MediaCancelled>()),
    );
    expect(await File(destination).exists(), false);
    await expectLater(
      FinishedMediaSegmenter(tools).split(
        sourcePath: video,
        destinationDirectory: p.join(folder.path, 'cancelled-parts'),
        cancellation: cancellation,
      ),
      throwsA(isA<MediaCancelled>()),
    );
  });
}

Float64List _varyingAudio(int count, int seed) {
  final random = Random(seed);
  final samples = Float64List(count);
  var amplitude = 0.1;
  for (var i = 0; i < count; i++) {
    if (i % 640 == 0) amplitude = 0.02 + random.nextDouble() * 0.6;
    samples[i] = (random.nextDouble() * 2 - 1) * amplitude;
  }
  return samples;
}

Future<void> _writeWav(String path, List<double> samples, int rate) async {
  final buffer = ByteData(44 + samples.length * 2);
  void ascii(int offset, String value) {
    for (var i = 0; i < value.length; i++)
      buffer.setUint8(offset + i, value.codeUnitAt(i));
  }

  ascii(0, 'RIFF');
  buffer.setUint32(4, 36 + samples.length * 2, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  buffer.setUint32(16, 16, Endian.little);
  buffer.setUint16(20, 1, Endian.little);
  buffer.setUint16(22, 1, Endian.little);
  buffer.setUint32(24, rate, Endian.little);
  buffer.setUint32(28, rate * 2, Endian.little);
  buffer.setUint16(32, 2, Endian.little);
  buffer.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  buffer.setUint32(40, samples.length * 2, Endian.little);
  for (var i = 0; i < samples.length; i++)
    buffer.setInt16(44 + i * 2, (samples[i] * 32767).round(), Endian.little);
  await File(path).writeAsBytes(buffer.buffer.asUint8List());
}

Future<String> _run(String executable, List<String> arguments) async {
  final result = await Process.run(executable, arguments, runInShell: false);
  if (result.exitCode != 0)
    throw StateError('$executable failed: ${result.stderr}');
  return result.stdout as String;
}

Future<List<String>> _hashes(String path) async =>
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
