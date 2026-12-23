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

/// Targets the amount handed to the provider. Bytes already buffered by a
/// native client, including retries, cannot be recalled or precisely paced.
typedef TransferBudget = ({int? bytesPerSecond, bool congested});

/// Uses a monotonic clock. Only real stream samples can restore capacity after
/// congestion. Re-reading a snapshot must never count as a healthy sample.
final class RealtimeTransferPolicy {
  static const _mbps = 125000;
  static const _hold = (bytesPerSecond: null, congested: true);
  static const _waiting = (bytesPerSecond: null, congested: false);
  static const _recovery = Duration(seconds: 20);
  Duration? _sampleAt, _changedAt, _pressureAt, _healthySince;
  int _rate = 6 * _mbps;
  bool _paused = false;

  void _reset() {
    _sampleAt = _changedAt = _pressureAt = _healthySince = null;
    _rate = 6 * _mbps;
    _paused = false;
  }

  TransferBudget update({
    required Duration now,
    required bool recording,
    required bool voice,
    required bool streaming,
    required bool live,
    bool sample = false,
    double? congestion,
    int? queuedBytes,
    double? outputBytesPerSecond,
    bool transferStalled = false,
  }) {
    final ceiling = (voice ? 8 : 10) * _mbps;
    if (!streaming) {
      _reset();
      if (!recording && !voice) return _waiting;
      // Transfer progress is only a hint. A provider stall alone must not
      // suspend the very transfer needed to detect recovery.
      return (
        bytesPerSecond: transferStalled ? ceiling ~/ 2 : ceiling,
        congested: false,
      );
    }
    if (!live) {
      _reset();
      return _hold;
    }
    if (_sampleAt != null && now - _sampleAt! >= const Duration(seconds: 10)) {
      _reset();
    }
    if (sample &&
        congestion != null &&
        congestion.isFinite &&
        congestion >= 0) {
      _sampleAt = now;
      _changedAt ??= now;
      // At least a quarter second of outstanding data, with a floor to
      // tolerate a normal transient burst of packets after a keyframe.
      final queued = queuedBytes ?? 0;
      final speed = outputBytesPerSecond ?? 0;
      final limit = speed.isFinite ? max(192000, speed / 4) : 192000;
      final pressure = congestion >= .2 || queued >= limit;
      if (pressure) {
        _healthySince = null;
        if (queued >= 4 * limit ||
            _pressureAt == null ||
            now - _pressureAt! >= const Duration(seconds: 2)) {
          _pressureAt = _changedAt = now;
          if (queued >= 4 * limit || _rate <= _mbps) {
            _paused = true;
            _rate = _mbps;
          } else {
            _rate = max(_mbps, _rate ~/ 2);
          }
        }
      } else {
        _healthySince ??= now;
        if (_paused && now - _healthySince! >= const Duration(seconds: 10)) {
          _paused = false;
          _changedAt = now;
        } else if (!_paused &&
            now - _healthySince! >= _recovery &&
            now - _changedAt! >= _recovery) {
          _rate = min(ceiling, _rate + _mbps);
          _changedAt = now;
        }
      }
    }
    if (_paused) return _hold;
    if (_sampleAt == null) return _waiting;
    return (bytesPerSecond: min(ceiling, _rate), congested: false);
  }
}
