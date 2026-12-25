import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'scrub_pack.dart';

typedef _Reader = Future<Uint8List?> Function(int offset, int length);
typedef _Entry = ({int offset, int length, String digest});

/// One small range index for a recording, followed by independent preview packs.
final class ScrubArchive {
  ScrubArchive._(this._read, this._parts);
  final _Reader _read;
  final Map<String, _Entry> _parts;

  static const _magic = 'STUARCH1';
  static const _maxSize = 128 * 1024 * 1024;
  static const _maxPack = 4 * 1024 * 1024;
  static const _record = 72;
  static const _header = 16;
  static const _maxParts = 1000;
  static final _sha = RegExp(r'^[0-9a-fA-F]{64}$');

  static Future<void> write(File out, Map<String, File?> parts) async {
    if (parts.isEmpty || parts.length > _maxParts) {
      throw ArgumentError('Invalid preview part count.');
    }
    final sources = <String, File?>{};
    for (final entry in parts.entries) {
      final key = entry.key.toLowerCase();
      if (!_sha.hasMatch(key) ||
          sources.containsKey(key) ||
          entry.value?.absolute.path == out.absolute.path) {
        throw ArgumentError('Invalid or duplicate preview source.');
      }
      sources[key] = entry.value;
    }
    final table = Uint8List(_header + sources.length * _record);
    final view = ByteData.sublistView(table);
    table.setAll(0, _magic.codeUnits);
    view.setUint32(8, sources.length, Endian.little);
    final temp = await out.parent.createTemp('.preview-');
    try {
      final staged = File('${temp.path}/archive');
      final sink = await staged.open(mode: FileMode.write);
      try {
        await sink.writeFrom(table);
        var cursor = table.length;
        var pos = _header;
        for (final entry in sources.entries) {
          for (var i = 0; i < 32; i++) {
            table[pos + i] = int.parse(
              entry.key.substring(i * 2, i * 2 + 2),
              radix: 16,
            );
          }
          view.setUint32(pos + 64, cursor, Endian.little);
          final source = entry.value;
          if (source != null) {
            final data = await _readPack(source);
            if (cursor + data.length > _maxSize) {
              throw const FormatException('Preview archive too large.');
            }
            table.setAll(pos + 32, sha256.convert(data).bytes);
            view.setUint32(pos + 68, data.length, Endian.little);
            await sink.writeFrom(data);
            cursor += data.length;
          }
          pos += _record;
        }
        await sink.setPosition(0);
        await sink.writeFrom(table);
        await sink.flush();
      } finally {
        await sink.close();
      }
      await staged.rename(out.path);
    } finally {
      await temp.delete(recursive: true);
    }
  }

  static Future<Uint8List> _readPack(File file) async {
    const invalid = FormatException('Invalid preview pack.');
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw invalid;
    }
    final input = await file.open();
    try {
      final size = await input.length();
      if (size < 20 || size > _maxPack) throw invalid;
      final data = await input.read(size);
      if (data.length != size ||
          await input.length() != size ||
          ScrubPack.fromBytes(data) == null) {
        throw invalid;
      }
      return data;
    } finally {
      await input.close();
    }
  }

  static Future<ScrubArchive?> open(
    Future<Uint8List?> Function(int offset, int length) read,
  ) async {
    try {
      final head = await read(0, _header);
      if (head == null ||
          head.length != _header ||
          String.fromCharCodes(head, 0, 8) != _magic) {
        return null;
      }
      final header = ByteData.sublistView(head);
      final count = header.getUint32(8, Endian.little);
      if (count == 0 ||
          count > _maxParts ||
          header.getUint32(12, Endian.little) != 0) {
        return null;
      }
      final index = await read(_header, count * _record);
      if (index == null || index.length != count * _record) return null;
      final view = ByteData.sublistView(index);
      final parts = <String, _Entry>{};
      var cursor = _header + index.length;
      for (var pos = 0; pos < index.length; pos += _record) {
        final key = Digest(index.sublist(pos, pos + 32)).toString();
        final checksum = index.sublist(pos + 32, pos + 64);
        final offset = view.getUint32(pos + 64, Endian.little);
        final length = view.getUint32(pos + 68, Endian.little);
        if (parts.containsKey(key) ||
            offset != cursor ||
            length > _maxPack ||
            cursor + length > _maxSize ||
            (length == 0 ? checksum.any((b) => b != 0) : length < 20)) {
          return null;
        }
        parts[key] = (
          offset: offset,
          length: length,
          digest: Digest(checksum).toString(),
        );
        cursor += length;
      }
      return ScrubArchive._(read, parts);
    } on Exception {
      return null;
    }
  }

  Future<ScrubPack?> load(String mediaSha) async {
    final entry = _parts[mediaSha.toLowerCase()];
    if (entry == null || entry.length == 0) return null;
    try {
      final bytes = await _read(entry.offset, entry.length);
      if (bytes == null ||
          bytes.length != entry.length ||
          sha256.convert(bytes).toString() != entry.digest) {
        return null;
      }
      return ScrubPack.fromBytes(bytes);
    } on Exception {
      return null;
    }
  }
}
