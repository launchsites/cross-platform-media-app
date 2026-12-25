import 'dart:async';
import 'dart:typed_data';
import 'package:studio_storage/studio_storage.dart';
import 'preview_frames.dart';
import 'scrub_archive.dart';

/// One optional file at a time. An explicit drag supersedes read-ahead.
class ScrubSession {
  ScrubSession(this.hashes, this.frames, this.fetch, this.active);
  final List<String> hashes;
  final PreviewFrames frames;
  final Future<Uint8List?> Function(String, int, int, CancellationToken) fetch;
  ScrubArchive? _archive;
  bool _missing = false;
  Future<Uint8List?> _range(int offset, int length) async {
    final token = _token;
    if (_closed || !active() || token == null || token.isCancelled) return null;
    final data = await fetch(hashes.first, offset, length, token);
    if (data == null && !token.isCancelled) {
      throw StateError('Missing preview range');
    }
    return data;
  }

  final bool Function() active;
  final _tried = <int>{};
  final _retry = <int, DateTime>{};
  int? _loading;
  Future<void>? _pending;
  CancellationToken? _token;
  bool _closed = false;

  void prefetch(int current) {
    if (_closed || _missing || _loading != null || !active()) return;
    for (int n = 0; n < hashes.length; n++) {
      final i = (current + n) % hashes.length;
      if (_tried.contains(i) || frames.contains(hashes[i]) || _cooling(i)) {
        continue;
      }
      unawaited(_start(i));
      break;
    }
  }

  bool _cooling(int i) => _retry[i]?.isAfter(DateTime.now()) ?? false;

  Future<void> request(int i, Duration offset) async {
    if (_closed ||
        _missing ||
        !active() ||
        frames.contains(hashes[i]) ||
        _cooling(i)) {
      return;
    }
    if (_loading == i) return _pending;
    _token?.cancel();
    await _start(i);
  }

  Future<void> _start(int i) {
    _loading = i;
    final token = _token = CancellationToken();
    return _pending = _load(i, token);
  }

  Future<void> _load(int i, CancellationToken token) async {
    final timer = Timer(const Duration(seconds: 18), token.cancel);
    try {
      if (_archive == null) {
        final archive = await ScrubArchive.open((offset, length) async {
          if (offset == 0 && length == 16) {
            final data = await fetch(hashes.first, offset, length, token);
            if (data == null && !token.isCancelled) _missing = true;
            return data;
          }
          return _range(offset, length);
        });
        if (_closed || !active() || token.isCancelled) return;
        _archive = archive;
      }
      final pack = await _archive?.load(hashes[i]);
      if (_closed || !active() || token.isCancelled) return;
      _tried.add(i);
      if (pack != null) {
        frames.install(hashes[i], pack);
      } else {
        _retry[i] = DateTime.now().add(const Duration(minutes: 2));
      }
    } catch (_) {
      if (!token.isCancelled) {
        _retry[i] = DateTime.now().add(const Duration(seconds: 15));
      }
    } finally {
      timer.cancel();
      if (identical(token, _token)) {
        _loading = null;
        if (token.isCancelled) {
          _retry[i] = DateTime.now().add(const Duration(seconds: 15));
        }
      }
    }
  }

  void close() {
    _closed = true;
    _token?.cancel();
  }
}
