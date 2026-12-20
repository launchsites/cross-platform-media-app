import 'dart:io';
import 'dart:typed_data';
import 'models.dart';

/// Bounded ISO-BMFF structure inspection, independent of extension or tags.
/// Codec/playability validation must still be supplied by a real media parser.
final class Mp4ContainerProbe {
  const Mp4ContainerProbe();

  static const supportedBrands = {
    'isom',
    'iso2',
    'iso3',
    'iso4',
    'iso5',
    'iso6',
    'iso7',
    'iso8',
    'iso9',
    'mp41',
    'mp42',
    'avc1',
    'dash',
    'cmfc',
    'cmfs',
    'M4V ',
    'MSNV',
  };

  Future<String?> inspect(File file, {MediaCancellation? cancellation}) async =>
      (await layout(file, cancellation: cancellation))?.brand;

  /// Container proof alone does not establish codec or playback support.
  Future<({String brand, bool fastStart})?> layout(
    File file, {
    MediaCancellation? cancellation,
  }) async {
    cancellation?.throwIfCancelled();
    final handle = await file.open();
    try {
      final length = await handle.length();
      if (length < 32) return null;
      var offset = 0, boxes = 0;
      var movie = false, media = false, fastStart = true;
      String? brand;
      while (offset < length) {
        cancellation?.throwIfCancelled();
        if (++boxes > 10000 || length - offset < 8) return null;
        await handle.setPosition(offset);
        final header = await handle.read(8);
        if (header.length != 8 || header.skip(4).any((v) => v < 32 || v > 126))
          return null;
        final type = String.fromCharCodes(header.sublist(4));
        var size = ByteData.sublistView(header).getUint32(0);
        var headerBytes = 8;
        if (size == 1) {
          final extended = await handle.read(8);
          if (extended.length != 8) return null;
          size = ByteData.sublistView(extended).getUint64(0);
          headerBytes = 16;
        } else if (size == 0) {
          size = length - offset;
        }
        if (size < headerBytes || size > length - offset) return null;
        if (offset == 0) {
          if (type != 'ftyp' || size < headerBytes + 8 || size > 4096) {
            return null;
          }
          final brands = await handle.read(size - headerBytes);
          if (brands.length != size - headerBytes) return null;
          brand = String.fromCharCodes(brands.take(4));
          if (!supportedBrands.contains(brand)) return null;
        } else if (type == 'ftyp') {
          return null;
        }
        if (type == 'moof' || type == 'mfra' || type == 'sidx')
          fastStart = false;
        if (type == 'mdat' && !movie) fastStart = false;
        if (type == 'moov') {
          if (movie || size == headerBytes) fastStart = false;
          movie = true;
          // An optional preview need not accept arbitrary presentation edits.
          // Bound movie metadata and reject even a possible clean-aperture box:
          // fractional crop/offsets can be rounded away by some media parsers.
          // A signature in unrelated metadata may conservatively choose a file
          // attachment; it can never manufacture video eligibility.
          if (size - headerBytes > 8 * 1024 * 1024) return null;
          await handle.setPosition(offset + headerBytes);
          final metadata = await handle.read(size - headerBytes);
          if (metadata.length != size - headerBytes) return null;
          for (var i = 0; i + 3 < metadata.length; i++) {
            if ((metadata[i] == 0x63 &&
                    metadata[i + 1] == 0x6c &&
                    metadata[i + 2] == 0x61 &&
                    metadata[i + 3] == 0x70) ||
                (metadata[i] == 0x63 &&
                    metadata[i + 1] == 0x6d &&
                    metadata[i + 2] == 0x6f &&
                    metadata[i + 3] == 0x76))
              return null;
          }
        }
        if (type == 'mdat' && size > headerBytes) media = true;
        offset += size;
      }
      if (offset != length || !movie || !media || brand == null) return null;
      return (brand: brand, fastStart: fastStart);
    } finally {
      await handle.close();
    }
  }
}
