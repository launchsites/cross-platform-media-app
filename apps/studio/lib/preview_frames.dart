import 'dart:typed_data';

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
    final second = at.inSeconds;
    return _frames[(hash, second)] ??
        _frames[(hash, second - 1)] ??
        _frames[(hash, second + 1)];
  }

  List<Uint8List> gallery(String hash) {
    final times = [
      for (final key in _frames.keys)
        if (key.$1 == hash) key.$2,
    ]..sort();
    return [for (final t in times.take(10)) _frames[(hash, t)]!];
  }
}
