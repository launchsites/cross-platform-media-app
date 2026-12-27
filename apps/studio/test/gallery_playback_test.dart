import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:studio_app/main.dart';
import 'package:studio_app/playback.dart';
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_design_system/studio_design_system.dart';
import 'package:studio_storage/studio_storage.dart';

// The player opens the actual media later. Preparation may inspect the
// container with random access, but streaming the entire file is a regression.
class _MetadataOnlyFile extends Fake implements File {
  _MetadataOnlyFile(this.file);
  final File file;

  @override
  String get path => file.path;

  @override
  Future<int> length() => file.length();

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) =>
      file.open(mode: mode);
}

void main() {
  late Directory root;
  late StudioDatabase database;
  late _GalleryController model;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('studio-gallery-playback-');
    database = StudioDatabase.open(':memory:');
    database.writeSetting('onboardingComplete', true);
    final workspace = WorkspaceRecord(
      id: 'test-workspace',
      name: 'Gallery test',
    );
    database.saveWorkspace(workspace);
    model = _GalleryController()
      ..database = database
      ..workspace = workspace
      ..support = root
      ..loading = false;
  });
  tearDown(() async {
    model.dispose();
    database.close();
    await root.delete(recursive: true);
  });

  Future<void> save(
    String id,
    String name,
    List<(int, int, int)> parts, {
    required int? expectedCount,
  }) async {
    database.beginRecording(
      RecordingRecord(
        id: id,
        workspaceId: model.workspace!.id,
        creatorName: 'Test player',
        sourceName: name,
        startUtc: DateTime.utc(2026, 12, 18),
        width: 1920,
        height: 1080,
        fps: 60,
      ),
    );
    for (final (sequence, start, end) in parts) {
      final file = await File(p.join(root.path, '$id-$sequence.mp4'))
          .writeAsBytes([
            0,
            0,
            0,
            16,
            ...'ftypisom'.codeUnits,
            0,
            0,
            0,
            0,
            0,
            0,
            0,
            9,
            ...'moov'.codeUnits,
            1,
            0,
            0,
            0,
            9,
            ...'mdat'.codeUnits,
            sequence,
          ]);
      await database.addReadySegment(
        SegmentRecord(
          id: '$id-$sequence',
          recordingId: id,
          sequence: sequence,
          path: file.path,
          startOffsetUs: start,
          endOffsetUs: end,
          sizeBytes: await file.length(),
          sha256: await sha256File(file),
        ),
      );
    }
    if (expectedCount == null) {
      database.recoverInterruptedRecordings();
    } else {
      database.markCaptureComplete(id, expectedSegmentCount: expectedCount);
    }
  }

  Future<void> openGallery(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1024, 768);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: StudioTokens.theme(Brightness.light),
        home: WorkspaceShell(
          model: model,
          appearance: ThemeMode.light,
          onAppearance: (_) {},
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('desktop-navigation')),
        matching: find.text('Gallery'),
      ),
    );
    await tester.pump(const Duration(milliseconds: 300));
  }

  Future<void> details(WidgetTester tester, String id) async {
    final action = find.descendant(
      of: find.byKey(ValueKey('library-local-$id')),
      matching: find.byTooltip('Recording details'),
    );
    await tester.ensureVisible(action);
    await tester.tap(action);
    await tester.pumpAndSettle();
  }

  testWidgets('loading replaces the Gallery empty state while the scan runs', (
    tester,
  ) async {
    final refresh = model.refresh = Completer<void>();
    await openGallery(tester);
    expect(find.text('Loading shared recordings…'), findsOneWidget);
    expect(find.text('A home for your footage'), findsNothing);
    refresh.complete();
    await tester.pumpAndSettle();
    expect(find.text('Loading shared recordings…'), findsNothing);
    expect(find.text('A home for your footage'), findsOneWidget);
  });

  testWidgets(
    'Gallery names a missing middle part and a good recording opens only one player',
    (tester) async {
      await tester.runAsync(() async {
        await save('with-gap', 'Missing middle', [
          (0, 0, 300031667),
          (2, 600033333, 653860000),
        ], expectedCount: 3);
        await save('complete', 'Playable recording', [
          (0, 0, 1000000),
        ], expectedCount: 1);
      });
      await openGallery(tester);
      await details(tester, 'with-gap');
      final sheet = find.byType(BottomSheet);
      expect(
        find.descendant(of: sheet, matching: find.text('Part 2 is missing.')),
        findsOneWidget,
      );
      expect(find.text('2 of 3 parts saved on this device'), findsOneWidget);
      expect(find.text('Play recording'), findsNothing);
      expect(find.text('Play saved footage'), findsNothing);
      expect(find.byType(PlaybackPage), findsNothing);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();

      await details(tester, 'complete');
      final play = tester
          .widget<FilledButton>(
            find.widgetWithText(FilledButton, 'Play recording'),
          )
          .onPressed!;
      play();
      play();
      await tester.pump();
      expect(find.byType(PlaybackPage, skipOffstage: false), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('Playback checks part metadata without streaming file contents', (
    tester,
  ) async {
    await tester.runAsync(() async {
      await save('local', 'Local recording', [
        (0, 0, 1000000),
        (1, 1000000, 2000000),
      ], expectedCount: 2);
    });
    await openGallery(tester);
    await tester.tap(
      find
          .descendant(
            of: find.byKey(const ValueKey('library-local-local')),
            matching: find.bySemanticsLabel('Play recording'),
          )
          .first,
    );
    expect(find.text('Timing adjustment in seconds'), findsNothing);
    await tester.pump();
    final prepare = tester
        .widget<PlaybackPage>(find.byType(PlaybackPage, skipOffstage: false))
        .prepare!;
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.runAsync(() async {
      final files = {
        for (final part in database.segments('local'))
          part.path: File(part.path),
      };
      final inspected = <String>[];
      final result = await IOOverrides.runZoned(
        () => prepare(() => true),
        createFile: (path) {
          inspected.add(path);
          return _MetadataOnlyFile(files[path]!);
        },
      );
      expect(result, isNull);
      expect(inspected, files.keys.toList());
      final second = files.values.last;
      await second.writeAsBytes(List.filled(await second.length(), 0));
      expect(await prepare(() => true), startsWith('Part 2 could not be read'));
      await second.writeAsBytes([1, 2]);
      expect(await prepare(() => true), startsWith('Part 2 has changed size'));
      await second.delete();
      expect(await prepare(() => true), startsWith('Part 2 is missing'));
      expect(await prepare(() => false), isNull);
    });
  });

  testWidgets(
    'Gallery blocks a discontinuous timeline and labels a contiguous recovered portion',
    (tester) async {
      await tester.runAsync(() async {
        await save('timestamp-gap', 'Timestamp gap', [
          (0, 0, 1000000),
          (1, 2000000, 3000000),
        ], expectedCount: null);
        await save('saved-portion', 'Recovered portion', [
          (0, 0, 1000000),
        ], expectedCount: null);
      });
      await openGallery(tester);
      await details(tester, 'timestamp-gap');
      final sheet = find.byType(BottomSheet);
      expect(
        find.descendant(
          of: sheet,
          matching: find.text(
            'Recording timestamps are discontinuous before part 2.',
          ),
        ),
        findsOneWidget,
      );
      expect(find.text('Play saved footage'), findsNothing);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      await details(tester, 'saved-portion');
      expect(
        find.text('Only the saved portion of this recording is available.'),
        findsOneWidget,
      );
      expect(find.text('Play saved footage'), findsOneWidget);
    },
  );
}

class _GalleryController extends WorkspaceController {
  Completer<void>? refresh;

  @override
  Future<String?> thumbnailFor(RecordingRecord recording) async => null;

  @override
  Future<void> synchronizeLibrary() async {
    final refresh = this.refresh;
    if (refresh == null) return;
    indexing = true;
    notifyListeners();
    await refresh.future;
    indexing = false;
    notifyListeners();
  }
}
