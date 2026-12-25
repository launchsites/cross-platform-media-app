import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:studio_app/main.dart';
import 'package:studio_design_system/studio_design_system.dart';

void main() {
  testWidgets(
    'Gallery flows behind the dock and scrolls the last button clear',
    (tester) async {
      for (final height in [110.0, 180.0]) {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              extendBody: true,
              body: StudioBackdrop(
                safeBottom: false,
                child: GalleryViewport(
                  underNavigation: true,
                  slivers: [
                    SliverList.list(
                      children: [
                        const SizedBox(height: 1000),
                        TextButton(
                          onPressed: () {},
                          child: const Text('Download'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              bottomNavigationBar: SizedBox(height: height),
            ),
          ),
        );
        final scroll = find.byType(CustomScrollView);
        expect(
          tester.getBottomLeft(scroll).dy,
          tester.getBottomLeft(find.byType(Scaffold)).dy,
        );
        await tester.drag(scroll, const Offset(0, -1200));
        await tester.pumpAndSettle();
        expect(
          tester.getBottomLeft(find.byType(TextButton)).dy,
          closeTo(tester.getBottomLeft(scroll).dy - height, 0.1),
        );
      }
    },
  );
}
