import 'dart:io';
import 'dart:typed_data';

/// Optional preview frames for one recording part. Reads never touch the video.
final class ScrubPack {
  ScrubPack._(this.bytes, this._stepUs, this._frames);

  final int bytes;
  final int _stepUs;
  final List<Uint8List?> _frames;

  static Future<ScrubPack?> read(File file) async {
    try {
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
          FileSystemEntityType.file) {
        return null;
      }
      final input = await file.open();
      try {
        final size = await input.length();
        if (size < 20 || size > 4 * 1024 * 1024) return null;
        final data = await input.read(size);
        if (data.length != size || await input.length() != size) return null;
        return fromBytes(data);
      } finally {
        await input.close();
      }
    } on FileSystemException {
      return null;
    }
  }

  static ScrubPack? fromBytes(Uint8List data) {
    if (data.length < 20 || data.length > 4 * 1024 * 1024) return null;
    if (String.fromCharCodes(data, 0, 8) != 'STUPREV1') return null;
    final view = ByteData.sublistView(data);
    final step = view.getUint32(8, Endian.little);
    final count = view.getUint32(12, Endian.little);
    if (step < 1000 || step > 60000 || count == 0 || count > 600) return null;

    final frames = <Uint8List?>[];
    var cursor = 16;
    for (var i = 0; i < count; i++) {
      if (cursor + 4 > data.length) return null;
      final size = view.getUint32(cursor, Endian.little);
      cursor += 4;
      if (size > data.length - cursor) return null;
      final jpeg = Uint8List.sublistView(data, cursor, cursor + size);
      frames.add(_smallJpeg(jpeg) ? jpeg.asUnmodifiableView() : null);
      cursor += size;
    }
    if (cursor != data.length || frames.every((frame) => frame == null)) {
      return null;
    }
    return ScrubPack._(data.length, step * 1000, frames);
  }

  /// Prefer a nearby frame over displaying an unrelated scene across a gap.
  Uint8List? lookup(Duration at) {
    final time = at.inMicroseconds;
    if (time < 0 || time > _stepUs * _frames.length) return null;
    final nearest = (time + _stepUs ~/ 2) ~/ _stepUs;
    final direction = time < nearest * _stepUs ? -1 : 1;
    for (final i in [nearest, nearest + direction, nearest - direction]) {
      if (i >= 0 &&
          i < _frames.length &&
          (time - i * _stepUs).abs() <= _stepUs) {
        final frame = _frames[i];
        if (frame != null) return frame;
      }
    }
    return null;
  }

  // Bound dimensions before passing compressed frames to the system decoder.
  static bool _smallJpeg(Uint8List jpeg) {
    final data = ByteData.sublistView(jpeg);
    final end = jpeg.length - 2;
    if (end < 16 ||
        data.getUint16(0) != 0xffd8 ||
        data.getUint16(end) != 0xffd9) {
      return false;
    }
    var found = false;
    var offset = 2;
    while (offset + 4 <= end) {
      if (jpeg[offset] != 0xff) return false;
      final marker = jpeg[offset + 1];
      final length = data.getUint16(offset + 2);
      if (length < 2 || offset + 2 + length > end) return false;
      if (marker == 0xc0 || marker == 0xc2) {
        if (found || length < 11 || jpeg[offset + 4] != 8) return false;
        final h = data.getUint16(offset + 5), w = data.getUint16(offset + 7);
        if (w < 1 || h < 1 || w > 320 || h > 320) return false;
        found = true;
      } else if (marker == 0xda) {
        return found && length >= 8 && offset + 2 + length < end;
      } else if (marker != 0xdb &&
          marker != 0xc4 &&
          marker != 0xdd &&
          marker != 0xfe &&
          (marker < 0xe0 || marker > 0xef)) {
        return false;
      }
      offset += 2 + length;
    }
    return false;
  }
}
