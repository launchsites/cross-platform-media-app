import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:studio_app/capture_format_choice.dart';
import 'package:studio_app/main.dart';
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_core/studio_core.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_design_system/studio_design_system.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';

const _fullHd60 = CaptureFormat(
  index: 0,
  width: 1920,
  height: 1080,
  frameRates: [30, 60],
);
const _fullHd30 = CaptureFormat(
  index: 1,
  width: 1920,
  height: 1080,
  frameRates: [30],
);
const _fullHdNtsc = CaptureFormat(
  index: 2,
  width: 1920,
  height: 1080,
  frameRates: [60000 / 1001],
);
const _hd60 = CaptureFormat(
  index: 3,
  width: 1280,
  height: 720,
  frameRates: [60],
);
const _qhd = CaptureFormat(
  index: 4,
  width: 2560,
  height: 1440,
  frameRates: [60],
);

CaptureSource _captureCard(List<CaptureFormat> formats) => CaptureSource(
  id: 'test-hdmi',
  name: 'Test HDMI Input',
  kind: SourceKind.captureCard,
  formats: formats,
);

void main() {
  test('chooses full HD and its fastest available exact advertised rate', () {
    expect(
      preferredIpadCaptureFormat(
        _captureCard([_hd60, _fullHd30, _fullHdNtsc, _fullHd60]),
      ),
      (_fullHd60, 60.0),
    );
    expect(preferredIpadCaptureFormat(_captureCard([_fullHd30, _fullHdNtsc])), (
      _fullHdNtsc,
      60000 / 1001,
    ));
    expect(preferredIpadCaptureFormat(_captureCard([_fullHd30, _hd60])), (
      _fullHd30,
      30.0,
    ));
    expect(preferredIpadCaptureFormat(_captureCard([_qhd, _hd60])), (
      _hd60,
      60.0,
    ));
    expect(preferredIpadCaptureFormat(_captureCard([_qhd])), isNull);
  });

  test(
    'waits for a fresh signal after configuring another iPad format',
    () async {
      final database = StudioDatabase.open(':memory:');
      addTearDown(database.close);
      final engine = _IpadCaptureFixture()
        ..diagnostics = {
          'videoSignalReady': true,
          'audioEnabled': true,
          'audioSignalReady': true,
        };
      final source = _captureCard([_fullHd60, _fullHd30]);
      final model = WorkspaceController()
        ..database = database
        ..recorder = (RecordingController(engine)
          ..phase = CapturePhase.ready
          ..source = source);
      addTearDown(model.dispose);

      expect(model.ipadVideoSignalReady, isTrue);
      expect(model.canRecord, isTrue);
      final selecting = model.selectSource(
        source,
        selectedFormat: _fullHd30,
        rate: 30,
      );
      expect(model.ipadVideoSignalReady, isFalse);
      expect(model.canRecord, isFalse);

      engine.selection.complete();
      await selecting;
      expect(model.ipadVideoSignalReady, isFalse);
      expect(model.canRecord, isFalse);
      expect(model.captureStatus, 'Waiting for video signal');
      engine.diagnostics['videoSignalReady'] = true;
      engine.diagnostics['audioSignalReady'] = true;
      expect(model.canRecord, isTrue);
    },
  );

  testWidgets(
    'iPad Record setup chooses 1080p60 directly and Settings allows manual 30 fps',
    (tester) async {
      tester.view.physicalSize = const Size(1024, 910);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final database = StudioDatabase.open(':memory:');
      addTearDown(database.close);
      // The Windows host also builds the recording-folder row in Settings.
      final root = Directory.systemTemp.createTempSync('studio-setup-');
      addTearDown(() => root.deleteSync(recursive: true));
      final model = _SetupController()
        ..support = root
        ..loading = false
        ..database = database
        ..recorder = (RecordingController(UnsupportedRecordingEngine())
          ..phase = CapturePhase.ready);
      addTearDown(model.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: StudioTokens.theme(
            Brightness.light,
          ).copyWith(platform: TargetPlatform.iOS),
          home: WorkspaceShell(
            model: model,
            appearance: ThemeMode.light,
            onAppearance: (_) {},
          ),
        ),
      );
      Future<void> tap(Finder finder) async {
        await tester.ensureVisible(finder);
        await tester.tap(finder);
        await tester.pumpAndSettle();
      }

      expect(find.text('Welcome to Studio'), findsOneWidget);
      await tester.tap(find.text('Next'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      expect(find.text('Record your gameplay'), findsOneWidget);
      expect(find.text('Already plugged in'), findsNothing);
      for (var i = 0; i < 4; i++) {
        // The sticker loops, so wait for the page transition only.
        await tester.tap(find.text('Next'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 450));
        if (i == 2) {
          final copy = tester.widget<Text>(
            find.textContaining('Prepare for CapCut'),
          );
          expect(copy.style?.fontWeight, FontWeight.w300);
        }
      }
      await tap(find.text('Open Studio'));
      expect(find.text('Help me connect'), findsOneWidget);
      await tap(find.text('Set up capture card'));
      await tap(find.text('Allow camera and microphone'));
      expect(find.text('Choose capture format'), findsNothing);
      expect(model.fps, 60);
      expect(find.text('1920 × 1080 · 60 FPS'), findsOneWidget);
      await tap(find.text('Looks good'));

      await tap(find.text('Settings'));
      final settingsList = find
          .descendant(
            of: find.byKey(const ValueKey('workspace-settings')),
            matching: find.byType(Scrollable),
          )
          .first;
      final before = model.workspace;
      await tap(find.text('Preview onboarding'));
      expect(find.text('Welcome to Studio'), findsOneWidget);
      await tap(find.byTooltip('Close preview'));
      await tap(find.text('Preview onboarding'));
      await tester.tap(find.text('Next'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 450));
      for (var i = 0; i < 4; i++) {
        // The sticker loops, so wait for the page transition only.
        await tester.tap(find.text('Next'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 450));
      }
      await tap(find.text('Done'));
      expect(find.text('Preview onboarding'), findsOneWidget);
      expect(model.workspace, same(before));
      expect(model.onboardingRequired, isFalse);
      await tap(find.text('Uploads and sharing'));
      final wait = find.text('Wait until I stop recording');
      await tester.scrollUntilVisible(
        wait.hitTestable(),
        200,
        scrollable: settingsList,
      );
      await tester.tap(wait);
      await tester.pumpAndSettle();
      expect(model.waitUntilStopped, isTrue);
      await tap(find.byTooltip('Back to settings'));
      await tap(find.text('Recording'));
      final manual = find.text('Manual capture format');
      await tester.scrollUntilVisible(
        manual.hitTestable(),
        180,
        scrollable: settingsList,
      );
      await tap(manual);
      await tap(
        find.descendant(
          of: find.byType(SimpleDialog),
          matching: find.text('Test HDMI Input'),
        ),
      );
      expect(find.text('Choose capture format'), findsOneWidget);
      await tap(find.text('1920 × 1080 · 30 FPS'));
      expect(model.fps, 30);
      expect(tester.takeException(), isNull);
    },
  );
}

class _IpadCaptureFixture extends AppleRecordingEngine {
  final selection = Completer<void>();

  @override
  Stream<EngineEvent> get events => const Stream.empty();

  @override
  Future<void> selectSource(
    CaptureSource source, {
    CaptureFormat? format,
    double? fps,
  }) => selection.future;
}

class _SetupController extends WorkspaceController {
  @override
  Future<List<CaptureAudioInput>> audioInputs() async => [
    const CaptureAudioInput(id: 'usb', name: 'Test HDMI Input', external: true),
  ];
  @override
  Future<void> selectAudioInput(CaptureAudioInput input) async {
    audioNames['game'] = input.name;
  }

  @override
  Future<void> refreshSources() async {
    sources = [
      _captureCard([_fullHd60, _hd60]),
    ];
  }

  @override
  Future<void> selectSource(
    CaptureSource source, {
    CaptureFormat? selectedFormat,
    double? rate,
  }) async {
    recorder!.source = source;
    format = selectedFormat;
    fps = rate;
    notifyListeners();
  }
}
