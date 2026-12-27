import 'dart:io';
import 'dart:typed_data';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/cleanup_digest.dart';

void main() {
  test('cleanup verifies exact bytes across chunk boundaries', () async {
    final dir = await Directory.systemTemp.createTemp();
    addTearDown(() => dir.delete(recursive: true));
    final f = File('${dir.path}/test.mp4');
    for (final length in [0, 17, 1048576, 2097155]) {
      final bytes = Uint8List(length);
      if (length > 0) bytes.last = 199;
      await f.writeAsBytes(bytes);
      final expected = sha256.convert(bytes).toString();
      if (Platform.isMacOS) expect(appleFileDigest(f.path), expected);
      expect(await cleanupDigest(f), expected);
    }
  });
}
