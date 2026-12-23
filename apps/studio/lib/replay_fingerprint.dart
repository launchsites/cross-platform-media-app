import 'dart:math' as math;
import 'dart:typed_data';

/// A 20 ms frame described by energy in eight bands of a short Haar filter
/// bank. Relative changes survive different volumes and need no game assets.
class _Sound {
  _Sound(List<int> pcm) : n = pcm.length ~/ 160 {
    final x = Float64List(8);
    final tmp = Float64List(8);
    for (var frame = 0; frame < n; frame++) {
      final base = frame * 8;
      for (var i = frame * 160; i < (frame + 1) * 160; i += 8) {
        for (var j = 0; j < 8; j++) {
          x[j] = pcm[i + j].toDouble();
        }
        for (var step = 1; step < 8; step *= 2) {
          for (var k = 0; k < 8; k += 2 * step) {
            for (var j = k; j < k + step; j++) {
              tmp[j] = x[j] + x[j + step];
              tmp[j + step] = x[j] - x[j + step];
            }
          }
          x.setAll(0, tmp);
        }
        for (var j = 0; j < 8; j++) {
          data[base + j] += x[j] * x[j];
        }
      }
      for (var j = 0; j < 8; j++) {
        data[base + j] = math.log(1e5 + data[base + j]);
      }
    }
  }

  final int n;
  late final data = Float64List(n * 8);

  // Two sets of partially independent keys across a short sequence of events.
  // Require multiple changes so that silence and sustained tones cannot vote.
  int? key(int t, int seed) {
    final short = seed >= 4;
    var hash = seed, changes = 0;
    for (var k = 0; k < 18; k++) {
      final band = (k * 5 + seed * 3) % 8;
      final i = (t + ((k * 7 + seed * 3) % (short ? 11 : 26))) * 8 + band;
      final d =
          data[i] -
          data[i + (short ? 2 + (k + seed) % 4 : 3 + (k * 3 + seed) % 9) * 8];
      if (d.abs() > .55) changes++;
      hash = (hash << 1) | (d > 0 ? 1 : 0);
    }
    return changes >= 5 ? hash : null;
  }

  // Verify matches with the full spectrotemporal pattern. A single loud
  // transient cannot count as independent evidence for the whole recording.
  double similarity(int a, _Sound other, int b, bool short) {
    double aa = 0, bb = 0, ab = 0;
    for (var k = 0; k < (short ? 12 : 34) * 8; k++) {
      final i = a * 8 + k, j = b * 8 + k;
      final u = (data[i] - data[i + 32]).clamp(-3.0, 3.0);
      final v = (other.data[j] - other.data[j + 32]).clamp(-3.0, 3.0);
      aa += u * u;
      bb += v * v;
      ab += u * v;
    }
    return aa < 30 || bb < 30 ? 0 : ab / math.sqrt(aa * bb);
  }
}

class ReplayFingerprint {
  static const _step = 20000;
  final _votes = <int, Map<int, double>>{};
  List<int>? _last;
  late _Sound _reference;
  final _index = <int, List<int>>{};

  void add(
    List<int> reference,
    int referenceStartUs,
    List<int> candidate,
    int candidateStartUs,
  ) {
    if (!identical(reference, _last)) {
      _last = reference;
      _reference = _Sound(reference);
      _index.clear();
      for (var i = 0; i + 38 <= _reference.n; i++) {
        for (var seed = 0; seed < 8; seed++) {
          final h = _reference.key(i, seed);
          if (h == null) continue;
          final hits = _index[h] ??= [];
          if (hits.length < 33) hits.add(i);
        }
      }
    }
    final other = _Sound(candidate);
    for (var j = 0; j + 38 <= other.n; j++) {
      for (var seed = 0; seed < 8; seed++) {
        final hits = _index[other.key(j, seed)];
        if (hits == null || hits.length > 32) continue;
        for (final i in hits) {
          final instant = referenceStartUs + i * _step;
          final delta = instant - candidateStartUs - j * _step;
          if (delta.abs() > 60000000) continue;
          final score = _reference.similarity(i, other, j, seed >= 4);
          if (score < (seed >= 4 ? 0.83 : 0.68)) continue;
          final bin = (delta / _step).round();
          final votes = _votes[bin] ??= {};
          final block = instant ~/ 400000;
          if (score > (votes[block] ?? 0)) votes[block] = score;
        }
      }
    }
  }

  int? correctionUs() {
    final ranked = <({int bin, int count, int span})>[];
    for (final bin in _votes.keys) {
      final blocks = <int>{
        for (var i = bin - 1; i <= bin + 1; i++) ...?_votes[i]?.keys,
      };
      if (blocks.isEmpty) continue;
      ranked.add((
        bin: bin,
        count: blocks.length,
        span: blocks.reduce(math.max) - blocks.reduce(math.min),
      ));
    }
    ranked.sort((a, b) => b.count.compareTo(a.count));
    if (ranked.isEmpty) return null;
    final best = ranked.first;
    if (best.count < 6 || best.span < 25) return null;
    if (ranked.any(
      (r) => (r.bin - best.bin).abs() > 3 && r.count * 2 >= best.count,
    )) {
      return null;
    }
    final offsets = <int>[
      for (var i = best.bin - 1; i <= best.bin + 1; i++)
        for (var j = 0; j < (_votes[i]?.length ?? 0); j++) i,
    ];
    return offsets[offsets.length ~/ 2] * _step;
  }
}
