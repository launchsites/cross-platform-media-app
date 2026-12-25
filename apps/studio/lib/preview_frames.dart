import 'dart:typed_data';
import 'scrub_pack.dart';

/// Compressed stills only. No network work, video decoding or I/O on lookup.
final class PreviewFrames {
  PreviewFrames({this.limit = 16 * 1024 * 1024});
  final int limit;
  final _frames = <(String, int), Uint8List>{};
  int _bytes = 0;

  void remember(String hash, Duration at, Uint8List data) {
    if (hash.isEmpty || at.isNegative || data.isEmpty || data.length > limit) {
      return;
    }
    final key = (hash, at.inSeconds);
    _bytes -= _frames.remove(key)?.length ?? 0;
    while (_bytes + data.length > limit) {
      _bytes -= _frames.remove(_frames.keys.first)!.length;
    }
    _frames[key] = data;
    _bytes += data.length;
  }

  Uint8List? lookup(String hash, Duration at) {
    final image = _packs[hash]?.lookup(at);
    if (image != null) return image;
    final second = at.inSeconds;
    return _frames[(hash, second)] ??
        _frames[(hash, second - 1)] ??
        _frames[(hash, second + 1)];
  }

  final _packs = <String, ScrubPack>{};
  int _packBytes = 0;
  bool contains(String hash) => _packs.containsKey(hash);
  void install(String hash, ScrubPack pack) {
    _packBytes -= _packs.remove(hash)?.bytes ?? 0;
    while (_packBytes + pack.bytes > 48 * 1024 * 1024 && _packs.isNotEmpty) {
      _packBytes -= _packs.remove(_packs.keys.first)!.bytes;
    }
    _packs[hash] = pack;
    _packBytes += pack.bytes;
  }
}
