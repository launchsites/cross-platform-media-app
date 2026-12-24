import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:studio_app/windows_source_picker.dart';
import 'package:studio_core/studio_core.dart';

const display = CaptureSource(
  id: 'display:1',
  name: 'Main monitor',
  kind: SourceKind.display,
);
const game = CaptureSource(
  id: 'game:Fortnite:UnrealWindow:FortniteClient-Win64-Shipping.exe',
  name: '[FortniteClient-Win64-Shipping.exe] Fortnite',
  kind: SourceKind.game,
);
const browser = CaptureSource(
  id: 'game:Fortnite:Chrome_WidgetWin_1:chrome.exe',
  name: '[chrome.exe] Fortnite',
  kind: SourceKind.game,
);
const window = CaptureSource(
  id: 'window:Notes:Notepad:Notepad.exe',
  name: 'Notes',
  kind: SourceKind.window,
);

void main() {
  Future<void> open(
    WidgetTester tester,
    List<CaptureSource> sources, {
    void Function(CaptureSource?)? selected,
    VoidCallback? refresh,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                final result = await showDialog<CaptureSource>(
                  context: context,
                  builder: (dialog) => WindowsSourcePicker(
                    sources: sources,
                    onRefresh: () {
                      refresh?.call();
                      Navigator.pop(dialog);
                    },
                  ),
                );
                selected?.call(result);
              },
              child: const Text('Open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'shows screen and genuine game first and returns the original OBS choice',
    (tester) async {
      CaptureSource? value;
      await open(tester, [
        browser,
        window,
        game,
        display,
      ], selected: (s) => value = s);
      expect(find.text('Whole screen'), findsOneWidget);
      expect(find.text('Fortnite'), findsOneWidget);
      expect(find.text(browser.name), findsNothing);
      expect(find.text(window.name), findsNothing);
      await tester.tap(find.text('Fortnite'));
      await tester.pumpAndSettle();
      expect(value, same(game));
    },
  );
  testWidgets('multiple displays stay distinct and windows remain accessible', (
    tester,
  ) async {
    const second = CaptureSource(
      id: 'display:2',
      name: 'TV',
      kind: SourceKind.display,
    );
    CaptureSource? value;
    await open(tester, [display, second, window], selected: (s) => value = s);
    expect(find.text(display.name), findsOneWidget);
    expect(find.text(second.name), findsOneWidget);
    await tester.tap(find.text('Other apps'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text(window.name));
    await tester.tap(find.text(window.name));
    await tester.pumpAndSettle();
    expect(value, same(window));
  });
  testWidgets(
    'empty list lets users refresh without switching to the desktop',
    (tester) async {
      var refreshed = false;
      await open(
        tester,
        [],
        refresh: () => refreshed = true,
        selected: (s) => expect(s, isNull),
      );
      expect(find.text('Whole screen'), findsNothing);
      await tester.tap(find.text('Refresh'));
      await tester.pumpAndSettle();
      expect(refreshed, isTrue);
    },
  );
}
