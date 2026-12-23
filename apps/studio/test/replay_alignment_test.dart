import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/replay_alignment.dart';
import 'package:studio_app/stream_import_service.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_media/studio_media.dart';

void main() {
  final start = DateTime.utc(2026, 12, 25);
  final recording = RecordingRecord(
    id: 'test',
    workspaceId: 'one',
    creatorName: 'Sample',
    sourceName: 'Test',
    startUtc: start,
  );
  test('non-overlap never scans a different day', () async {
    final time = start.subtract(const Duration(days: 1));
    final item = StreamImport(
      'no-video',
      'Sample',
      time,
      '0' * 64,
      'Test',
      300,
    );
    expect(
      await alignReplay(
        item,
        [recording],
        (_) => fail('unrelated recording'),
        const MediaToolchain(),
      ),
      time,
    );
  });
  final encoder = Platform.environment['STUDIO_REPLAY_TEST_FFMPEG'];
  test(
    'two distinct portions of a replay agree on timing, missing audio stays manual',
    () async {
      final dir = await Directory.systemTemp.createTemp('replay-');
      addTearDown(() => dir.delete(recursive: true));
      final pcm = Int16List(16000 * 140);
      final random = Random(17);
      for (int index = 0; index < pcm.length; index += 800) {
        final gain = random.nextInt(10000) + 100;
        for (int i = 0; i < 800; i++) {
          pcm[index + i] = ((i % 40 < 20) ? gain : -gain);
        }
      }
      final input = await File(
        '${dir.path}/wave.pcm',
      ).writeAsBytes(pcm.buffer.asUint8List());
      Future<File> encode(String name, String skip) async {
        final file = File('${dir.path}/$name.mp4');
        final r = await Process.run(encoder!, [
          '-v',
          'error',
          '-f',
          's16le',
          '-ar',
          '16000',
          '-ac',
          '1',
          '-i',
          input.path,
          '-ss',
          skip,
          '-c:a',
          'aac',
          file.path,
        ]);
        expect(r.exitCode, 0, reason: r.stderr.toString());
        return file;
      }

      final source = await encode('source', '0');
      final replay = await encode('replay', '3');
      final part = SegmentRecord(
        id: 'part',
        recordingId: 'test',
        sequence: 0,
        path: source.path,
        startOffsetUs: 0,
        endOffsetUs: 140000000,
        sizeBytes: await source.length(),
        sha256: '0' * 64,
      );
      final tools = MediaToolchain(ffmpegPath: encoder!);
      final manual = start.add(const Duration(seconds: 1));
      final item = StreamImport(
        replay.path,
        'Test',
        manual,
        '1' * 64,
        'Test',
        137,
      );
      final result = await alignReplay(item, [recording], (_) => [part], tools);
      expect(result.difference(start).inMilliseconds, closeTo(3000, 25));
      await replay.delete();
      expect(
        await alignReplay(item, [recording], (_) => [part], tools),
        manual,
      );
    },
    skip: encoder == null
        ? 'Set STUDIO_REPLAY_TEST_FFMPEG to run the native AAC fixture'
        : false,
  );
}
