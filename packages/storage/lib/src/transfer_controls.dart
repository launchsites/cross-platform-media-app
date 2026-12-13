import 'dart:async';
import 'dart:math';

import 'provider.dart';

enum TransferHoldReason {
  userPaused,
  appInactive,
  noNetwork,
  streamPriority,
  networkCongestion,
}

/// Shared pacing for foreground copies. Reservations include all workers, so
/// concurrency cannot multiply the configured byte rate. No invented speed or
/// congestion measurement is derived from this limiter.
final class TransferBandwidthLimiter {
  final Stopwatch _clock = Stopwatch()..start();
  int? _bytesPerSecond;
  int _reservedUntilUs = 0;
  int _revision = 0;
  int? get bytesPerSecond => _bytesPerSecond;

  void configure(int? bytesPerSecond) {
    if (bytesPerSecond != null && bytesPerSecond <= 0) {
      throw ArgumentError.value(
        bytesPerSecond,
        'bytesPerSecond',
        'Must be positive or null',
      );
    }
    if (_bytesPerSecond == bytesPerSecond) return;
    _bytesPerSecond = bytesPerSecond;
    resetReservations();
  }

  void resetReservations() {
    _reservedUntilUs = _clock.elapsedMicroseconds;
    _revision++;
  }

  Future<void> acquire(int bytes, CancellationToken cancellation) async {
    if (bytes < 0) throw ArgumentError.value(bytes, 'bytes');
    cancellation.throwIfCancelled();
    final rate = _bytesPerSecond;
    if (rate == null || bytes == 0) return;
    final revision = _revision;
    final due =
        max(_clock.elapsedMicroseconds, _reservedUntilUs) +
        (bytes * 1000000 / rate).ceil();
    _reservedUntilUs = due;
    while (_clock.elapsedMicroseconds < due) {
      cancellation.throwIfCancelled();
      if (revision != _revision) return acquire(bytes, cancellation);
      final remaining = due - _clock.elapsedMicroseconds;
      await Future<void>.delayed(
        Duration(microseconds: min(100000, max(1, remaining))),
      );
    }
    cancellation.throwIfCancelled();
  }
}

final class TransferWaitFailure implements Exception {
  const TransferWaitFailure(this.jobId, this.message);
  final String jobId;
  final String message;
  @override
  String toString() => message;
}
