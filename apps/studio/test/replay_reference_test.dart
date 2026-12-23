import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/replay_alignment.dart';
import 'package:studio_app/replay_reference.dart';
import 'package:studio_app/stream_import_service.dart';
import 'package:studio_media/studio_media.dart';
import 'package:studio_storage/studio_storage.dart';

final start = DateTime.utc(2026, 12, 25);
const key = 'shared-files/one/stream.mp4';
final keyHash = sha256.convert(utf8.encode(key)).toString();

TransferJob job(
  File file, {
  bool download = false,
  bool matched = false,
  String workspace = 'a',
  TransferStatus status = TransferStatus.completed,
  String? digest,
  int? offset,
}) {
  final hash = digest ?? sha256.convert(file.readAsBytesSync()).toString();
  final bytes = file.lengthSync();
  final metadata = <String, Object?>{
    'schemaVersion': 1,
    'kind': 'sharedFile',
    'displayName': 'stream.mp4',
    'streamImport': {
      ...StreamImport(
        file.path,
        'Sample',
        start,
        offset == null ? hash : '9' * 64,
        'Twitch',
        500,
        audioMatched: matched,
      ).toJson(),
      if (offset != null) ...{'offsetUs': offset, 'durationUs': 140000000},
    },
  };
  return TransferJob(
    id: 'j',
    providerId: workspace,
    direction: download ? TransferDirection.download : TransferDirection.upload,
    localPath: file.path,
    remoteKey: key,
    status: status,
    transferredBytes: bytes,
    totalBytes: bytes,
    bytesPerSecond: 0,
    attempts: 1,
    createdUtc: start,
    updatedUtc: start,
    nextAttemptUtc: null,
    metadata: download ? {} : metadata,
    remoteFile: RemoteFile(
      providerId: workspace,
      key: key,
      bytes: bytes,
      sha256: hash,
      createdUtc: start,
      metadata: metadata,
    ),
  );
}

void main() {
  late Directory dir;
  late File source;
  setUp(() async {
    dir = await Directory.systemTemp.createTemp('replay-ref-');
    source = File('${dir.path}/shared-files/a/$keyHash/stream.mp4');
    await source.parent.create(recursive: true);
  });
  tearDown(() async => dir.delete(recursive: true));
  test(
    'restricts history to the active workspace, verified download paths and distinct sources',
    () async {
      await source.writeAsString('fixture');
      final original = await File(
        '${dir.path}/original.mp4',
      ).writeAsString('original');
      final item = StreamImport(
        original.path,
        'New',
        start,
        await sha256File(original),
        'YouTube',
        300,
      );
      final other = await File(
        '${dir.path}/copy.mp4',
      ).writeAsString('original');
      final outside = await File(
        '${dir.path}/outside.mp4',
      ).writeAsString('outside');
      final groups = replayReferences(item, 'a', [
        job(original),
        job(other),
        job(source, workspace: 'b'),
        job(source, download: true, status: TransferStatus.downloading),
        job(outside, download: true),
        job(source, download: true, offset: 15000000),
      ], dir);
      final part = groups.single.single;
      expect(part.startUs, start.microsecondsSinceEpoch + 15000000);
      expect(await part.available(), isTrue);
      await source.writeAsString('damaged');
      expect(await part.available(), isFalse);
    },
  );
  final encoder = Platform.environment['STUDIO_REPLAY_TEST_FFMPEG'];
  test(
    'aligns two locally imported AAC streams from different platforms, preferring an already aligned clock',
    () async {
      final random = Random(382);
      final samples = Int16List(8000 * 140);
      for (int i = 0; i < samples.length; i += 400) {
        final amplitude = random.nextInt(10000) + 100;
        for (int j = 0; j < 400; j++) {
          samples[i + j] = j % 20 < 10 ? amplitude : -amplitude;
        }
      }
      final raw = await File(
        '${dir.path}/wave.pcm',
      ).writeAsBytes(samples.buffer.asUint8List());
      final second = File('${dir.path}/second.mp4');
      for (final file in [source, second]) {
        final result = await Process.run(encoder!, [
          '-v',
          'error',
          '-f',
          's16le',
          '-ar',
          '8000',
          '-ac',
          '1',
          '-i',
          raw.path,
          '-ss',
          file == source ? '0' : '3',
          '-c:a',
          'aac',
          file.path,
        ]);
        expect(result.exitCode, 0, reason: result.stderr.toString());
      }
      final item = StreamImport(
        second.path,
        'Second',
        start.add(const Duration(seconds: 10)),
        await sha256File(second),
        'YouTube',
        137,
      );
      Future<int> correction(List<TransferJob> jobs) async {
        final result = await alignReplay(
          item,
          [],
          (_) => fail('No capture needed'),
          MediaToolchain(ffmpegPath: encoder!),
          workspaceId: 'a',
          replayJobs: jobs,
          support: dir,
        );
        return result.difference(start).inMilliseconds;
      }

      final upload = job(source);
      final download = job(
        source,
        download: true,
        matched: true,
        offset: 12000000,
      );
      final groups = replayReferences(item, 'a', [download, upload], dir);
      expect(
        groups.first.single.startUs,
        start.microsecondsSinceEpoch + 12000000,
      );
      expect(await groups.first.single.available(), isTrue);
      expect(await correction([download]), closeTo(15000, 25));
      expect(await correction([upload]), closeTo(3000, 25));
      expect(await correction([download, upload]), closeTo(15000, 25));
      expect(
        await correction([job(source, download: true, digest: '3' * 64)]),
        10000,
      );
    },
    skip: encoder == null
        ? 'Set STUDIO_REPLAY_TEST_FFMPEG to run the AAC fixture'
        : false,
  );
}
