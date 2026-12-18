part of 'provider.dart';

/// A display-only TDLib JPEG already received while listing this exact file.
/// No I/O. Absent for cached/deserialized rows or when Telegram has no preview.
/// Render with a fallback: a valid header doesn't guarantee a decodable image.
Uint8List? telegramVideoThumbnail(RemoteFile file) => _videoPreviews[file];

// Key by object identity so no preview crosses sessions or workspaces or enters
// an index, transfer record, media identity comparison or publication journal.
final _videoPreviews = Expando<Uint8List>();

final class _ThumbnailBudget {
  // Bound aggregate memory even for a channel full of unpaired candidates.
  int _remaining = 2 * 1024 * 1024;

  Uint8List? read(Map<String, Object?> message) {
    final content = message['content'];
    if (content is! Map) return null;
    final video = content['@type'] == 'messageVideo';
    final media = video ? content['video'] : content['document'];
    if (media is! Map ||
        (!video &&
            (content['@type'] != 'messageDocument' ||
                media['mime_type'] != 'video/mp4'))) {
      return null;
    }
    final mini = media['minithumbnail'];
    if (mini is! Map || mini['@type'] != 'minithumbnail') return null;
    final width = mini['width'], height = mini['height'], data = mini['data'];
    if (width is! int ||
        height is! int ||
        width < 1 ||
        height < 1 ||
        width > 128 ||
        height > 128 ||
        data is! String ||
        data.length > 8192 ||
        data.length > _remaining) {
      return null;
    }
    try {
      final jpeg = base64Decode(data);
      if (!_matchesDimensions(jpeg, width, height)) return null;
      _remaining -= jpeg.length;
      return jpeg.asUnmodifiableView();
    } on FormatException {
      return null;
    }
  }

  // TDLib expands stripped thumbnails into baseline JPEGs. Check the frame
  // header itself before the renderer allocates pixels based on its dimensions.
  static bool _matchesDimensions(Uint8List jpeg, int width, int height) {
    final bytes = ByteData.sublistView(jpeg);
    if (jpeg.length < 16 ||
        bytes.getUint16(0) != 0xffd8 ||
        bytes.getUint16(jpeg.length - 2) != 0xffd9)
      return false;
    var offset = 2;
    while (offset + 4 <= jpeg.length - 2) {
      if (jpeg[offset] != 0xff) return false;
      final marker = jpeg[offset + 1];
      final length = bytes.getUint16(offset + 2);
      if (length < 2 || offset + 2 + length > jpeg.length - 2) return false;
      if (marker == 0xc0) {
        return length >= 11 &&
            jpeg[offset + 4] == 8 &&
            bytes.getUint16(offset + 5) == height &&
            bytes.getUint16(offset + 7) == width;
      }
      if (marker != 0xdb &&
          marker != 0xc4 &&
          marker != 0xfe &&
          (marker < 0xe0 || marker > 0xef))
        return false;
      offset += 2 + length;
    }
    return false;
  }
}
