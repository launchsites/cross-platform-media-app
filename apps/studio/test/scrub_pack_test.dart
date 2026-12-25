import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/scrub_pack.dart';

// Generated 16x16 solid-colour baseline JPEG, no real recording content.
const jpeg =
    '/9j/4AAQSkZJRgABAgAAAQABAAD//gAPTGF2YzYzLjEuMTAyAP/bAEMACAQEBAQEBQUFBQUFBgYGBgYGBgYGBgYGBgcHBwgICAcHBwYGBwcICAgICQkJCAgICAkJCgoKDAwLCw4ODhERFP/EAEwAAQEAAAAAAAAAAAAAAAAAAAAGAQEBAAAAAAAAAAAAAAAAAAAFBxABAAAAAAAAAAAAAAAAAAAAABEBAAAAAAAAAAAAAAAAAAAAAP/AABEIABAAEAMBIgACEQADEQD/2gAMAwEAAhEDEQA/AJkAqn7/2Q==';
Uint8List word(int n) =>
    (ByteData(4)..setUint32(0, n, Endian.little)).buffer.asUint8List();

List<int> pack(List<List<int>> frames, {int step = 1000}) => [
  ...'STUPREV1'.codeUnits,
  ...word(step),
  ...word(frames.length),
  for (final image in frames) ...[...word(image.length), ...image],
];

void main() {
  late File file;
  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('scrub-pack-');
    addTearDown(() => dir.delete(recursive: true));
    file = File('${dir.path}/preview.bin');
  });
  Future<ScrubPack?> read(List<int> bytes) async =>
      ScrubPack.read(await file.writeAsBytes(bytes));
  final first = base64Decode(jpeg);
  final second = [...first]..[13] = 2;

  test('nearest frame in a part, endpoints and read-only data', () async {
    final bytes = pack([first, second], step: 2000);
    final result = (await read(bytes))!;
    expect(result.bytes, bytes.length);
    expect(result.lookup(const Duration(milliseconds: 999)), first);
    expect(result.lookup(const Duration(milliseconds: 1001)), second);
    expect(result.lookup(const Duration(seconds: 4)), second);
    expect(result.lookup(const Duration(seconds: 5)), isNull);
    expect(result.lookup(const Duration(seconds: -1)), isNull);
    expect(() => result.lookup(Duration.zero)![0] = 0, throwsUnsupportedError);
  });
  test('bad frames are isolated, gaps never show unrelated footage', () async {
    final large = [...first];
    final sof = large.indexOf(0xc0);
    expect(large[sof - 1], 0xff);
    large[sof + 6] = 2;
    expect(await read(pack([large])), isNull);
    final result = (await read(
      pack([
        first,
        [],
        large,
        [1, 2],
        second,
      ]),
    ))!;
    expect(result.lookup(const Duration(seconds: 1)), first);
    expect(result.lookup(const Duration(seconds: 2)), isNull);
    expect(result.lookup(const Duration(seconds: 4)), second);
  });
  test('malformed or unavailable preview packs stay optional', () async {
    expect(await ScrubPack.read(file), isNull);
    final valid = pack([first]);
    for (final bad in [
      valid.sublist(0, 19),
      valid.sublist(0, valid.length - 1),
      [...valid, 0],
      [...valid]..[0] = 0,
      pack([first], step: 999),
      pack([first], step: 60001),
      pack([[], []]),
      pack([first, ...List<List<int>>.filled(600, [])]),
      [...valid.take(16), ...word(0xffffffff)],
      Uint8List(4 * 1024 * 1024 + 1),
    ]) {
      expect(await read(bad), isNull);
    }
  });
}
