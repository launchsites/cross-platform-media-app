import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:studio_app/highlight_shortcuts.dart';
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_core/studio_core.dart';
import 'package:studio_database/studio_database.dart';
import 'recording_lifecycle_test.dart' show LifecycleTestEngine;

void main() {
  final messenger =
      TestWidgetsFlutterBinding.ensureInitialized().defaultBinaryMessenger;
  const channel = MethodChannel('media_workspace/highlights');
  Future<void> mark(int epoch, int key) => messenger.handlePlatformMessage(
    channel.name,
    const StandardMethodCodec().encodeMethodCall(
      MethodCall('mark', [epoch, key]),
    ),
    null,
  );
  final events = <int>[];
  setUp(() {
    events.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'configure');
      events.add(call.arguments as int);
      return 15;
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  testWidgets('all four chords map to a duration and feedback clears', (
    tester,
  ) async {
    String? recording;
    final saved = <int>[];
    final keys = HighlightShortcuts(
      liveId: () => recording,
      save: (d) async => saved.add(d.inSeconds),
    );
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: HighlightHint(keys))),
    );
    expect(keys.hint, isNull);
    recording = 'session 1';
    keys.sync();
    keys.sync();
    await tester.pump();
    await tester.pump();
    expect(events, [0, 2]);
    expect(find.textContaining('Ctrl + Shift'), findsOneWidget);
    for (final i in [0, 1, 2, 3, -1, 4]) {
      await mark(2, i);
    }
    await tester.pump();
    expect(saved, [30, 60, 180, 300]);
    expect(find.textContaining('Highlight saved'), findsOneWidget);
    await tester.pump(const Duration(seconds: 3));
    expect(find.textContaining('Ctrl + Shift'), findsOneWidget);
    recording = null;
    keys.sync();
    await mark(2, 0);
    recording = 'session 2';
    keys.sync();
    await tester.pump();
    await mark(2, 0);
    await mark(4, 2);
    expect(saved, [30, 60, 180, 300, 180]);
    await tester.pumpWidget(const SizedBox.shrink());
    keys.dispose();
    expect(events, [0, 2, 0, 4, 0]);
  });

  testWidgets(
    'conflicts hide only unavailable chords, a delayed registration stays disabled after stop',
    (tester) async {
      final pending = Completer<int>();
      messenger.setMockMethodCallHandler(
        channel,
        (call) async => call.arguments == 2 ? pending.future : 5,
      );
      String? recording = 'game';
      final saved = <int>[];
      final keys = HighlightShortcuts(
        liveId: () => recording,
        save: (d) async => saved.add(d.inSeconds),
      );
      await tester.pump();
      expect(keys.hint, contains('F5'));
      expect(keys.hint, isNot(contains('F6')));
      expect(keys.hint, contains('F7'));
      expect(keys.hint, isNot(contains('F8')));
      await mark(1, 1);
      await mark(1, 2);
      expect(saved, [180]);
      recording = 'another game';
      keys.sync();
      recording = null;
      keys.sync();
      pending.complete(15);
      await tester.pump();
      await mark(2, 1);
      expect(saved, [180]);
      expect(keys.hint, isNull);
      keys.dispose();
    },
  );

  test(
    'host only gets shortcuts for a confirmed recording and releases them before stop returns',
    () async {
      final model = WorkspaceController()
        ..workspace = WorkspaceRecord(id: 'space', name: 'Test')
        ..database = StudioDatabase.open(':memory:')
        ..creatorName = 'Test';
      model.database!
        ..saveWorkspace(model.workspace!)
        ..beginRecording(
          RecordingRecord(
            id: 'fixture',
            workspaceId: 'space',
            creatorName: 'Test',
            sourceName: 'Game',
            startUtc: DateTime.utc(2026, 1, 1),
          ),
        );
      final engine = LifecycleTestEngine(
        Directory.systemTemp,
        File('unused'),
        const Duration(seconds: 1),
        DateTime.now().toUtc(),
      );
      final recorder = RecordingController(engine);
      model.recorder = recorder;
      recorder.source = LifecycleTestEngine.source;
      recorder.phase = CapturePhase.starting;
      model.activeRecordingId = 'fixture';
      model.attachHighlightShortcuts();
      expect(events, [0]);
      recorder.phase = CapturePhase.recording;
      model.highlightShortcuts!.sync();
      expect(events, [0]);
      recorder.state = const EngineSnapshot(
        recording: true,
        connected: true,
        duration: Duration(minutes: 6),
      );
      model.highlightShortcuts!.sync();
      expect(events, [0, 2]);
      engine.recording = true;
      engine.captureUtc = DateTime.now().toUtc();
      await Future<void>.delayed(Duration.zero);
      await mark(2, 3);
      expect(
        model.moments.single.length,
        const Duration(minutes: 5).inMicroseconds,
      );
      final cutoff = Completer<void>();
      engine.beforeStopReturns = () {
        expect(events, [0, 2, 0]);
        cutoff.complete();
      };
      await model.stop();
      expect(events, [0, 2, 0]);
      expect(cutoff.isCompleted, isTrue);
      expect(model.error, isNull);
      await model.shutdown();
      expect(events, [0, 2, 0, 0]);
      model.dispose();
    },
  );
}
