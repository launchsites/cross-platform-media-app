import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/scrub_archive.dart';
import 'package:studio_app/scrub_session.dart';
import 'package:studio_app/preview_frames.dart';
import 'scrub_pack_test.dart' show jpeg, pack;

void main() {
  test(
    'drag directly to second part, reuse index, then read from memory',
    () async {
      final tmp = await Directory.systemTemp.createTemp('scrub-play-');
      addTearDown(() => tmp.delete(recursive: true));
      final preview = File('${tmp.path}/p');
      final output = File('${tmp.path}/all');
      final image = base64Decode(jpeg);
      await preview.writeAsBytes(pack([image, image]));
      final a = '11' * 32, b = '22' * 32;
      await ScrubArchive.write(output, {a: preview, b: preview});
      final data = await output.readAsBytes();
      final ranges = <(int, int)>[];
      final cache = PreviewFrames();
      final session = ScrubSession([a, b], cache, (
        hash,
        offset,
        length,
        cancel,
      ) async {
        expect(hash, a);
        ranges.add((offset, length));
        return Uint8List.sublistView(data, offset, offset + length);
      }, () => true);
      await session.request(1, Duration.zero);
      expect(cache.lookup(b, Duration.zero), image);
      expect(cache.contains(a), isFalse);
      expect(ranges, hasLength(3));
      await session.request(1, const Duration(seconds: 1));
      expect(ranges, hasLength(3));
      await session.request(0, Duration.zero);
      expect(ranges, hasLength(4));
      expect(cache.lookup(a, Duration.zero), image);
      session.close();
    },
  );
}
