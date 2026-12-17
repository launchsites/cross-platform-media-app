import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_media/studio_media.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';
import 'package:studio_storage/studio_storage.dart';

/// Full controller startup, SQLite and actual H264/AAC editing export. The
/// production UnsupportedRecordingEngine leaves physical capture unavailable.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory fixtures, root;
  late File shortVideo, commonVideo;
  late WorkspaceController model;
  setUpAll(() async {
    fixtures = await Directory.systemTemp.createTemp(
      'studio-session-fixtures-',
    );
    shortVideo = File(p.join(fixtures.path, 'short.mp4'));
    await _video(shortVideo, seconds: 3);
    final pcm = File(p.join(fixtures.path, 'nonperiodic.pcm'));
    final random = math.Random(8147);
    const rate = 16000, seconds = 12;
    final bytes = ByteData(rate * seconds * 2);
    var amplitude = 0.0;
    for (var sample = 0; sample < rate * seconds; sample++) {
      if (sample % 1200 == 0) amplitude = .03 + random.nextDouble() * .7;
      bytes.setInt16(
        sample * 2,
        ((random.nextDouble() * 2 - 1) * amplitude * 28000).round(),
        Endian.little,
      );
    }
    await pcm.writeAsBytes(bytes.buffer.asUint8List());
    commonVideo = File(p.join(fixtures.path, 'common-audio.mp4'));
    await _video(commonVideo, seconds: seconds, pcm: pcm);
  });
  tearDownAll(() async => fixtures.delete(recursive: true));
  setUp(() async {
    root = await Directory.systemTemp.createTemp('studio-export-sessions-');
    final db = StudioDatabase.open(p.join(root.path, 'metadata.sqlite'));
    db.saveWorkspace(
      WorkspaceRecord(id: 'friends', name: 'Friends', timeZone: 'UTC'),
    );
    db.writeSetting('workspaceId', 'friends');
    db.close();
    model = WorkspaceController(
      applicationDirectory: root,
      recordingEngineFactory: (_) => UnsupportedRecordingEngine(),
      ffmpegExecutable: 'ffmpeg',
      ffprobeExecutable: 'ffprobe',
    );
    await model.initialize();
    expect(model.loading, false);
    expect(model.error, isNull);
    expect(model.identity, isNotNull);
    expect(model.recorder!.engine, isA<UnsupportedRecordingEngine>());
  });
  tearDown(() async {
    await model.shutdown();
    model.dispose();
    await root.delete(recursive: true);
  });

  Future<SegmentRecord> add(
    String id,
    DateTime start,
    File fixture, {
    String creator = 'Player',
  }) async {
    final local = File(p.join(root.path, 'recordings', '$id.mp4'));
    await local.parent.create(recursive: true);
    await fixture.copy(local.path);
    final info = await MediaProbe(const MediaToolchain()).inspect(local.path);
    final duration = (info.video.single.presentationDurationSeconds! * 1000000)
        .round();
    final audio = info.audio.toList();
    final tracks = [
      for (var i = 0; i < audio.length; i++)
        AudioTrackDescription(
          index: i,
          name: 'Gameplay Audio',
          role: 'gameplay',
          codec: 'aac',
          sampleRate: audio[i].sampleRate,
          channels: audio[i].raw['channels'] as int,
        ),
    ];
    final db = model.database!;
    db.beginRecording(
      RecordingRecord(
        id: id,
        workspaceId: model.workspace!.id,
        creatorName: creator,
        creatorId: model.identity!.participantId,
        deviceId: model.identity!.device.id,
        sourceName: 'Gameplay',
        startUtc: start,
        width: 128,
        height: 72,
        fps: 30,
        videoCodec: 'h264',
        audioTracks: tracks,
      ),
    );
    final part = SegmentRecord(
      id: '$id-part-0',
      recordingId: id,
      sequence: 0,
      path: local.path,
      startOffsetUs: 0,
      endOffsetUs: duration,
      sizeBytes: await local.length(),
      sha256: await sha256File(local),
      videoCodec: 'h264',
      audioTracks: tracks,
    );
    await db.addReadySegment(part);
    db.markCaptureComplete(
      id,
      expectedSegmentCount: 1,
      endUtc: start.add(Duration(microseconds: duration)),
    );
    expect(db.recordingMediaComplete(id), true);
    expect(db.recording(id)!.status, 'completed');
    return part;
  }

  test(
    'one day with disconnected sessions produces independent folders without hours of padding',
    () async {
      final morning = await add(
        'morning',
        DateTime.utc(2026, 12, 2, 9),
        shortVideo,
      );
      final evening = await add(
        'evening',
        DateTime.utc(2026, 12, 2, 18),
        shortVideo,
      );
      final destination = p.join(root.path, 'exports', '2026-12-02 Gameplay');
      final result = await model.prepareSelectionForEditing({
        'evening',
        'morning',
      }, destination);
      expect(result, destination);
      final summary = await _json(File(p.join(result, 'Sessions.json')));
      expect(summary['kind'], 'editingSessionCollection');
      final sessions = summary['sessions'] as List;
      expect(sessions, hasLength(2));
      expect(sessions.map((s) => (s['recordingIds'] as List).single).toSet(), {
        'morning',
        'evening',
      });
      for (final session in sessions) {
        final folder = p.join(result, session['directory'] as String);
        final manifest = await _json(
          File(p.join(folder, 'Recording Manifest.json')),
        );
        final entry = (manifest['recordings'] as List).single as Map;
        expect(entry['actualTimelineOffsetUs'], 0);
        expect(entry['durationUs'], inInclusiveRange(2900000, 3100000));
        final media = await MediaProbe(
          const MediaToolchain(),
        ).inspect(p.join(folder, entry['videoFile'] as String));
        expect(media.duration.inSeconds, lessThan(4));
        expect(entry['audioReencodedForTimingNormalization'], true);
      }
      expect(await sha256File(File(morning.path)), morning.sha256);
      expect(await sha256File(File(evening.path)), evening.sha256);
      expect(model.exportPhase, isNull);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'overlapping perspectives stay one export with their actual common origin',
    () async {
      model.database!.writeSetting('waveformAlignment', false);
      final start = DateTime.utc(2026, 12, 2, 16);
      final first = await add(
        'perspective-a',
        start,
        shortVideo,
        creator: 'First player',
      );
      final second = await add(
        'perspective-b',
        start.add(const Duration(milliseconds: 500)),
        shortVideo,
        creator: 'Second player',
      );
      final destination = p.join(root.path, 'exports', 'One session');
      final phases = <String>[];
      model.addListener(() {
        if (model.exportPhase != null) phases.add(model.exportPhase!);
      });
      final result = await model.prepareSelectionForEditing({
        'perspective-b',
        'perspective-a',
      }, destination);
      expect(result, destination);
      expect(await File(p.join(result, 'Sessions.json')).exists(), false);
      final manifest = await _json(
        File(p.join(result, 'Recording Manifest.json')),
      );
      final entries = (manifest['recordings'] as List).cast<Map>();
      expect(entries, hasLength(2));
      expect(entries.map((e) => e['actualTimelineOffsetUs']).toSet(), {
        0,
        500000,
      });
      expect(manifest['timelineOriginUtc'], start.toIso8601String());
      expect(phases, contains('Preparing audio tracks · recording 1 of 2'));
      expect(await sha256File(File(first.path)), first.sha256);
      expect(await sha256File(File(second.path)), second.sha256);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'real nonperiodic common audio leaves accepted alignment evidence in the final manifest',
    () async {
      final start = DateTime.utc(2026, 12, 2, 20);
      final first = await add(
        'common-a',
        start,
        commonVideo,
        creator: 'First player',
      );
      final second = await add(
        'common-b',
        start,
        commonVideo,
        creator: 'Second player',
      );
      final result = await model.prepareSelectionForEditing({
        'common-a',
        'common-b',
      }, p.join(root.path, 'exports', 'Common audio'));
      final manifest = await _json(
        File(p.join(result, 'Recording Manifest.json')),
      );
      final alignments = (manifest['audioAlignment'] as List).cast<Map>();
      expect(alignments, hasLength(1));
      expect(
        alignments.single['accepted'],
        true,
        reason: '${alignments.single}',
      );
      expect(alignments.single['confidence'], greaterThanOrEqualTo(.8));
      expect(alignments.single['referenceRecordingId'], 'common-a');
      expect(
        (alignments.single['suggestedManualAdjustmentUs'] as int).abs(),
        lessThanOrEqualTo(5000),
      );
      expect(
        alignments.single['clockDrift'],
        isNull,
        reason:
            'A twelve-second fixture cannot establish a >=60s drift observation.',
      );
      expect(await sha256File(File(first.path)), first.sha256);
      expect(await sha256File(File(second.path)), second.sha256);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );
}

Future<Map<String, dynamic>> _json(File file) async =>
    jsonDecode(await file.readAsString()) as Map<String, dynamic>;
Future<void> _video(File destination, {required int seconds, File? pcm}) async {
  final result = await Process.run('ffmpeg', [
    '-nostdin',
    '-v',
    'error',
    '-n',
    '-f',
    'lavfi',
    '-i',
    'testsrc2=size=128x72:rate=30:duration=$seconds',
    if (pcm == null) ...[
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=997:sample_rate=16000:duration=$seconds',
    ] else ...[
      '-f',
      's16le',
      '-ar',
      '16000',
      '-ac',
      '1',
      '-i',
      pcm.path,
    ],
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
    '-g',
    '30',
    '-keyint_min',
    '30',
    '-sc_threshold',
    '0',
    '-bf',
    '0',
    '-pix_fmt',
    'yuv420p',
    '-c:a',
    'aac',
    '-b:a',
    '64k',
    '-shortest',
    destination.path,
  ], runInShell: false);
  expect(result.exitCode, 0, reason: '${result.stderr}');
}
