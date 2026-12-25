import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/scrub_archive.dart';
import 'package:studio_app/scrub_pack.dart';

import 'scrub_pack_test.dart' show jpeg, pack, word;

void main() {
  late File file, source;
  final a = 'c3' * 32, b = 'b2' * 32, c = 'a1' * 32;
  final frame = base64Decode(jpeg);
  final data = pack([frame]);
  setUp(() async {
    final dir = await Directory.systemTemp.createTemp('scrub-archive-');
    addTearDown(() => dir.delete(recursive: true));
    file = File('${dir.path}/index.bin');
    source = await File('${dir.path}/pack.bin').writeAsBytes(data);
    await ScrubArchive.write(file, {a: source, b: null, c: source});
  });

  test('only fetch the ordered index and requested nonempty part', () async {
    final calls = <(int, int)>[];
    final bytes = await file.readAsBytes();
    final archive = (await ScrubArchive.open((offset, length) async {
      calls.add((offset, length));
      return bytes.sublist(offset, offset + length);
    }))!;
    expect(calls, [(0, 16), (16, 216)]);
    expect(await archive.load(b), isNull);
    expect(await archive.load('unknown'), isNull);
    expect(calls, hasLength(2));
    final third = (await archive.load(c.toUpperCase()))!;
    expect(calls.last, (232 + data.length, data.length));
    expect(third.lookup(Duration.zero), frame);
    expect(third.bytes, data.length);
    bytes[232 + 25] ^= 1;
    expect(await archive.load(a), isNull);
    expect(await archive.load(c), isNotNull);
  });

  test(
    'reject malformed ranges and impossible index fields before body reads',
    () async {
      final valid = await file.readAsBytes();
      for (final field in [0, 8, 12, 16 + 64, 16 + 68, 16 + 72 + 32]) {
        final bad = valid.sublist(0)..[field] ^= 1;
        expect(
          await ScrubArchive.open(
            (offset, length) async => bad.sublist(offset, offset + length),
          ),
          isNull,
        );
      }
      final repeated = valid.sublist(0)..setRange(88, 120, valid, 16);
      expect(
        await ScrubArchive.open((o, l) async => repeated.sublist(o, o + l)),
        isNull,
      );
      expect(await ScrubArchive.open((o, l) async => Uint8List(2)), isNull);
      expect(
        await ScrubArchive.open(
          (o, l) async => throw const FileSystemException(),
        ),
        isNull,
      );
      final header = valid.sublist(0, 16)..setAll(8, word(1001));
      expect(
        await ScrubArchive.open((o, l) async {
          expect(o, 0);
          return header;
        }),
        isNull,
      );
      expect(ScrubPack.fromBytes(Uint8List(2)), isNull);
    },
  );

  test('invalid inputs cannot replace a working archive', () async {
    final expected = await file.readAsBytes();
    await expectLater(
      ScrubArchive.write(file, {a: null, a.toUpperCase(): null}),
      throwsArgumentError,
    );
    await source.writeAsBytes([1, 2]);
    await expectLater(
      ScrubArchive.write(file, {a: source}),
      throwsFormatException,
    );
    expect(await file.readAsBytes(), expected);
  });
}
