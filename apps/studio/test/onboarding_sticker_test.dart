import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:lottie/lottie.dart';
import 'package:studio_app/onboarding.dart';

void main() {
  for (final name in [
    'gallery',
    'schedule',
    'private',
    'streaming',
    'saved_messages',
  ]) {
    testWidgets('$name plays and respects Reduce Motion', (tester) async {
      Widget build(bool reduced) => MediaQuery(
        data: MediaQueryData(disableAnimations: reduced),
        child: Center(child: OnboardingSticker(name: name, size: 240)),
      );
      await tester.pumpWidget(build(false));
      for (
        var i = 0;
        i < 60 && find.byType(RawLottie).evaluate().isEmpty;
        i++
      ) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      double progress() =>
          tester.widget<RawLottie>(find.byType(RawLottie)).progress;
      final start = progress();
      await tester.pump(const Duration(milliseconds: 500));
      expect(progress(), greaterThan(start));
      await tester.pumpWidget(build(true));
      expect(find.byType(LottieBuilder), findsNothing);
      expect(find.byType(Image), findsOneWidget);
    });
  }
}
