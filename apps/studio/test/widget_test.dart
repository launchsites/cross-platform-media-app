import 'dart:io';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/editing_progress.dart';
import 'package:studio_app/main.dart';
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_core/studio_core.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_design_system/studio_design_system.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';

Future<_ShellTestController> _mountShell(
  WidgetTester tester, {
  Size size = const Size(1024, 768),
  double textScale = 1,
  TargetPlatform? platform,
  bool storePreferences = false,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final support = (await tester.runAsync(
    () => Directory.systemTemp.createTemp('studio-widget-support-'),
  ))!;
  addTearDown(() => support.delete(recursive: true));
  final controller = _ShellTestController()
    ..support = support
    ..loading = false;
  if (storePreferences) {
    final database = StudioDatabase.open(':memory:');
    database.writeSetting('onboardingComplete', true);
    controller.database = database;
    addTearDown(database.close);
  }
  addTearDown(controller.dispose);
  await tester.pumpWidget(
    MaterialApp(
      theme: StudioTokens.theme(Brightness.light).copyWith(platform: platform),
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

class _ShellTestController extends WorkspaceController {
  EditingProgress? _progress;
  bool _offline = false;
  bool? _signal;

  @override
  bool? get ipadVideoSignalReady => _signal;

  @override
  bool get canRecord => _signal == false ? false : super.canRecord;

  void showCaptureSignal(bool ready) {
    recorder ??= RecordingController(UnsupportedRecordingEngine())
      ..source = const CaptureSource(
        id: 'test-card',
        name: 'Test capture card',
        kind: SourceKind.captureCard,
      )
      ..phase = CapturePhase.ready;
    _signal = ready;
    notifyListeners();
  }

  @override
  Future<void> start() async {
    recorder!.phase = CapturePhase.recording;
    recorder!.state = const EngineSnapshot(
      recording: true,
      duration: Duration(seconds: 12),
    );
    notice = 'Recording on this device. Automatic sharing is off.';
    notifyListeners();
  }

  @override
  Future<void> stop() async {
    recorder!.phase = CapturePhase.ready;
    recorder!.state = const EngineSnapshot();
    notice = null;
    notifyListeners();
  }

  @override
  EditingProgress? get editingProgress => _progress;

  @override
  bool get editingCanContinueOffline => _offline;

  void showEditingProgress(EditingProgress progress, {bool offline = false}) {
    _progress = progress;
    exportPhase = progress.status;
    _offline = offline;
    notifyListeners();
  }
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
    'iPad record action stays in place and hides setup controls when active',
    (tester) async {
      final controller = await _mountShell(
        tester,
        size: const Size(768, 1024),
        platform: TargetPlatform.iOS,
      );
      expect(
        find.text('Plug the capture card into your iPad.'),
        findsOneWidget,
      );
      final action = find.byKey(const ValueKey('ipad-record-action'));
      expect(tester.widget<FilledButton>(action).onPressed, isNull);

      controller.showCaptureSignal(false);
      await tester.pump();
      expect(find.textContaining('HDMI IN'), findsOneWidget);
      expect(tester.widget<FilledButton>(action).onPressed, isNull);

      controller.showCaptureSignal(true);
      await tester.pumpAndSettle();
      expect(find.text('Video connected'), findsOneWidget);
      expect(find.text('Check picture'), findsOneWidget);
      expect(find.text('Quality'), findsOneWidget);
      expect(find.text('Auto-upload'), findsOneWidget);
      expect(find.text('Mic off'), findsNothing);
      final startRect = tester.getRect(action);
      await tester.tap(action);
      await tester.pumpAndSettle();
      expect(find.text('Stop recording'), findsOneWidget);
      expect(find.textContaining('Recording ·'), findsOneWidget);
      expect(tester.getRect(action), startRect);
      expect(
        find.text('Recording on this device. Automatic sharing is off.'),
        findsNothing,
      );
      expect(find.text('Quality'), findsNothing);
      expect(find.text('Auto-upload'), findsNothing);

      controller.showCaptureSignal(false);
      await tester.pump();
      expect(find.text('Video signal lost'), findsOneWidget);
      expect(find.textContaining('Elapsed ·'), findsOneWidget);
      expect(find.text('Stop recording'), findsOneWidget);
      await tester.tap(action);
      await tester.pumpAndSettle();
      expect(find.text('Start recording'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('iPad recording controls stay reachable with large text', (
    tester,
  ) async {
    final controller = await _mountShell(
      tester,
      size: const Size(390, 844),
      textScale: 2,
      platform: TargetPlatform.iOS,
    );
    controller.showCaptureSignal(true);
    await tester.pumpAndSettle();
    final action = find.byKey(const ValueKey('ipad-record-action'));
    final startRect = tester.getRect(action);
    await tester.tap(action);
    await tester.pumpAndSettle();
    expect(tester.getRect(action), startRect);
    expect(find.text('Stop recording'), findsOneWidget);
    controller
      ..busy = true
      ..error = 'Check your capture card.';
    controller.showCaptureSignal(true);
    await tester.pump();
    expect(tester.widget<FilledButton>(action).onPressed, isNull);
    expect(tester.getRect(action), startRect);
    expect(find.text('Check your capture card.'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('ipad-studio-navigation')),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'iPad navigation retains Transfers and a persistent seasonal switch at large text',
    (tester) async {
      final controller = await _mountShell(
        tester,
        size: const Size(768, 1024),
        textScale: 2,
        platform: TargetPlatform.iOS,
        storePreferences: true,
      );
      final nav = find.byKey(const ValueKey('ipad-studio-navigation'));
      expect(nav, findsOneWidget);
      expect(find.byType(NavigationRail), findsNothing);
      Finder tab(String label) =>
          find.descendant(of: nav, matching: find.text(label));
      for (final label in ['Record', 'Gallery', 'Settings']) {
        expect(tab(label), findsOneWidget);
      }
      await tester.tap(tab('Gallery'));
      await tester.pumpAndSettle();
      expect(find.text('A home for your footage'), findsOneWidget);
      await tester.tap(find.widgetWithText(TextButton, 'Transfers'));
      await tester.pumpAndSettle();
      expect(find.text('Nothing waiting to share'), findsOneWidget);
      expect(tab('Transfers'), findsNothing);

      await tester.tap(tab('Settings'));
      await tester.pumpAndSettle();
      final seasonal = find.widgetWithText(SwitchListTile, 'December accents');
      expect(tester.widget<SwitchListTile>(seasonal).value, isTrue);
      await tester.tap(seasonal);
      await tester.pumpAndSettle();
      expect(controller.database!.readSetting('decemberAccents'), isFalse);
      expect(find.byKey(const ValueKey('december-accent')), findsNothing);
      await tester.tap(tab('Record'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('ipad-record-action')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'capture permission stays on Record without hiding other errors',
    (tester) async {
      final controller = await _mountShell(
        tester,
        platform: TargetPlatform.iOS,
      );
      final nav = find.byKey(const ValueKey('ipad-studio-navigation'));
      Future<void> open(String label) async {
        await tester.tap(find.descendant(of: nav, matching: find.text(label)));
        await tester.pumpAndSettle();
      }

      const prompt = AppleRecordingEngine.capturePermissionPrompt;
      controller.error = prompt;
      await open('Record');
      expect(find.text(prompt), findsOneWidget);
      await open('Gallery');
      expect(find.text(prompt), findsNothing);
      await tester.tap(find.widgetWithText(TextButton, 'Transfers'));
      await tester.pumpAndSettle();
      expect(find.text(prompt), findsNothing);
      await open('Record');
      expect(find.text(prompt), findsOneWidget);
      controller.error = 'Unable to save the recording';
      await open('Gallery');
      expect(find.text('Unable to save the recording'), findsOneWidget);
    },
  );

  testWidgets('editing shows measured progress and plain verification status', (
    tester,
  ) async {
    final controller = await _mountShell(
      tester,
      size: const Size(390, 844),
      textScale: 2,
    );
    controller.showEditingProgress((
      status: 'Downloading footage · 76.06%',
      fraction: .7606,
    ));
    await tester.pump();
    expect(find.text('Downloading footage · 76.06%'), findsOneWidget);
    expect(
      find.text('Keep Studio open until your editing files are ready.'),
      findsOneWidget,
    );
    final bar = tester.widget<LinearProgressIndicator>(
      find.byType(LinearProgressIndicator),
    );
    expect(bar.value, .7606);

    controller.showEditingProgress((
      status: 'Checking editing files',
      fraction: null,
    ), offline: true);
    await tester.pump();
    expect(find.text('Checking editing files'), findsOneWidget);
    expect(find.textContaining('You can go offline now.'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsNothing);
    expect(find.text('Cancel export'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'empty shell initializes its recording folder without runtime services',
    (tester) async {
      final controller = await _mountShell(tester);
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
      await _mountShell(tester);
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
    final controller = await _mountShell(tester);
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
    await _mountShell(tester);
    await navigate(tester, 'Settings');
    final tile = find.widgetWithText(
      SwitchListTile,
      'Automatically share completed footage',
    );
    await tester.scrollUntilVisible(
      tile,
      150,
      scrollable: find
          .descendant(
            of: find.byKey(const ValueKey('workspace-settings')),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    final sharing = tester.widget<SwitchListTile>(tile);
    expect(sharing.value, isFalse);
    expect(sharing.onChanged, isNull);
  });

  for (final size in [const Size(1024, 768), const Size(390, 844)]) {
    testWidgets(
      'navigation and empty states fit ${size.width.toInt()}px at 200% text',
      (tester) async {
        await _mountShell(tester, size: size, textScale: 2);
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
