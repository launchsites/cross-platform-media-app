import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/present_code.dart';
import 'package:studio_app/workspace_controller.dart';

void main() {
  test('ordinary builds have no code', () {
    expect(const PresentAccess().enabled, isFalse);
  });

  testWidgets(
    'five letters, no navigation bypass, retry and physical keyboard',
    (tester) async {
      var accepted = 0;
      await tester.pumpWidget(
        CupertinoApp(
          home: PresentCode(
            accept: (code) {
              if (code != 'pearl') return false;
              accepted++;
              return true;
            },
          ),
        ),
      );
      final field = find.byType(CupertinoTextField);
      await tester.pump();
      await tester.binding.handlePopRoute();
      await tester.pump();
      expect(field, findsOneWidget);
      await tester.enterText(field, '1234');
      expect(accepted, 0);
      await tester.enterText(field, 'wrong');
      await tester.pump();
      expect(find.text('Try again'), findsOneWidget);
      expect(
        tester.widget<CupertinoTextField>(field).controller!.text,
        isEmpty,
      );
      await tester.enterText(field, 'Pear');
      expect(accepted, 0);
      await tester.enterText(field, 'Pearl');
      expect(accepted, 1);
    },
  );
}
