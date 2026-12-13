import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:studio_app/overlay_page.dart';
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_core/studio_core.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';
import 'package:studio_windows/studio_windows.dart';

void main() {
  late Directory root;
  late StudioDatabase database;
  late WorkspaceController model;
  late _OverlayEngine engine;
  setUp(() {
    root = Directory.systemTemp.createTempSync('studio-overlay-ui-');
    database = StudioDatabase.open('${root.path}/metadata.sqlite');
    engine = _OverlayEngine(root.path);
    model = WorkspaceController()
      ..database = database
      ..recorder = RecordingController(engine)
      ..loading = false;
  });
  tearDown(() {
    database.close();
    model.dispose();
    root.deleteSync(recursive: true);
  });
  Future<void> mount(
    WidgetTester tester, {
    Size size = const Size(1100, 1000),
    double scale = 1,
  }) async {
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(splashFactory: NoSplash.splashFactory),
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: TextScaler.linear(scale)),
          child: child!,
        ),
        home: OverlayPage(model: model),
      ),
    );
    await tester.pumpAndSettle();
  }

  Map<String, Object?> layer(String id) => {
    'id': id,
    'kind': 'text',
    'content': 'Label $id',
    'x': .03,
    'y': .03,
    'width': .35,
    'height': .18,
    'includeInRecording': false,
  };

  testWidgets(
    'text layer applies through actual controller persistence with clean default',
    (tester) async {
      await mount(tester);
      expect(
        find.text('No overlays yet. Add one when you are ready.'),
        findsOneWidget,
      );
      await tester.tap(find.text('Add layer'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Stream label');
      await tester.tap(find.text('Apply layer'));
      await tester.pumpAndSettle();
      expect(model.overlayLayers, hasLength(1));
      expect(model.overlayLayers.single['includeInRecording'], isFalse);
      expect(model.overlayLayers.single['content'], 'Stream label');
      expect(engine.applied.single.single['content'], 'Stream label');
      expect(find.text('Stream only'), findsOneWidget);
      expect(find.text('1 of 8 layers · bottom to top'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'ordering and removal use native acknowledgement before saving the list',
    (tester) async {
      database.writeSetting('overlayLayers', [layer('first'), layer('second')]);
      await mount(tester);
      await tester.tap(find.widgetWithText(TextButton, 'Move higher').first);
      await tester.pumpAndSettle();
      expect(model.overlayLayers.map((l) => l['id']), ['second', 'first']);
      expect(engine.applied.last.map((l) => l['id']), ['second', 'first']);
      engine.failApply = true;
      await tester.tap(find.widgetWithText(TextButton, 'Remove').first);
      await tester.pumpAndSettle();
      expect(model.overlayLayers, hasLength(2));
      expect(
        find.text(
          'The overlay could not be applied. Existing layers are kept.',
        ),
        findsOneWidget,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'chat layer chooses a connected service and explains account and foreground needs',
    (tester) async {
      await mount(tester);
      await tester.tap(find.text('Add layer'));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(DropdownButtonFormField<String>).first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Live chat').last);
      await tester.pumpAndSettle();
      expect(
        find.textContaining('allow the requested chat or counter access'),
        findsOneWidget,
      );
      expect(
        find.textContaining('Live updates need the app to stay open'),
        findsOneWidget,
      );
      await tester.tap(find.text('Apply layer'));
      await tester.pumpAndSettle();
      expect(model.overlayLayers.single['kind'], 'chat');
      expect(model.overlayLayers.single['servicePlatform'], 'youtube');
      expect(model.overlayLayers.single['includeInRecording'], isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'eight layer limit and touch layout remain usable at 200 percent text',
    (tester) async {
      database.writeSetting('overlayLayers', [
        for (var i = 0; i < 8; i++) layer('layer$i'),
      ]);
      await mount(tester, size: const Size(390, 844), scale: 2);
      await tester.scrollUntilVisible(find.text('Add layer'), 500);
      final button = tester.widget<FilledButton>(
        find.widgetWithText(FilledButton, 'Add layer'),
      );
      expect(button.onPressed, isNull);
      expect(tester.takeException(), isNull);
    },
  );
}

/// Test-only native acknowledgement boundary. Real Windows protocol/native view
/// behavior is verified separately; widget tests never claim GPU compatibility.
class _OverlayEngine extends WindowsRecordingEngine {
  final applied = <List<Map<String, Object?>>>[];
  bool failApply = false;
  _OverlayEngine(String root)
    : super(
        ManagedObs(
          rootDirectory: '$root/engine',
          launcherScript: '$root/windows-engine.ps1',
        ),
      );
  @override
  Future<void> setOverlayLayers(List<Map<String, Object?>> layers) async {
    if (failApply) {
      throw StateError(
        'The overlay could not be applied. Existing layers are kept.',
      );
    }
    applied.add([for (final layer in layers) Map<String, Object?>.from(layer)]);
  }
}
