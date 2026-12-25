import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:studio_app/main.dart';
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_design_system/studio_design_system.dart';
import 'package:studio_storage/studio_storage.dart';

// These tests exercise the actual SQLite, folder provider, FFmpeg thumbnails and
// widgets. Equipment is deliberately disconnected; no native recording claim is
// inferred from completing the local-only first-run experience.
final class LibraryHarness {
  LibraryHarness._(this.root, this.model, this.provider);
  final Directory root;
  final WorkspaceController model;
  final LocalFolderProvider provider;
  static Future<LibraryHarness> open(Directory root) async {
    final shared = Directory(p.join(root.path, 'shared'));
    await shared.create(recursive: true);
    final db = StudioDatabase.open(p.join(root.path, 'metadata.sqlite'));
    final transferDb = TransferDatabase.open(
      p.join(root.path, 'transfers.sqlite'),
    );
    if (db.workspaces.isEmpty) {
      db.saveWorkspace(WorkspaceRecord(id: 'friends', name: 'Friends'));
    }
    final provider = LocalFolderProvider(id: 'friends', root: shared);
    final queue = TransferQueue(
      database: transferDb,
      providers: {'friends': provider},
    );
    final model =
        WorkspaceController(
            ffmpegExecutable: 'ffmpeg',
            ffprobeExecutable: 'ffprobe',
          )
          ..database = db
          ..transferDatabase = transferDb
          ..transfers = queue
          ..support = root
          ..workspace = db.workspaces.single
          ..creatorName = db.readSetting('creatorName') as String? ?? 'Player'
          ..loading = false;
    return LibraryHarness._(root, model, provider);
  }

  Future<void> populate(File fixture) async {
    final sharingWorkspace = model.workspace!.copyWith(
      destinationPath: provider.root.path,
    );
    model.database!.saveWorkspace(sharingWorkspace);
    model.workspace = sharingWorkspace;
    final started = DateTime.utc(2026, 12, 2, 16);
    for (var index = 0; index < 2; index++) {
      final id = 'local-$index';
      final file = await fixture.copy(p.join(root.path, '$id.mp4'));
      model.database!.beginRecording(
        RecordingRecord(
          id: id,
          workspaceId: 'friends',
          creatorName: index == 0 ? 'Alex' : 'Morgan',
          sourceName: index == 0 ? 'Game Alpha' : 'Game Beta',
          startUtc: started.add(Duration(minutes: index)),
          width: 64,
          height: 64,
          fps: 30,
        ),
      );
      await model.database!.addReadySegment(
        SegmentRecord(
          id: '$id-0',
          recordingId: id,
          sequence: 0,
          path: file.path,
          startOffsetUs: 0,
          endOffsetUs: 200000,
          sizeBytes: await file.length(),
          sha256: await sha256File(file),
        ),
      );
      model.database!.markCaptureComplete(id, expectedSegmentCount: 1);
    }
    final bytes = await fixture.length();
    final hash = await sha256File(fixture);
    await provider.upload(
      sourcePath: fixture.path,
      key: 'shared-recording/part-0.mp4',
      cancellation: CancellationToken(),
      onProgress: (_) {},
      metadata: {
        'schemaVersion': 1,
        'recording': RecordingRecord(
          id: 'shared-recording',
          workspaceId: 'other-device-workspace',
          creatorName: 'Taylor',
          sourceName: 'Shared gameplay',
          startUtc: started,
          width: 64,
          height: 64,
          fps: 30,
        ).toJson(),
        'segment': {
          'id': 'shared-recording-0',
          'recordingId': 'shared-recording',
          'sequence': 0,
          'path': 'part-0.mp4',
          'startOffsetUs': 0,
          'endOffsetUs': 200000,
          'sizeBytes': bytes,
          'sha256': hash,
        },
      },
    );
    model.remoteRecordings = (await RemoteRecordingIndex(
      provider,
    ).scan()).recordings;
    expect(model.remoteRecordings.single.id, 'shared-recording');
    for (final recording in model.library()) {
      expect(await model.thumbnailFor(recording), isNotNull);
    }
  }

  Future<void>? _closing;
  Future<void> close() => _closing ??= () async {
    await model.shutdown();
    model.dispose();
  }();
}

Future<void> mount(
  WidgetTester tester,
  WorkspaceController model, {
  Size size = const Size(1024, 768),
  double textScale = 1,
  GlobalKey? boundary,
}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  await tester.binding.setSurfaceSize(size);
  addTearDown(() => tester.binding.setSurfaceSize(null));
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    MaterialApp(
      theme: StudioTokens.theme(Brightness.light),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(
          context,
        ).copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: RepaintBoundary(
        key: boundary,
        child: WorkspaceShell(
          model: model,
          appearance: ThemeMode.light,
          onAppearance: (_) {},
        ),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> navigateTo(WidgetTester tester, String name) async {
  await tester.tap(
    find.descendant(
      of: find.byKey(const ValueKey('desktop-navigation')),
      matching: find.text(name),
    ),
  );
  await tester.pumpAndSettle();
}

Future<void> settleRealImages(WidgetTester tester) async {
  await tester.runAsync(() async {
    await Future<void>.delayed(const Duration(milliseconds: 40));
  });
  await tester.pumpAndSettle();
}

Future<void> driveRealIO(WidgetTester tester, bool Function() completed) async {
  for (var attempt = 0; attempt < 150 && !completed(); attempt++) {
    await tester.runAsync(() async {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    });
    await tester.pump();
  }
  expect(
    completed(),
    isTrue,
    reason: 'Real I/O completion must settle before the test exits.',
  );
  await tester.pumpAndSettle();
}

Future<void> closeWidget(WidgetTester tester, LibraryHarness harness) async {
  await tester.pumpWidget(const SizedBox.shrink());
  var complete = false;
  final closing = harness.close().then((_) {
    complete = true;
  });
  await driveRealIO(tester, () => complete);
  await closing;
}

void main() {
  LiveTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  late Directory fixtures;
  late File fixture;
  late Directory root;
  late LibraryHarness harness;
  setUpAll(() async {
    fixtures = await Directory.systemTemp.createTemp('studio-library-fixture-');
    fixture = File(p.join(fixtures.path, 'gameplay.mp4'));
    final generated = await Process.run('ffmpeg', [
      '-v',
      'error',
      '-nostdin',
      '-n',
      '-f',
      'lavfi',
      '-i',
      'testsrc2=size=64x64:rate=30:duration=0.2',
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=440:sample_rate=48000:duration=0.2',
      '-c:v',
      'libx264',
      '-threads',
      '1',
      '-preset',
      'ultrafast',
      '-pix_fmt',
      'yuv420p',
      '-c:a',
      'aac',
      '-shortest',
      fixture.path,
    ], runInShell: false);
    expect(generated.exitCode, 0, reason: generated.stderr.toString());
  });
  tearDownAll(() async {
    await fixtures.delete(recursive: true);
  });
  setUp(() async {
    root = await Directory.systemTemp.createTemp('studio-library-ui-');
    harness = await LibraryHarness.open(root);
  });
  tearDown(() async {
    await harness.close();
    await root.delete(recursive: true);
  });

  testWidgets(
    'first-run local setup keeps the default name and persists completion without claiming equipment ready',
    (tester) async {
      try {
        await mount(tester, harness.model);
        expect(find.textContaining('Welcome to'), findsOneWidget);
        expect(find.byType(TextField), findsNothing);
        for (final title in [
          'Record your gameplay',
          'One shared library',
          'Save the best bits',
          'Every angle, in sync',
          'Ready to record',
        ]) {
          await tester.ensureVisible(find.text('Next'));
          await tester.tap(find.text('Next'));
          // The sticker loops, so wait for the page transition only.
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 450));
          expect(find.text(title), findsOneWidget);
          expect(find.text('Already plugged in'), findsNothing);
          expect(find.text('Connect your equipment'), findsNothing);
        }
        await tester.ensureVisible(find.text('Open Studio'));
        await tester.tap(find.text('Open Studio'));
        await tester.pumpAndSettle();
        expect(harness.model.onboardingRequired, isFalse);
        expect(harness.model.database!.readSetting('creatorName'), isNull);
        expect(harness.model.workspace!.autoShare, isFalse);
        if (Platform.isWindows) {
          expect(find.text('Choose screen or game'), findsOneWidget);
          expect(find.widgetWithText(FilledButton, 'Record'), findsNothing);
        } else {
          expect(find.text('Not connected'), findsOneWidget);
          expect(
            tester
                .widget<FilledButton>(
                  find.widgetWithText(FilledButton, 'Record'),
                )
                .onPressed,
            isNull,
          );
        }

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.runAsync(() async {
          await harness.close();
          harness = await LibraryHarness.open(root);
        });
        expect(harness.model.onboardingRequired, isFalse);
        expect(harness.model.creatorName, 'Player');
        expect(tester.takeException(), isNull);
      } finally {
        await closeWidget(tester, harness);
      }
    },
  );

  testWidgets(
    'workspace timezone uses searchable city labels and saves the selection',
    (tester) async {
      try {
        harness.model.database!.writeSetting('onboardingComplete', true);
        await mount(tester, harness.model);
        await navigateTo(tester, 'Settings');
        await tester.ensureVisible(find.text('Workspace'));
        await tester.tap(find.text('Workspace'));
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(
          find.text('Workspace timezone'),
          200,
          scrollable: find
              .descendant(
                of: find.byKey(const ValueKey('workspace-settings')),
                matching: find.byType(Scrollable),
              )
              .first,
        );
        await tester.tap(find.text('Workspace timezone'));
        await tester.pumpAndSettle();
        expect(find.text('Search city or region'), findsOneWidget);
        await tester.enterText(find.byType(TextField).last, 'London');
        await tester.pumpAndSettle();
        expect(find.text('Europe · London'), findsOneWidget);
        expect(find.text('Europe/London'), findsNothing);
        await tester.tap(find.text('Europe · London'));
        await driveRealIO(
          tester,
          () =>
              harness.model.workspace!.timeZone == 'Europe/London' &&
              !harness.model.busy,
        );
        expect(harness.model.workspace!.timeZone, 'Europe/London');
        expect(
          harness.model.database!.workspaces.single.timeZone,
          'Europe/London',
        );
        expect(tester.takeException(), isNull);
      } finally {
        await closeWidget(tester, harness);
      }
    },
  );

  for (final size in [const Size(1024, 768), const Size(390, 844)]) {
    testWidgets(
      'populated library fits ${size.width.toInt()}px with creator filters and shared day selection',
      (tester) async {
        try {
          harness.model.database!.writeSetting('onboardingComplete', true);
          await tester.runAsync(() async {
            await harness.populate(fixture);
          });
          final screenshot = GlobalKey();
          await mount(
            tester,
            harness.model,
            size: size,
            textScale: size.width < 500 ? 2 : 1,
            boundary: screenshot,
          );
          await navigateTo(tester, 'Gallery');
          await settleRealImages(tester);
          expect(tester.takeException(), isNull);
          expect(find.byTooltip('Filter by creator'), findsOneWidget);
          await tester.tap(find.byTooltip('Filter by creator'));
          await tester.pumpAndSettle();
          await tester.tap(
            find.descendant(
              of: find.byType(PopupMenuItem<String>),
              matching: find.text('Alex'),
            ),
          );
          await tester.pumpAndSettle();
          final galleryScroll = find
              .descendant(
                of: find.byType(CustomScrollView),
                matching: find.byType(Scrollable),
              )
              .last;
          await tester.scrollUntilVisible(
            find.text('Game Alpha'),
            100,
            scrollable: galleryScroll,
          );
          expect(find.text('Game Alpha'), findsOneWidget);
          expect(find.text('Ready'), findsOneWidget);
          expect(find.byTooltip('Recording details'), findsOneWidget);
          expect(find.text('Game Beta'), findsNothing);
          expect(find.text('Shared gameplay'), findsNothing);
          await tester.tap(find.byTooltip('Filter by creator'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Everyone'));
          await tester.pumpAndSettle();
          await tester.scrollUntilVisible(
            find.widgetWithText(TextButton, 'Select day').hitTestable(),
            -100,
            scrollable: galleryScroll,
          );
          await tester.pumpAndSettle();
          await tester.tap(find.widgetWithText(TextButton, 'Select day'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          expect(find.text('Prepare 3 for editing'), findsOneWidget);
          expect(tester.takeException(), isNull);
          if (size.width == 1024) {
            await tester.runAsync(() async {
              final render =
                  screenshot.currentContext!.findRenderObject()!
                      as RenderRepaintBoundary;
              final image = await render.toImage(pixelRatio: 1);
              final png = await image.toByteData(
                format: ui.ImageByteFormat.png,
              );
              final output = File(
                p.normalize(
                  p.join(
                    Directory.current.path,
                    '..',
                    '..',
                    'build',
                    'ui-review',
                    'library.png',
                  ),
                ),
              );
              await output.parent.create(recursive: true);
              await output.writeAsBytes(png!.buffer.asUint8List());
              image.dispose();
            });
          }
        } finally {
          await closeWidget(tester, harness);
        }
      },
    );
  }
}
