import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:studio_app/connections_page.dart';
import 'package:studio_telegram/studio_telegram.dart';

void main() {
  const blocked = TelegramDestination(
    chatId: -1,
    title: 'Read only',
    canPost: false,
  );
  const allowed = TelegramDestination(
    chatId: -2,
    title:
        'Our very long private channel name for game sessions and favourite clips',
    canPost: true,
  );
  Future<void> open(
    WidgetTester tester,
    List<TelegramDestination> options,
    ValueChanged<TelegramDestination?> onDone,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                onDone(
                  await showDialog<TelegramDestination>(
                    context: context,
                    builder: (_) => PrivateChannelPicker(destinations: options),
                  ),
                );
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
    'Channel picker explains when no private channel allows posting',
    (tester) async {
      TelegramDestination? result = blocked;
      await open(tester, [blocked], (v) => result = v);
      expect(find.text('No channels available'), findsOneWidget);
      expect(find.text(blocked.title), findsNothing);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(result, isNull);
    },
  );
  testWidgets('Long channel names stay selectable in a narrow window', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(360, 740);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    TelegramDestination? result;
    await open(tester, [blocked, allowed], (v) => result = v);
    expect(find.text(blocked.title), findsNothing);
    await tester.tap(find.text(allowed.title));
    await tester.pumpAndSettle();
    expect(result, same(allowed));
    expect(tester.takeException(), isNull);
  });
}
