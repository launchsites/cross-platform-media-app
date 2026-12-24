import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:studio_app/main.dart';
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';
import 'package:studio_storage/studio_storage.dart';

class _Recording extends WorkspaceController {
  @override
  bool get recording => true;
  @override
  Duration get duration => const Duration(minutes: 50);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  Duration? result;
  Future<void> open(
    WidgetTester tester, {
    Duration elapsed = const Duration(minutes: 45),
    Future<Uint8List?> Function(Duration, bool Function())? preview,
  }) async {
    result = null;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async {
                result = await showDialog<Duration>(
                  context: context,
                  builder: (_) =>
                      HighlightPicker(elapsed: elapsed, preview: preview),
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

  testWidgets('each preset previews its own start in sequence', (tester) async {
    final starts = <int>[];
    await open(
      tester,
      preview: (position, current) async {
        expect(current(), isTrue);
        starts.add(position.inSeconds);
        return null;
      },
    );
    await tester.pump(const Duration(seconds: 1));
    expect(starts, [2670, 2640, 2520, 2400]);
    await tester.tap(find.text('3m'));
    await tester.pumpAndSettle();
    expect(result, const Duration(minutes: 3));
  });

  testWidgets('one tap saves a preset without requesting a preview', (
    tester,
  ) async {
    for (final preset in {'30s': 30, '1m': 60, '3m': 180, '5m': 300}.entries) {
      await open(tester, preview: (_, _) async => fail('Unexpected preview'));
      await tester.tap(find.text(preset.key));
      await tester.pumpAndSettle();
      expect(result, Duration(seconds: preset.value));
    }
  });

  testWidgets('custom length keeps a fixed end and drops superseded previews', (
    tester,
  ) async {
    final requested = <Duration>[];
    final first = Completer<Uint8List?>();
    await open(
      tester,
      preview: (position, current) async {
        requested.add(position);
        if (requested.length == 1) return first.future;
        throw StateError('Preview unavailable');
      },
    );
    await tester.tap(find.text('Custom length'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 300));
    expect(requested, [const Duration(minutes: 44, seconds: 30)]);
    final slider = tester.widget<Slider>(find.byType(Slider));
    for (final v in [90, 120, 1800]) {
      slider.onChanged!(v.toDouble());
    }
    await tester.pump(const Duration(milliseconds: 500));
    expect(requested, hasLength(1));
    expect(find.text('Starts at 00:15:00'), findsOneWidget);
    first.complete(null);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(requested.last, const Duration(minutes: 15));
    expect(requested, hasLength(2));
    expect(find.text('Preview unavailable'), findsOneWidget);
    await tester.tap(find.text('Save highlight'));
    await tester.pumpAndSettle();
    expect(result, const Duration(minutes: 30));
  });

  testWidgets('a pending preview never delays saving a short clip', (
    tester,
  ) async {
    final frame = Completer<Uint8List?>();
    await open(
      tester,
      elapsed: const Duration(seconds: 8),
      preview: (_, _) => frame.future,
    );
    await tester.tap(find.text('Choose up to 8s'));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Save highlight'));
    await tester.pumpAndSettle();
    expect(result, const Duration(seconds: 8));
    frame.complete(null);
    await tester.pump();
    expect(tester.takeException(), isNull);
  });

  group('Frozen recording', () {
    late _Recording m;
    final start = DateTime.utc(2026, 1, 1);
    setUp(() {
      m = _Recording()
        ..workspace = WorkspaceRecord(id: 'space', name: 'Test')
        ..database = StudioDatabase.open(':memory:')
        ..creatorName = 'Test'
        ..activeRecordingId = 'capture';
      m.database!
        ..saveWorkspace(m.workspace!)
        ..beginRecording(
          RecordingRecord(
            id: 'capture',
            workspaceId: 'space',
            creatorName: 'Test',
            sourceName: 'Game',
            startUtc: start,
          ),
        );
    });
    tearDown(() async {
      await m.shutdown();
      m.dispose();
    });
    test(
      'save uses the tap time and cannot cross into another recording',
      () async {
        const at = (recordingId: 'capture', elapsed: Duration(minutes: 45));
        final undo = await m.markLast(const Duration(minutes: 30), at: at);
        expect(m.moments.single.utc, start.add(const Duration(minutes: 15)));
        expect(
          m.moments.single.length,
          const Duration(minutes: 30).inMicroseconds,
        );
        expect(undo!(), isTrue);
        m.activeRecordingId = 'replacement';
        await expectLater(
          m.markLast(const Duration(seconds: 30), at: at),
          throwsStateError,
        );
        expect(m.moments, isEmpty);
      },
    );

    test(
      'saved frames use the containing part offset, never the open file',
      () async {
        final dir = await Directory.systemTemp.createTemp('studio-preview');
        addTearDown(() => dir.delete(recursive: true));
        final image = await File(
          '${dir.path}/frame.jpg',
        ).writeAsBytes([1, 2, 3]);
        for (var n = 0; n < 2; n++) {
          final source = await File('${dir.path}/$n.mp4').writeAsBytes([n]);
          await m.database!.addReadySegment(
            SegmentRecord(
              id: 'part-$n',
              recordingId: 'capture',
              sequence: n,
              path: source.path,
              startOffsetUs: n * 300000000,
              endOffsetUs: (n + 1) * 300000000,
              sizeBytes: 1,
              sha256: await sha256File(source),
            ),
          );
        }
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        final requests = <Map>[];
        messenger.setMockMethodCallHandler(AppleRecordingEngine.channel, (
          call,
        ) async {
          if (call.method == 'recentGameFrame') return null;
          if (call.method != 'thumbnail') fail('Unexpected native call');
          requests.add(call.arguments as Map);
          return {'path': image.path, 'actualTimeSeconds': 15.0};
        });
        addTearDown(
          () => messenger.setMockMethodCallHandler(
            AppleRecordingEngine.channel,
            null,
          ),
        );
        expect(
          await m.highlightPreview(
            'capture',
            const Duration(seconds: 315),
            () => true,
          ),
          [1, 2, 3],
        );
        expect(requests.single['timeSeconds'], 15.0);
        expect(requests.single['maxWidth'], 256);
        expect(requests.single['path'], endsWith('1.mp4'));
        expect(
          await m.highlightPreview(
            'capture',
            const Duration(seconds: 600),
            () => true,
          ),
          isNull,
        );
        expect(requests, hasLength(1));
      },
    );
  });
}
