import 'dart:math';
import 'dart:typed_data';
import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/replay_phase.dart';

void main() {
  Int16List noise(int seed) {
    final random = Random(seed);
    return Int16List.fromList(
      List.generate(480000, (_) => random.nextInt(10000) - 5000),
    );
  }

  final original = noise(344);
  final delayed = noise(56);
  for (var i = 0; i < original.length - 12500; i++) {
    delayed[i + 12500] = (delayed[i + 12500] * .8 + original[i] * .3).round();
  }
  test(
    'recovers a weak common signal and preserves the sign in either direction',
    () {
      final forward = ReplayPhase()..add(original, 0, delayed, 0);
      final reverse = ReplayPhase()..add(delayed, 0, original, 0);
      expect(forward.correctionUs(), -1562500);
      expect(reverse.correctionUs(), 1562500);
    },
  );
  test('silence and independent recordings have no adjustment', () {
    final phase = ReplayPhase()
      ..add(original, 0, noise(238), 0)
      ..add(original, 60000000, Int16List(480000), 60000000);
    expect(phase.correctionUs(), isNull);
  });
  test('repeated windows cannot vote twice or override a competing match', () {
    final phase = ReplayPhase();
    for (int i = 0; i < 6; i++) {
      phase.add(original.sublist(0, 160000), 0, delayed, 0);
    }
    expect(phase.correctionUs(), isNull);
    phase.add(original, 60000000, delayed, 60000000);
    phase.add(delayed, 120000000, original, 120000000);
    expect(phase.correctionUs(), isNull);
  });
}
