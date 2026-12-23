import 'dart:math';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/replay_fingerprint.dart';

void main() {
  Int16List game(int seed) {
    final random = Random(seed);
    final out = Int16List(8000 * 60);
    for (int i = 0; i < out.length; i += 400) {
      final f = 100 + random.nextInt(2400), a = 500 + random.nextInt(9000);
      for (int j = 0; j < 400; j++) {
        out[i + j] =
            (a * sin(j * f * pi / 4000)).round() + random.nextInt(600) - 300;
      }
    }
    return out;
  }

  final local = game(123);
  test(
    '10 percent shared audio, independent background and a non-frame offset',
    () {
      final replay = game(48);
      for (final sec in [4, 21, 44]) {
        for (int i = sec * 8000; i < (sec + 2) * 8000; i++) {
          replay[i + 381] = (local[i] * .79 + replay[i + 381] * .12).round();
        }
      }
      for (final delay in [48900000, -57000000]) {
        final match = ReplayFingerprint()..add(local, delay, replay, 0);
        expect(match.correctionUs(), closeTo(delay - 47625, 22000));
      }
    },
  );
  test('repeated short effects align by their uneven spacing', () {
    final a = game(6), b = game(9);
    for (final sec in [
      1,
      4,
      9,
      13,
      21,
      23,
      26,
      32,
      39,
      42,
      44,
      50,
      54,
      56,
      58,
    ]) {
      final start = sec * 8000;
      for (int k = 0; k < 3200; k++) {
        a[start + k] = local[k];
        b[start + k + 83] = (local[k] * .8 + b[start + k + 83] * .08).round();
      }
    }
    final matcher = ReplayFingerprint()..add(a, 30000000, b, 0);
    expect(matcher.correctionUs(), closeTo(29989625, 21000));
  });
  test('unrelated games and silence leave the clock alone', () {
    final empty = Int16List(local.length);
    final matcher = ReplayFingerprint()
      ..add(local, 0, game(799), 0)
      ..add(empty, 0, empty, 0);
    expect(matcher.correctionUs(), isNull);
  });
  test('one common effect cannot set the time, even across repeated scans', () {
    final replay = game(71)..setRange(40000, 52000, local, 40000);
    final matcher = ReplayFingerprint();
    for (var i = 0; i < 4; i++) {
      matcher.add(local, 0, replay, 0);
    }
    expect(matcher.correctionUs(), isNull);
  });
  test('two equally strong offsets and out of range evidence are rejected', () {
    final matcher = ReplayFingerprint()
      ..add(local, 5000000, local, 0)
      ..add(local, 9000000, local, 0);
    expect(matcher.correctionUs(), isNull);
    expect(
      (ReplayFingerprint()..add(local, 61000000, local, 0)).correctionUs(),
      isNull,
    );
  });
}
