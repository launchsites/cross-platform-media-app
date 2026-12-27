import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:studio_app/stream_import_direct.dart';
import 'package:studio_app/stream_import_service.dart';

void main() {
  const link = 'https://storage.googleapis.com/video/replay.mp4?access=private';
  test('only HTTPS exports from selected storage providers are accepted', () {
    expect(directReplayUrl(link).host, 'storage.googleapis.com');
    for (final host in [
      'bucket.s3.us-east-1.amazonaws.com',
      'store.blob.core.windows.net',
      'bucket.storage.googleapis.com',
    ]) {
      expect(directReplayUrl('https://$host/game.mp4').host, host);
    }
    for (final address in [
      'http://storage.googleapis.com/test.mp4',
      'https://storage.googleapis.com.example.org/test.mp4',
      'https://localhost/test.mp4',
      'https://127.0.0.1/test.mp4',
      'https://user@storage.googleapis.com/foo.mp4',
      'https://storage.googleapis.com/foo.html',
    ]) {
      expect(() => directReplayUrl(address), throwsA(isA<ImportFailure>()));
    }
  });
  test(
    'pause preserves checked prefix, fresh process resumes, changed object cannot be appended',
    () async {
      final dir = await Directory.systemTemp.createTemp('replay-direct');
      addTearDown(() => dir.delete(recursive: true));
      final video = File(p.join(dir.path, 'test.mp4'));
      final status = await Process.run('ffmpeg', [
        '-v',
        'error',
        '-f',
        'lavfi',
        '-i',
        'testsrc2=size=64x48:duration=0.3',
        '-c:v',
        'libx264',
        '-threads',
        '1',
        video.path,
      ]);
      expect(status.exitCode, 0);
      final bytes = await video.readAsBytes();
      final half = bytes.length ~/ 2;
      final first = DirectReplay(dir, 'a');
      const tag = '"etag"';
      Future<ReplayResponse> start(Uri _, int offset, String? _) async {
        expect(offset, 0);
        return (
          status: 200,
          length: bytes.length,
          range: null,
          etag: tag,
          bytes: Stream.fromIterable([
            bytes.sublist(0, half),
            bytes.sublist(half),
          ]),
        );
      }

      await expectLater(
        first.download(link, (_) => first.pause(), read: start),
        throwsA(isA<ImportFailure>()),
      );
      final second = DirectReplay(dir, 'a');
      Future<ReplayResponse> rest(
        int offset,
        String? previous,
        String etag,
      ) async {
        expect(offset, half);
        expect(previous, tag);
        return (
          status: 206,
          length: bytes.length - half,
          range: 'bytes $half-${bytes.length - 1}/${bytes.length}',
          etag: etag,
          bytes: Stream.value(bytes.sublist(half)),
        );
      }

      await expectLater(
        second.download(
          link,
          (_) {},
          read: (_, n, id) => rest(n, id, '"changed"'),
        ),
        throwsA(isA<ImportFailure>()),
      );
      await expectLater(
        second.download(
          link,
          (_) {},
          read: (_, n, id) => rest(n, id, tag),
          reserveBytes: (needed) async {
            expect(needed, bytes.length - half);
            throw const ImportFailure('Need space');
          },
        ),
        throwsA(isA<ImportFailure>()),
      );
      final file = await second.download(
        link,
        (_) {},
        read: (_, n, id) => rest(n, id, tag),
      );
      expect(sha256.convert(await file.readAsBytes()), sha256.convert(bytes));
      expect(file.path, isNot(contains('access=')));
      expect(
        await second.download(
          link,
          (_) {},
          read: (_, _, _) => throw StateError('unexpected network access'),
        ),
        isA<File>(),
      );
      final retry = DirectReplay(dir, 'b');
      await expectLater(
        retry.download(link, (_) => retry.pause(), read: start),
        throwsA(isA<ImportFailure>()),
      );
      final replacement = await retry.download(
        link,
        (_) {},
        read: (_, n, id) async {
          expect(n, half);
          return start(Uri.parse(link), 0, null);
        },
      );
      expect(await replacement.readAsBytes(), bytes);
    },
  );
}
