import 'dart:math' as math;
import 'dart:typed_data';

/// A second opinion for recordings with little common audio. Compare only
/// nearby times within each pair of 10-second blocks. Longer offsets use the
/// separate 60-second fingerprint search. Ignore isolated peaks (reused cues).
class ReplayPhase {
  static const _rate = 2000, _length = 10 * 8000, _radius = 8 * _rate;
  static const _n = 1 << 16;
  final _events = <int, List<int>>{};
  void add(List<int> a, int startA, List<int> b, int startB) {
    if ((startA - startB).abs() > 100000) return;
    final usable = math.min(a.length, b.length);
    for (int base = 0; base + _length - 800 <= usable; base += _length) {
      final block = (startA + base * 125) ~/ 10000000;
      if (_events.containsKey(block)) continue;
      final peaks = _peaks(a, b, base, math.min(_length, usable - base));
      _events[block] = [for (final lag in peaks) startA - startB + lag * 500];
    }
  }

  int? correctionUs() {
    final values = _events.values.expand((v) => v);
    final clusters = <List<int>>[];
    for (final center in values) {
      final matches = <int>[];
      final blocks = <int>[];
      for (final entry in _events.entries) {
        final group = entry.value;
        for (final value in group) {
          if ((center - value).abs() <= 80000) {
            matches.add(value);
            blocks.add(entry.key);
            break;
          }
        }
      }
      if (matches.length >= 2 &&
          blocks.reduce(math.max) - blocks.reduce(math.min) >= 4) {
        clusters.add(matches..sort());
      }
    }
    if (clusters.isEmpty) return null;
    clusters.sort((a, b) => b.length.compareTo(a.length));
    final best = clusters.first;
    if (best.length < 4) return null;
    final middle = (best[best.length ~/ 2] + best[(best.length - 1) ~/ 2]) ~/ 2;
    for (final other in clusters.skip(1)) {
      if ((other[other.length ~/ 2] - middle).abs() > 170000 &&
          other.length * 2 >= best.length) {
        return null;
      }
    }
    return middle;
  }

  // Generalized cross-correlation with phase transform. Pack two real
  // signals in one complex FFT. Zero padding prevents circular wraparound.
  static List<int> _peaks(List<int> a, List<int> b, int base, int count) {
    final x = Float64List(_n), y = Float64List(_n);
    var activeA = 0, activeB = 0;
    for (int i = 0; i < count; i++) {
      final u = a[base + i], v = b[base + i];
      if (u.abs() > 32) activeA++;
      if (v.abs() > 32) activeB++;
      x[i ~/ 4] += u;
      y[i ~/ 4] += v;
    }
    if (activeA < 8000 || activeB < 8000) return [];
    _fft(x, y);
    for (var i = 1; i < _n ~/ 2; i++) {
      final j = _n - i;
      final ar = x[i] + x[j],
          ai = y[i] - y[j],
          br = y[i] + y[j],
          bi = x[j] - x[i];
      final r = ar * br + ai * bi, s = ai * br - ar * bi;
      final norm = math.sqrt(r * r + s * s);
      x[i] = x[j] = norm > 1 ? r / norm : 0;
      y[i] = norm > 1 ? -s / norm : 0;
      y[j] = -y[i];
    }
    x[0] = y[0] = x[_n ~/ 2] = y[_n ~/ 2] = 0;
    _fft(x, y);
    double sum = 0;
    for (int i = -_radius; i <= _radius; i++) {
      final v = x[i & (_n - 1)];
      sum += v * v;
    }
    final threshold = math.sqrt(sum / (2 * _radius + 1)) * 12;
    var max = threshold, pos = 0;
    for (int i = -_radius; i <= _radius; i++) {
      final v = x[i & (_n - 1)];
      if (v.abs() > max) {
        max = v.abs();
        pos = i;
      }
    }
    return x[pos & (_n - 1)] > threshold ? [pos] : [];
  }

  static void _fft(Float64List x, Float64List y) {
    for (int i = 1, j = 0; i < _n; i++) {
      int bit = _n >> 1;
      while (j & bit != 0) {
        j ^= bit;
        bit >>= 1;
      }
      j ^= bit;
      if (i < j) {
        final a = x[i], b = y[i];
        x[i] = x[j];
        y[i] = y[j];
        x[j] = a;
        y[j] = b;
      }
    }
    for (int half = 1; half < _n; half *= 2) {
      final step = math.pi / half, cr = math.cos(step), ci = -math.sin(step);
      for (int base = 0; base < _n; base += half * 2) {
        double wr = 1, wi = 0;
        for (int i = base; i < base + half; i++) {
          final j = i + half;
          final r = wr * x[j] - wi * y[j], s = wr * y[j] + wi * x[j];
          x[j] = x[i] - r;
          y[j] = y[i] - s;
          x[i] += r;
          y[i] += s;
          final t = wr * cr - wi * ci;
          wi = wr * ci + wi * cr;
          wr = t;
        }
      }
    }
  }
}
