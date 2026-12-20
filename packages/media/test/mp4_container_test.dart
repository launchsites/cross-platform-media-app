import 'dart:io';
import 'dart:typed_data';

import 'package:studio_media/studio_media.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  setUp(() async => root = await Directory.systemTemp.createTemp('mp4-boxes-'));
  tearDown(() async => root.delete(recursive: true));
  Future<String?> inspect(List<int> bytes) async {
    final file = await File('${root.path}/bytes.mp4').writeAsBytes(bytes);
    return const Mp4ContainerProbe().inspect(file);
  }

  List<int> valid(String brand) => [
    ..._box('ftyp', [...brand.codeUnits, 0, 0, 0, 0]),
    ..._box('moov', []),
    ..._box('mdat', [1]),
  ];
  test(
    'streaming requires a single nonempty moov before data and no fragments',
    () async {
      final header = _box('ftyp', [...'isom'.codeUnits, 0, 0, 0, 0]);
      final movie = _box('moov', _box('mvhd', [1]));
      final data = _box('mdat', [1]);
      Future<bool?> streamable(List<int> boxes) async {
        final file = await File(
          '${root.path}/layout.mp4',
        ).writeAsBytes([...header, ...boxes]);
        return (await const Mp4ContainerProbe().layout(file))?.fastStart;
      }

      expect(await streamable([...movie, ...data]), isTrue);
      expect(await streamable([...data, ...movie]), isFalse);
      expect(await streamable([...movie, ...movie, ...data]), isFalse);
      expect(
        await streamable([...movie, ..._box('moof', []), ...data]),
        isFalse,
      );
      expect(await streamable([...movie, ...data, 1]), isNull);
    },
  );
  test(
    'actual supported MP4 brand is independent of extension and QuickTime tags',
    () async {
      expect(await inspect(valid('isom')), 'isom');
      expect(await inspect(valid('mp42')), 'mp42');
      expect(await inspect(valid('qt  ')), isNull);
      expect(await inspect(valid('zzzz')), isNull);
    },
  );
  test(
    'truncated, duplicate and out-of-bounds boxes cannot establish MP4 proof',
    () async {
      final bytes = valid('isom');
      expect(await inspect(bytes.take(bytes.length - 1).toList()), isNull);
      expect(
        await inspect([
          ...bytes,
          ..._box('ftyp', [...'isom'.codeUnits, 0, 0, 0, 0]),
        ]),
        isNull,
      );
      final oversized = [...bytes];
      oversized[0] = 0x7f;
      expect(await inspect(oversized), isNull);
      expect(
        await inspect([
          ..._box('ftyp', [...'isom'.codeUnits, 0, 0, 0, 0]),
          ..._box('moov', []),
        ]),
        isNull,
      );
    },
  );
  test(
    'top-level box walk is bounded and does not read media payloads',
    () async {
      final excessive = [
        ..._box('ftyp', [...'isom'.codeUnits, 0, 0, 0, 0]),
        for (var i = 0; i < 10000; i++) ..._box('free', []),
        ..._box('moov', []),
        ..._box('mdat', [1]),
      ];
      expect(await inspect(excessive), isNull);
    },
  );
  test(
    'possible clean-aperture metadata conservatively prevents preview proof',
    () async {
      expect(
        await inspect([
          ..._box('ftyp', [...'isom'.codeUnits, 0, 0, 0, 0]),
          ..._box('moov', _box('clap', List.filled(32, 0))),
          ..._box('mdat', [1]),
        ]),
        isNull,
      );
    },
  );
}

List<int> _box(String type, List<int> payload) {
  final header = ByteData(8)..setUint32(0, payload.length + 8);
  header.buffer.asUint8List().setRange(4, 8, type.codeUnits);
  return [...header.buffer.asUint8List(), ...payload];
}
