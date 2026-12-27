import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:studio_app/voice_engine.dart';
import 'package:studio_app/voice_meter.dart';

class _Input implements VoiceLevels {
  int peak = 0;
  int polls = 0;
  @override
  int takePeak() {
    polls++;
    return peak;
  }
}

void main() {
  testWidgets('meter follows PCM, falls quiet and stops polling off screen', (
    tester,
  ) async {
    final input = _Input();
    Widget screen(bool visible) => MaterialApp(
      home: Scaffold(
        body: TickerMode(enabled: visible, child: VoiceMeter(input)),
      ),
    );
    await tester.pumpWidget(screen(true));
    expect(find.bySemanticsLabel('Discord audio quiet'), findsOneWidget);
    const poll = Duration(milliseconds: 80);
    input.peak = 32768;
    await tester.pump(poll);
    input.peak = 0;
    await tester.pump(poll);
    expect(find.bySemanticsLabel('Discord audio detected'), findsOneWidget);
    final bars = find.descendant(
      of: find.byType(VoiceMeter),
      matching: find.byType(AnimatedContainer),
    );
    expect(bars, findsNWidgets(5));
    expect(tester.getSize(bars.last).height, 23);
    await tester.pump(const Duration(milliseconds: 480));
    expect(find.bySemanticsLabel('Discord audio quiet'), findsOneWidget);
    await tester.pumpWidget(screen(false));
    final count = input.polls;
    await tester.pump(poll);
    expect(input.polls, count);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(poll);
    expect(input.polls, count);
  });
}
