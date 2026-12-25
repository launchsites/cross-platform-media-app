import 'dart:async';

/// One decoder at a time. Scrolling can request the same preview repeatedly;
/// active work is shared and off-screen requests cannot grow an unbounded queue.
class GalleryThumbnailQueue {
  static const maximumPending = 24;
  static const _maximumRecentFailures = 64;
  static const _retryDelay = Duration(seconds: 30);
  final _pending = <String, Completer<String?>>{};
  final _recentFailures = <String, Duration>{};
  final _clock = Stopwatch()..start();
  Future<void> _tail = Future.value();
  bool _closed = false;

  Future<String?> run(String key, Future<String?> Function() load) {
    if (_closed) return Future.value(null);
    final existing = _pending[key];
    if (existing != null) return existing.future;
    final failure = _recentFailures[key];
    if (_pending.length >= maximumPending ||
        (failure != null && _clock.elapsed - failure < _retryDelay)) {
      return Future.value(null);
    }
    _recentFailures.remove(key);
    final completion = _pending[key] = Completer<String?>();
    _tail = _tail.then((_) async {
      try {
        completion.complete(_closed ? null : await load());
      } catch (_) {
        _recentFailures[key] = _clock.elapsed;
        if (_recentFailures.length > _maximumRecentFailures) {
          _recentFailures.remove(_recentFailures.keys.first);
        }
        completion.complete(null);
      } finally {
        _pending.remove(key);
      }
    });
    return completion.future;
  }

  void retryFailed() => _recentFailures.clear();

  Future<void> close() {
    _closed = true;
    return _tail;
  }
}
