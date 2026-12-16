import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:path/path.dart' as p;
import 'package:studio_media/studio_media.dart';
import 'package:test/test.dart';

void main() {
  test(
    'clock mapping preserves the measured anchor and manual epoch while correcting both slope signs',
    () {
      for (final ppm in [500.0, -500.0]) {
        final correction = ClockCorrection.fromMeasurement(
          enabled: true,
          partsPerMillion: ppm,
          confidence: .95,
          interval: const Duration(seconds: 90),
          anchor: const Duration(seconds: 20),
        );
        expect(correction.applied, true);
        expect(
          correction.mapTime(const Duration(seconds: 20)),
          const Duration(seconds: 20),
        );
        expect(
          correction
              .correctedDuration(const Duration(seconds: 90))
              .inMicroseconds,
          closeTo(90000000 / (1 - ppm / 1000000), 1),
        );
      }
      expect(
        ClockCorrection.fromMeasurement(
          enabled: false,
          partsPerMillion: 400,
          confidence: 1,
          interval: const Duration(seconds: 90),
        ).applied,
        false,
      );
      expect(
        ClockCorrection.fromMeasurement(
          enabled: true,
          partsPerMillion: 501,
          confidence: 1,
          interval: const Duration(seconds: 90),
        ).applied,
        false,
      );
      expect(
        ClockCorrection.fromMeasurement(
          enabled: true,
          partsPerMillion: 400,
          confidence: .5,
          interval: const Duration(seconds: 90),
        ).applied,
        false,
      );
    },
  );

  test(
    'native resampling-rate planning preserves bandwidth and reports bounded ratio quantization',
    () {
      for (final rate in [16000, 44100, 48000, 96000]) {
        for (final ppm in [-500.0, -300.123, -50.0, 1.0, 50.0, 300.0, 500.0]) {
          final scale = 1 / (1 - ppm / 1000000);
          final plan = ClockResamplingPlan.forScale(rate, scale);
          expect(plan.inputRate, inInclusiveRange(rate, rate * 4));
          expect(plan.ratioErrorPpm.abs(), lessThanOrEqualTo(1.01));
        }
      }
    },
  );

  test(
    'known 500ppm media clock is actually retimed in video and PCM around a preserved anchor',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'measured-clock-media-',
      );
      try {
        final reference = p.join(directory.path, 'reference.mp4');
        final candidate = p.join(directory.path, 'candidate.mp4');
        await _run('ffmpeg', [
          '-nostdin',
          '-v',
          'error',
          '-n',
          '-f',
          'lavfi',
          '-i',
          'color=c=black:s=64x64:r=30:d=96',
          '-f',
          'lavfi',
          '-i',
          'aevalsrc=if(between(t\\,2\\,2.08)+between(t\\,92\\,92.08)\\,0.8*sin(2*PI*997*t)\\,0):s=48000:d=96',
          '-vf',
          "drawbox=x=0:y=0:w=64:h=64:color=white:t=fill:enable='between(t,2,2.1)+between(t,92,92.1)'",
          '-c:v',
          'libx264',
          '-threads',
          '1',
          '-preset',
          'ultrafast',
          '-g',
          '60',
          '-bf',
          '0',
          '-c:a',
          'aac',
          '-shortest',
          reference,
        ]);
        await _run('ffmpeg', [
          '-nostdin',
          '-v',
          'error',
          '-n',
          '-i',
          reference,
          '-vf',
          // Quantize the deliberate clock change explicitly. Output -r/cfr
          // has a separate frame-drop threshold and can leave this small
          // video's late cue at its original PTS, erasing the test stimulus.
          'setpts=(PTS-STARTPTS)*0.9995,fps=30:round=near',
          '-af',
          'asetrate=48024,aresample=48000',
          '-fps_mode',
          'passthrough',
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
          candidate,
        ]);
        final beforeVideo = await _whiteEvent(candidate);
        // Prove the encoded fixture contains an observable video-clock error
        // before testing its correction, rather than trusting the filter text.
        expect(beforeVideo, lessThan(92 - 1 / 60));
        final originalHash = await File(candidate).readAsBytes();
        final epoch = DateTime.utc(2026, 12, 3, 12);
        final result = await MediaProcessor().prepareExport(
          ExportRequest(
            destinationDirectory: p.join(directory.path, 'Corrected'),
            recordings: [
              ExportRecording(
                id: 'reference',
                creatorDisplayName: 'Reference',
                startUtc: epoch,
                segments: [
                  MediaSegment(path: reference, sequence: 0, closed: true),
                ],
              ),
              ExportRecording(
                id: 'candidate',
                creatorDisplayName: 'Candidate',
                startUtc: epoch,
                manualOffset: const Duration(milliseconds: 10),
                measuredClockDriftPpm: 500,
                clockDriftConfidence: .95,
                driftMeasurementInterval: const Duration(seconds: 90),
                clockDriftAnchor: const Duration(microseconds: 19990000),
                segments: [
                  MediaSegment(path: candidate, sequence: 0, closed: true),
                ],
              ),
            ],
          ),
        );
        final entries = (result.manifest['recordings'] as List).cast<Map>();
        final corrected = entries.singleWhere((r) => r['id'] == 'candidate');
        expect(corrected['clockDriftCorrectionApplied'], true);
        expect(corrected['videoReencodedForClockCorrection'], true);
        expect(corrected['clockDriftEpochShiftUs'], -10000);
        expect(corrected['actualTimelineOffsetUs'], 0);
        expect(result.manifest['timelineOriginUtc'], epoch.toIso8601String());
        final correctedVideo = p.join(
          result.directory.path,
          corrected['videoFile'] as String,
        );
        final afterVideo = await _whiteEvent(correctedVideo);
        expect((afterVideo - 92).abs(), lessThanOrEqualTo(1 / 30 + .001));
        expect((afterVideo - 92).abs(), lessThan((beforeVideo - 92).abs()));
        final track = (corrected['audioTracks'] as List).single as Map;
        expect(track['timeStretching'], true);
        final correctedAudio = p.join(
          result.directory.path,
          track['file'] as String,
        );
        final beforeAudio = await _audioEvent(candidate);
        final afterAudio = await _audioEvent(correctedAudio);
        print(
          'Measured audio before=$beforeAudio after=$afterAudio videoBefore=$beforeVideo videoAfter=$afterVideo',
        );
        expect(
          (await _whiteEvent(correctedVideo, windowStart: 0) - 2).abs(),
          lessThanOrEqualTo(1 / 30 + .001),
        );
        expect(
          (await _audioEvent(correctedAudio, windowStart: 0) - 2).abs(),
          lessThan(.025),
        );
        expect((afterAudio - 92).abs(), lessThan(.025));
        expect((afterAudio - 92).abs(), lessThan((beforeAudio - 92).abs()));
        expect(await File(candidate).readAsBytes(), originalHash);
        final facts = {
          'fixture': '96s/30fps,48kHz known pulses; candidate clock -500ppm',
          'videoEventBeforeSeconds': beforeVideo,
          'videoEventAfterSeconds': afterVideo,
          'audioEventBeforeSeconds': beforeAudio,
          'audioEventAfterSeconds': afterAudio,
          'targetEventSeconds': 92,
          'correctedPcmFrames': track['sampleFrames'],
        };
        // Measured evidence appears in the test log, not a guessed UI percentage.
        print(jsonEncode(facts));
      } finally {
        await directory.delete(recursive: true);
      }
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}

Future<String> _run(String executable, List<String> arguments) async {
  final result = await Process.run(executable, arguments, runInShell: false);
  if (result.exitCode != 0) throw StateError('${result.stderr}');
  return result.stdout as String;
}

Future<double> _whiteEvent(String path, {double windowStart = 90}) async {
  final text = await _run('ffmpeg', [
    '-nostdin',
    '-v',
    'error',
    '-ss',
    '$windowStart',
    '-i',
    path,
    '-t',
    '5',
    '-vf',
    'signalstats,metadata=print:file=-',
    '-an',
    '-f',
    'null',
    '-',
  ]);
  var time = 0.0;
  for (final line in text.split('\n')) {
    final timestamp = RegExp(r'pts_time:(\S+)').firstMatch(line);
    if (timestamp != null) time = double.parse(timestamp.group(1)!);
    if (line.startsWith('lavfi.signalstats.YAVG=') &&
        double.parse(line.split('=').last) > 200)
      return windowStart + time;
  }
  throw StateError('Known white video pulse was not found.');
}

Future<double> _audioEvent(String path, {double windowStart = 90}) async {
  final result = await Process.run('ffmpeg', [
    '-nostdin',
    '-v',
    'error',
    '-ss',
    '$windowStart',
    '-i',
    path,
    '-t',
    '5',
    '-map',
    '0:a:0',
    '-ac',
    '1',
    '-ar',
    '48000',
    '-f',
    'f32le',
    '-',
  ], stdoutEncoding: null);
  if (result.exitCode != 0) throw StateError('${result.stderr}');
  final data = ByteData.sublistView(
    Uint8List.fromList(result.stdout as List<int>),
  );
  for (var sample = 0; sample + 240 < data.lengthInBytes ~/ 4; sample += 240) {
    var energy = 0.0;
    for (var i = 0; i < 240; i++) {
      final x = data.getFloat32((sample + i) * 4, Endian.little);
      energy += x * x;
    }
    if (math.sqrt(energy / 240) > .1) return windowStart + sample / 48000;
  }
  throw StateError('Known audio pulse was not found.');
}
