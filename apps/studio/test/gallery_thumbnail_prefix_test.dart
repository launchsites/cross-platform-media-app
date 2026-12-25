import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/gallery_thumbnail_prefix.dart';
import 'package:studio_media/studio_media.dart';

void main() {
  test(
    'a frame saved during playback survives reopening without fetching again',
    () async {
      final dir = await Directory.systemTemp.createTemp('played-frame');
      addTearDown(() => dir.delete(recursive: true));
      Future<String?> load([Uint8List? frame]) => galleryRemoteFrame(
        support: dir,
        cacheKey: 'b' * 64,
        bytes: 300000000,
        playedFrame: frame,
        current: () => true,
        read: (_) => throw StateError('unexpected read'),
        decode: (_, _) => throw StateError('unexpected decode'),
      );
      final data = Uint8List.fromList([137, 80, 78, 71, 13, 10, 26, 10]);
      final path = await load(data);
      expect(path, isNotNull);
      expect(await load(), path);
      expect(await File(path!).readAsBytes(), data);
    },
  );

  test(
    'front-loaded gallery MP4 reads only a bounded prefix and caches one decoded image',
    () async {
      final dir = await Directory.systemTemp.createTemp('preview-prefix');
      addTearDown(() => dir.delete(recursive: true));
      final file = File('${dir.path}/test.mp4');
      final generated = await Process.run('ffmpeg', [
        '-v',
        'error',
        '-f',
        'lavfi',
        '-i',
        'testsrc2=size=960x540:rate=30',
        '-t',
        '9',
        '-c:v',
        'libx264',
        '-preset',
        'ultrafast',
        '-movflags',
        '+faststart',
        file.path,
      ], runInShell: false);
      expect(generated.exitCode, 0, reason: generated.stderr.toString());
      final size = await file.length();
      expect(size, greaterThan(2 * 1024 * 1024));
      int reads = 0;
      Future<String?> load() => galleryRemoteFrame(
        support: dir,
        cacheKey: 'a' * 64,
        bytes: size,
        current: () => true,
        read: (length) async {
          reads++;
          expect(length, 1024 * 1024);
          final f = await file.open();
          try {
            return await f.read(length);
          } finally {
            await f.close();
          }
        },
        decode: (source, output) =>
            MediaThumbnailer(MediaToolchain()).createPreview(
              sourcePath: source,
              destinationPath: output,
              position: const Duration(milliseconds: 250),
            ),
      );
      final cover = await load();
      expect(cover, isNotNull);
      expect(await File(cover!).length(), greaterThan(400));
      expect(await load(), cover);
      expect(reads, 1);
      expect(await File(cover).parent.list().length, 1);
      expect(await file.length(), size);
    },
  );
  test(
    'reject unrelated data, incomplete movie metadata, and full downloads',
    () {
      expect(galleryFrameSource(Uint8List(1024), 2048), isNull);
      final prefix = Uint8List(256);
      final h = ByteData.sublistView(prefix);
      void atom(int offset, String label, int size) {
        h.setUint32(offset, size);
        prefix.setRange(offset + 4, offset + 8, label.codeUnits);
      }

      atom(0, 'ftyp', 16);
      atom(16, 'moov', 300);
      expect(galleryFrameSource(prefix, 1024), isNull);
      atom(16, 'moov', 64);
      atom(80, 'mdat', 944);
      expect(galleryFrameSource(prefix, 256), isNull);
      final result = galleryFrameSource(prefix, 1024);
      expect(ByteData.sublistView(result!).getUint32(80), 176);
      expect(h.getUint32(80), 944);
    },
  );
}
