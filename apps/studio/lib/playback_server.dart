import 'playback_trace.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';
import 'package:studio_storage/studio_storage.dart';

typedef PlaybackRead =
    Future<Uint8List> Function(
      int part,
      int offset,
      int length,
      CancellationToken token,
    );

/// A single player's private, temporary endpoint. The native decoder decides
/// which bytes it needs, including the MP4 index and the keyframe after a seek.
final class PlaybackServer {
  PlaybackServer._(this._http, this._sizes, this._read, this._wav);
  final bool _wav;
  String get _extension => _wav ? "wav" : "mp4";
  final HttpServer _http;
  final List<int> _sizes;
  final PlaybackRead _read;
  final _key = _secret();
  static String _secret() {
    final r = Random.secure();
    return base64Url.encode(List.generate(24, (_) => r.nextInt(256)));
  }

  static const _block = 256 * 1024;
  final _cache = <(int, int), Uint8List>{};
  final _pending = <(int, int), Future<Uint8List>>{};
  var _token = CancellationToken();
  bool _closed = false;
  String get _host => '127.0.0.1:${_http.port}';
  String url(int part) => 'http://$_host/$_key/$part.$_extension';

  static Future<PlaybackServer> open(
    List<int> sizes,
    PlaybackRead read, {
    bool wav = false,
  }) async {
    if (sizes.isEmpty || sizes.any((s) => s <= 0)) {
      throw ArgumentError('Invalid media sizes');
    }
    final http = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final server = PlaybackServer._(http, List.unmodifiable(sizes), read, wav);
    http.listen(server._serve, onError: (Object _) {});
    return server;
  }

  void seek(int part, Duration offset) {
    if (_closed) return;
    _token.cancel();
    _token = CancellationToken();
    _pending.clear();
  }

  Future<void> close() async {
    _closed = true;
    _token.cancel();
    _cache.clear();
    _pending.clear();
    await _http.close(force: true);
  }

  Future<Uint8List> _load(int part, int start, CancellationToken token) async {
    final key = (part, start);
    final hit = _cache.remove(key);
    if (hit != null) return _cache[key] = hit;
    final pending = _pending[key];
    if (pending != null) return pending;
    final length = min(_block, _sizes[part] - start);
    Future<Uint8List> read() async {
      for (var attempt = 0; ; attempt++) {
        token.throwIfCancelled();
        try {
          return await _read(part, start, length, token);
        } on ProviderFailure catch (e) {
          if (!e.retryable ||
              e.retryAfter != null ||
              e.requiresAuthentication ||
              attempt >= 2) {
            rethrow;
          }
          await Future<void>.delayed(Duration(milliseconds: 250 << attempt));
        }
      }
    }

    final clock = PlaybackTrace.enabled ? (Stopwatch()..start()) : null;
    PlaybackTrace.mark('request', part);
    final future = read();
    _pending[key] = future;
    try {
      final data = await future;
      PlaybackTrace.mark('bytes', clock?.elapsedMilliseconds ?? 0);
      token.throwIfCancelled();
      if (data.length != length) throw const HttpException('Incomplete media');
      if (_cache.length >= 80) _cache.remove(_cache.keys.first);
      return _cache[key] = data;
    } finally {
      if (token.isCancelled) PlaybackTrace.mark('cancel');
      if (identical(token, _token)) _pending.remove(key);
    }
  }

  (int, int)? _range(String header, int size) {
    final m = RegExp(r'^bytes=(\d*)-(\d*)$').firstMatch(header);
    if (m == null) return null;
    final left = int.tryParse(m[1]!);
    final right = int.tryParse(m[2]!);
    if (m[1]!.isEmpty && right != null && right > 0) {
      return (max(0, size - right), size - 1);
    }
    if (left == null || left >= size) return null;
    if (m[2]!.isEmpty) return (left, size - 1);
    if (right == null || right < left) return null;
    return (left, min(right, size - 1));
  }

  Future<void> _serve(HttpRequest req) async {
    final res = req.response;
    var done = false, started = false;
    unawaited(
      res.done.then<void>(
        (_) {
          done = true;
        },
        onError: (Object _) {
          done = true;
        },
      ),
    );
    try {
      final path = req.uri.pathSegments;
      final part = path.length == 2
          ? int.tryParse(path.last.split('.').first)
          : null;
      if (_closed ||
          req.headers.value('host') != _host ||
          part == null ||
          part < 0 ||
          part >= _sizes.length ||
          req.uri.toString() != '/$_key/$part.$_extension') {
        res.statusCode = 404;
        return;
      }
      if (req.method != 'GET' && req.method != 'HEAD') {
        res.statusCode = 405;
        return;
      }
      final size = _sizes[part];
      final header = req.headers['range']?.join(',');
      final range = header == null ? (0, size - 1) : _range(header, size);
      res.headers.set('accept-ranges', 'bytes');
      res.headers.set('cache-control', 'private, no-store');
      if (range == null) {
        res.statusCode = 416;
        res.headers.set('content-range', 'bytes */$size');
        return;
      }
      final (first, last) = range;
      if (header != null) {
        res.statusCode = 206;
        res.headers.set('content-range', 'bytes $first-$last/$size');
      }
      res.headers.set('content-type', _wav ? 'audio/wav' : 'video/mp4');
      res.contentLength = last - first + 1;
      if (req.method == 'HEAD') return;
      final token = _token;
      res.bufferOutput = false;
      var offset = first;
      while (!done && offset <= last) {
        token.throwIfCancelled();
        final start = offset - offset % _block;
        final data = await _load(part, start, token);
        token.throwIfCancelled();
        if (done) return;
        final end = min(last + 1, start + data.length);
        started = true;
        res.add(Uint8List.sublistView(data, offset - start, end - start));
        await res.flush();
        offset = end;
      }
    } catch (_) {
      if (!started && !done) {
        try {
          res.statusCode = 503;
          res.contentLength = 0;
        } catch (_) {}
      }
    } finally {
      try {
        await res.close();
      } catch (_) {}
    }
  }
}
