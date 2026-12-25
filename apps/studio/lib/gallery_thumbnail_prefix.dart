import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

/// A disposable first-frame source for fast-start MP4s with no Telegram image.
/// Never write to the media cache. A clipped mdat belongs only to this preview.
Uint8List? galleryFrameSource(Uint8List prefix, int originalLength) {
  if (prefix.length >= originalLength || prefix.length > 1024 * 1024) {
    return null;
  }
  final header = ByteData.sublistView(prefix);
  var cursor = 0;
  var hasMovie = false;
  for (var boxes = 0; boxes < 128 && cursor + 8 <= prefix.length; boxes++) {
    final size = header.getUint32(cursor);
    final type = String.fromCharCodes(prefix, cursor + 4, cursor + 8);
    if (cursor == 0 && (type != 'ftyp' || size < 16 || size > 4096)) {
      return null;
    }
    if (type == 'mdat') {
      if (!hasMovie ||
          cursor + 8 >= prefix.length ||
          (size != 0 && size != originalLength - cursor)) {
        return null;
      }
      final copy = Uint8List.fromList(prefix);
      ByteData.sublistView(copy).setUint32(cursor, copy.length - cursor);
      return copy;
    }
    if (size < 8 || size > prefix.length - cursor) return null;
    if (type == 'moov') hasMovie = true;
    cursor += size;
  }
  return null;
}

/// Called serially by GalleryThumbnailQueue. Keyed within one account and
/// destination. Discard the temporary video prefix even on decoder failure.
Future<String?> galleryRemoteFrame({
  required Directory support,
  required String cacheKey,
  required int bytes,
  Uint8List? playedFrame,
  required bool Function() current,
  required Future<Uint8List> Function(int length) read,
  required Future<String?> Function(String source, String output) decode,
}) async {
  if (!current() ||
      bytes < 128 * 1024 ||
      !RegExp(r'^[a-f0-9]{64}$').hasMatch(cacheKey)) {
    return null;
  }
  final cache = Directory(p.join(support.path, 'gallery-covers'));
  await cache.create();
  if (await FileSystemEntity.type(cache.path, followLinks: false) !=
      FileSystemEntityType.directory) {
    return null;
  }
  final ext = Platform.isIOS ? 'jpg' : 'png';
  final output = p.join(cache.path, '$cacheKey.$ext');
  if (await FileSystemEntity.type(output, followLinks: false) ==
      FileSystemEntityType.file) {
    return current() ? output : null;
  }
  final played = p.join(cache.path, '$cacheKey.png');
  if (played != output &&
      await FileSystemEntity.type(played, followLinks: false) ==
          FileSystemEntityType.file) {
    return current() ? played : null;
  }
  if (!current()) return null;
  if (playedFrame != null) {
    if (playedFrame.length > 1024 * 1024 ||
        playedFrame.length < 8 ||
        ByteData.sublistView(playedFrame).getUint32(0) != 0x89504e47) {
      return null;
    }
    final staging = await cache.createTemp('played-');
    try {
      final file = await File(
        p.join(staging.path, 'cover.png'),
      ).writeAsBytes(playedFrame);
      if (!current()) return null;
      await trimGalleryCovers(cache);
      await file.rename(played);
      return played;
    } finally {
      await staging.delete(recursive: true);
    }
  }
  final length = (bytes ~/ 2).clamp(1, 1024 * 1024);
  final prefix = await read(length);
  if (!current() || prefix.length != length) return null;
  final source = galleryFrameSource(prefix, bytes);
  if (source == null) return null;
  final temp = await cache.createTemp('frame-');
  try {
    final file = await File(
      p.join(temp.path, 'source.mp4'),
    ).writeAsBytes(source);
    if (!current()) return null;
    final decoded = await decode(file.path, p.join(temp.path, 'frame.png'));
    if (decoded == null || !current()) return null;
    final image = File(decoded);
    if (await image.length() > 1024 * 1024) return null;
    await trimGalleryCovers(cache);
    if (!current()) return null;
    await image.rename(output);
    return output;
  } finally {
    await temp.delete(recursive: true);
  }
}

Future<void> trimGalleryCovers(Directory cache) async {
  final existing = await cache
      .list(followLinks: false)
      .where(
        (entry) =>
            entry is File &&
            RegExp(
              r'^[a-f0-9]{64}\.(png|jpg)$',
            ).hasMatch(p.basename(entry.path)),
      )
      .toList();
  if (existing.length >= 64) {
    existing.sort(
      (a, b) => a.statSync().modified.compareTo(b.statSync().modified),
    );
    for (final entry in existing.take(existing.length - 63)) {
      await entry.delete();
    }
  }
}
