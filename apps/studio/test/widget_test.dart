import 'dart:io';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/main.dart';
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_design_system/studio_design_system.dart';

Future<WorkspaceController> mountShell(
  WidgetTester tester, {
  Size size = const Size(1024, 768),
  double textScale = 1,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final support = (await tester.runAsync(
    () => Directory.systemTemp.createTemp('studio-widget-support-'),
  ))!;
  addTearDown(() => support.delete(recursive: true));
  final controller = WorkspaceController()
    ..support = support
    ..loading = false;
  addTearDown(controller.dispose);
  await tester.pumpWidget(
    MaterialApp(
      theme: StudioTokens.theme(Brightness.light),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(
          context,
        ).copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: WorkspaceShell(
        model: controller,
        appearance: ThemeMode.system,
        onAppearance: (_) {},
      ),
    ),
  );
  await tester.pumpAndSettle();
  return controller;
}

Future<void> navigate(WidgetTester tester, String destination) async {
  final rail = find.byType(NavigationRail);
  final navigation = rail.evaluate().isNotEmpty
      ? rail
      : find.byType(NavigationBar);
  await tester.tap(
    find.descendant(of: navigation, matching: find.text(destination)),
  );
  await tester.pumpAndSettle();
}

void main() {
  testWidgets(
    'empty shell initializes its recording folder without runtime services',
    (tester) async {
      final controller = await mountShell(tester);
      expect(
        controller.recordingRoot.path,
        Directory(
          '${controller.support.path}${Platform.pathSeparator}recordings',
        ).path,
      );
      expect(controller.database, isNull);
      expect(controller.recorder, isNull);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'four destinations expose real empty states without sample footage',
    (tester) async {
      await mountShell(tester);
      expect(find.byType(NavigationRail), findsOneWidget);
      for (final name in ['Studio', 'Library', 'Transfers', 'Settings']) {
        expect(
          find.descendant(
            of: find.byType(NavigationRail),
            matching: find.text(name),
          ),
          findsOneWidget,
        );
      }
      await navigate(tester, 'Library');
      expect(find.text('A home for your footage'), findsOneWidget);
      expect(
        find.textContaining('Original recordings stay on your device'),
        findsOneWidget,
      );
      expect(find.byType(Checkbox), findsNothing);
      await navigate(tester, 'Transfers');
      expect(find.text('Nothing waiting to share'), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);
      await navigate(tester, 'Settings');
      expect(find.text('Make it yours'), findsOneWidget);
      expect(
        find.text('No sharing destination selected. Recordings are local.'),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('disconnected equipment never enables recording', (tester) async {
    final controller = await mountShell(tester);
    expect(controller.recording, isFalse);
    expect(find.text('Not connected'), findsOneWidget);
    expect(find.text('Choose what you want to record'), findsOneWidget);
    expect(
      find.text('Your recording stays on this device. Sharing is off.'),
      findsOneWidget,
    );
    final record = tester.widget<FilledButton>(
      find.widgetWithText(FilledButton, 'Record'),
    );
    expect(record.onPressed, isNull);
    expect(find.text('Stop recording'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('automatic sharing cannot be enabled without a destination', (
    tester,
  ) async {
    await mountShell(tester);
    await navigate(tester, 'Settings');
    final sharing = tester.widget<SwitchListTile>(
      find.widgetWithText(
        SwitchListTile,
        'Automatically share completed footage',
      ),
    );
    expect(sharing.value, isFalse);
    expect(sharing.onChanged, isNull);
  });

  for (final size in [const Size(1024, 768), const Size(390, 844)]) {
    testWidgets(
      'navigation and empty states fit ${size.width.toInt()}px at 200% text',
      (tester) async {
        await mountShell(tester, size: size, textScale: 2);
        expect(tester.takeException(), isNull);
        for (final destination in [
          'Library',
          'Transfers',
          'Settings',
          'Studio',
        ]) {
          await navigate(tester, destination);
          expect(
            tester.takeException(),
            isNull,
            reason: '$destination at $size',
          );
        }
        expect(find.byType(NavigationBar), findsOneWidget);
      },
    );
  }
}
