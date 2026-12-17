import 'dart:async';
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

  test('fixture command deadline reaps its owned hanging child', () async {
    final directory = await Directory.systemTemp.createTemp(
      'clock-child-deadline-',
    );
    try {
      final script = File(p.join(directory.path, 'hanging_fixture.dart'));
      await script.writeAsString(
        "import 'dart:async'; void main() { Timer(const Duration(minutes: 1), () {}); }",
      );
      await expectLater(
        _runProcess(
          Platform.resolvedExecutable,
          [script.path],
          stage: 'synthetic hanging child',
          deadline: const Duration(milliseconds: 250),
        ),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'diagnostic',
            contains('timed out and was reaped'),
          ),
        ),
      );
    } finally {
      await directory.delete(recursive: true);
    }
  });

  test(
    'generated tool tracer preserves the executable PID and version output',
    () async {
      final directory = await Directory.systemTemp.createTemp(
        'clock-tool-trace-',
      );
      try {
        final trace = await _exportToolTrace(directory);
        for (final tool in [
          (name: 'ffmpeg', wrapper: trace.ffmpeg),
          (name: 'ffprobe', wrapper: trace.ffprobe),
        ]) {
          final expected = await _run(tool.name, [
            '-version',
          ], stage: 'direct ${tool.name} version');
          final actual = await _runProcess(tool.wrapper, [
            '-version',
          ], stage: 'traced ${tool.name} version');
          expect(utf8.decode(actual.stdout as List<int>), expected);
          final row = jsonDecode((await trace.trace.readAsLines()).last) as Map;
          expect(row['pid'], actual.pid);
          expect(row['args'], ['-version']);
          expect(p.basename(row['tool'] as String), tool.name);
        }
      } finally {
        await directory.delete(recursive: true);
      }
    },
    skip: Platform.isWindows,
  );

  test('explicit AAC coder preserves both mapped audio tracks', () async {
    final directory = await Directory.systemTemp.createTemp(
      'aac-coder-tracks-',
    );
    try {
      final source = p.join(directory.path, 'two-audio.mp4');
      await _run('ffmpeg', [
        '-nostdin',
        '-v',
        'error',
        '-n',
        '-f',
        'lavfi',
        '-i',
        'color=c=black:s=64x64:r=30:d=4',
        '-f',
        'lavfi',
        '-i',
        'sine=frequency=997:sample_rate=48000:duration=4',
        '-f',
        'lavfi',
        '-i',
        'sine=frequency=1499:sample_rate=48000:duration=4',
        '-map',
        '0:v:0',
        '-map',
        '1:a:0',
        '-map',
        '2:a:0',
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
        source,
      ], stage: 'generate two distinct audio tracks');
      final original = await File(source).readAsBytes();
      final result = await _prepareExport(
        ExportRequest(
          destinationDirectory: p.join(directory.path, 'Export'),
          recordings: [
            ExportRecording(
              id: 'two-audio',
              creatorDisplayName: 'Generated',
              startUtc: DateTime.utc(2026, 12, 17),
              segments: [MediaSegment(path: source, sequence: 0, closed: true)],
            ),
          ],
        ),
      );
      await _expectMuxCoders(directory, [2]);
      final entry = (result.manifest['recordings'] as List).single as Map;
      final tracks = (entry['audioTracks'] as List).cast<Map>();
      expect(tracks, hasLength(2));
      for (final track in tracks) {
        expect(track['sampleFrames'], 192000);
      }
      final first = await File(
        p.join(result.directory.path, tracks[0]['file'] as String),
      ).readAsBytes();
      final second = await File(
        p.join(result.directory.path, tracks[1]['file'] as String),
      ).readAsBytes();
      expect(first, isNot(equals(second)));
      final media = await MediaProbe(const MediaToolchain()).inspect(
        p.join(result.directory.path, entry['videoFile'] as String),
        fullDecode: true,
      );
      expect(media.audio, hasLength(2));
      expect(media.audio.map((track) => track.codec), everyElement('aac'));
      expect(await File(source).readAsBytes(), original);
    } finally {
      await directory.delete(recursive: true);
    }
  });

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
        ], stage: 'generate 96s reference');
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
        ], stage: 'generate 500ppm candidate');
        final beforeVideo = await _whiteEvent(candidate);
        // Prove the encoded fixture contains an observable video-clock error
        // before testing its correction, rather than trusting the filter text.
        expect(beforeVideo, lessThan(92 - 1 / 60));
        final originalHash = await File(candidate).readAsBytes();
        final epoch = DateTime.utc(2026, 12, 3, 12);
        final result = await _prepareExport(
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
        await _expectMuxCoders(directory, [1, 1]);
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

Future<void> _expectMuxCoders(Directory fixture, List<int> audioCounts) async {
  // The execv tracer is POSIX-only; the actual two-track export still runs on Windows.
  if (Platform.isWindows) return;
  final commands = (await File(
    p.join(fixture.path, 'export-command-trace.jsonl'),
  ).readAsLines()).map((line) => jsonDecode(line) as Map);
  final muxes = commands
      .map((command) => (command['args'] as List).cast<String>())
      .where(
        (args) =>
            args.contains('-c:a') && args[args.indexOf('-c:a') + 1] == 'aac',
      )
      .toList();
  expect(muxes, hasLength(audioCounts.length));
  for (var mux = 0; mux < muxes.length; mux++) {
    final args = muxes[mux];
    expect(
      args.where((arg) => arg.startsWith('-aac_coder:')),
      hasLength(audioCounts[mux]),
    );
    for (var audio = 0; audio < audioCounts[mux]; audio++) {
      final option = '-aac_coder:a:$audio';
      expect(args, contains(option));
      expect(args[args.indexOf(option) + 1], 'twoloop');
    }
    expect(args[args.indexOf('-b:a') + 1], '192k');
  }
}

// This tracer is only for the generated host fixture. execv preserves the child
// PID, media streams and cancellation ownership; it never proxies a subprocess.
Future<({String ffmpeg, String ffprobe, File trace})> _exportToolTrace(
  Directory directory,
) async {
  final trace = File(p.join(directory.path, 'export-command-trace.jsonl'));
  await trace.writeAsString('');
  final wrappers = <String>[];
  for (final tool in ['ffmpeg', 'ffprobe']) {
    final wrapper = File(p.join(directory.path, 'trace-$tool'));
    await wrapper.writeAsString('''#!/usr/bin/env python3
import json, os, shutil, sys, time
tool = shutil.which(${jsonEncode(tool)})
if tool is None or os.path.samefile(tool, __file__):
    raise RuntimeError('Actual fixture tool unavailable or recursive')
entry = json.dumps({'tool': tool, 'pid': os.getpid(),
                    'monotonicNs': time.monotonic_ns(), 'args': sys.argv[1:]}) + '\\n'
fd = os.open(${jsonEncode(trace.path)}, os.O_WRONLY | os.O_APPEND | os.O_NOFOLLOW)
try:
    if os.fstat(fd).st_size + len(entry.encode()) > 131072:
        raise RuntimeError('Generated fixture command trace exceeded bound')
    data = entry.encode()
    if os.write(fd, data) != len(data):
        raise RuntimeError('Generated fixture command trace write incomplete')
    os.fsync(fd)
finally:
    os.close(fd)
os.execv(tool, [tool, *sys.argv[1:]])
''');
    wrappers.add(wrapper.path);
  }
  await _run('chmod', [
    '700',
    ...wrappers,
  ], stage: 'prepare generated tool tracers');
  await _run('chmod', [
    '600',
    trace.path,
  ], stage: 'protect generated command trace');
  return (ffmpeg: wrappers[0], ffprobe: wrappers[1], trace: trace);
}

Future<ExportResult> _prepareExport(ExportRequest request) async {
  final fixture = Directory(p.dirname(request.destinationDirectory));
  final trace = Platform.isWindows ? null : await _exportToolTrace(fixture);
  print('Clock fixture stage start: prepareExport');
  final watch = Stopwatch()..start();
  final cancellation = MediaCancellation();
  var timedOut = false;
  final timer = Timer(const Duration(seconds: 30), () {
    timedOut = true;
    cancellation.cancel();
  });
  addTearDown(cancellation.cancel);
  try {
    final result = await MediaProcessor(
      ffmpegPath: trace?.ffmpeg ?? 'ffmpeg',
      ffprobePath: trace?.ffprobe ?? 'ffprobe',
    ).prepareExport(request, cancellation: cancellation);
    print('Clock fixture stage complete: prepareExport (${watch.elapsed})');
    return result;
  } on MediaCancelled {
    if (timedOut) {
      throw StateError(
        'Clock fixture stage timed out: prepareExport (30s); owned media work cancelled.',
      );
    }
    rethrow;
  } finally {
    timer.cancel();
    if (trace != null) {
      final length = await trace.trace.length();
      if (length > 131072) {
        throw StateError('Generated fixture command trace exceeded bound.');
      }
      // These are generated-media arguments only. A start record is never a
      // completion acknowledgement; the last entry identifies the last tool
      // invocation, not independently proven successful media work.
      final commands = (await trace.trace.readAsString()).replaceAll(
        fixture.path,
        r'$FIXTURE',
      );
      print('Clock export command starts (completion unobserved):\n$commands');
    }
  }
}

// A package:test timeout cannot own/reap Process.run's child. Give each fixture
// command its own earlier deadline and drain both pipes while it is running.
Future<ProcessResult> _runProcess(
  String executable,
  List<String> arguments, {
  required String stage,
  Duration deadline = const Duration(seconds: 30),
}) async {
  print('Clock fixture stage start: $stage');
  final watch = Stopwatch()..start();
  final child = await Process.start(executable, arguments, runInShell: false);
  var exited = false;
  addTearDown(() async {
    if (!exited) {
      child.kill(ProcessSignal.sigkill);
      await child.exitCode;
    }
  });
  final stdout = child.stdout.fold<BytesBuilder>(
    BytesBuilder(copy: false),
    (bytes, chunk) => bytes..add(chunk),
  );
  final stderr = child.stderr.transform(utf8.decoder).join();
  var timedOut = false;
  Timer? escalation;
  final timer = Timer(deadline, () {
    timedOut = true;
    child.kill();
    escalation = Timer(const Duration(seconds: 2), () {
      if (!exited) child.kill(ProcessSignal.sigkill);
    });
  });
  try {
    final code = await child.exitCode;
    exited = true;
    final output = await stdout;
    final diagnostic = await stderr;
    if (timedOut) {
      throw StateError(
        'Clock fixture command timed out and was reaped: $stage '
        '(deadline=$deadline, exit=$code). $diagnostic',
      );
    }
    if (code != 0) {
      throw StateError(
        'Clock fixture command failed: $stage (exit=$code). $diagnostic',
      );
    }
    print('Clock fixture stage complete: $stage (${watch.elapsed})');
    return ProcessResult(child.pid, code, output.takeBytes(), diagnostic);
  } finally {
    timer.cancel();
    escalation?.cancel();
    if (!exited) {
      child.kill(ProcessSignal.sigkill);
      await child.exitCode;
      exited = true;
    }
  }
}

Future<String> _run(
  String executable,
  List<String> arguments, {
  required String stage,
}) async {
  final result = await _runProcess(executable, arguments, stage: stage);
  return utf8.decode(result.stdout as List<int>);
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
  ], stage: 'measure white cue ${p.basename(path)} at $windowStart');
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
  final result = await _runProcess('ffmpeg', [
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
  ], stage: 'measure audio cue ${p.basename(path)} at $windowStart');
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
