import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:studio_app/main.dart';
import 'package:studio_app/moments.dart';
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_design_system/studio_design_system.dart';
import 'package:studio_storage/studio_storage.dart';

void main() {
  for (final ipad in [false, true]) {
    testWidgets(
      'Select day includes every visible remote-only recording on that date (iPad: $ipad)',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 1000);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        final directory = Directory.systemTemp.createTempSync(
          'studio-library-selection-',
        );
        final database = StudioDatabase.open(
          '${directory.path}/metadata.sqlite',
        );
        final workspace = WorkspaceRecord(id: 'friends', name: 'Friends');
        database.saveWorkspace(workspace);
        database.writeSetting('onboardingComplete', true);
        final model = CachedLibraryTestController()
          ..database = database
          ..workspace = workspace
          ..loading = false;
        // This fixture never initializes an engine/queue or any background work.
        // Synchronous cleanup avoids awaiting framework-zone futures in teardown.
        addTearDown(() {
          database.close();
          model.dispose();
          directory.deleteSync(recursive: true);
        });
        RemoteRecording remote(String id, String creator, DateTime start) =>
            RemoteRecording(
              id: id,
              creatorName: creator,
              sourceName: 'Gameplay $id',
              startUtc: start,
              endUtc: start.add(const Duration(minutes: 5)),
              width: 1920,
              height: 1080,
              fps: 60,
              segments: const [],
              hasGaps: false,
            );
        model.remoteRecordings = [
          remote('one', 'Player One', DateTime.utc(2026, 12, 2, 16)),
          remote('two', 'Player Two', DateTime.utc(2026, 12, 2, 17)),
          remote('other-day', 'Player Three', DateTime.utc(2026, 12, 3, 10)),
        ];
        expect(model.library(), isEmpty);
        await tester.pumpWidget(
          MaterialApp(
            theme: StudioTokens.theme(Brightness.light).copyWith(
              platform: ipad ? TargetPlatform.iOS : TargetPlatform.windows,
            ),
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
            of: find.byKey(
              ValueKey(ipad ? 'ipad-studio-navigation' : 'desktop-navigation'),
            ),
            matching: find.text('Gallery'),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('Select day'), findsNWidgets(2));
        final newerDayRecording = find.byWidgetPredicate(
          (widget) =>
              widget is Checkbox &&
              widget.semanticLabel == 'Select Gameplay other-day',
        );
        expect(newerDayRecording, findsOneWidget);
        expect(find.byIcon(Icons.cloud_download_outlined), findsWidgets);
        if (ipad) {
          expect(find.text('Friends'), findsNothing);
          expect(find.byTooltip('Share file'), findsNothing);
          expect(find.byTooltip('Filter by creator'), findsNothing);
          expect(find.textContaining('Download ('), findsNothing);
        } else {
          expect(find.byTooltip('Download missing footage'), findsWidgets);
        }
        expect(find.text('Ready'), findsNothing);
        final rings = find.byKey(const ValueKey('gallery-focus-ring'));
        expect(rings, findsNothing);
        final initialTop = tester
            .getTopLeft(find.text('Gameplay other-day'))
            .dy;
        if (ipad) {
          final headerY = tester.getCenter(find.text('Transfers')).dy;
          expect(
            tester.getCenter(find.text('Recordings')).dy,
            closeTo(headerY, 4),
          );
          expect(
            tester.getCenter(find.text('Import stream')).dy,
            closeTo(headerY, 4),
          );
        }
        await tester.tap(newerDayRecording);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(
          find.text(ipad ? 'Download (1)' : 'Prepare 1 for editing'),
          findsOneWidget,
        );
        expect(rings, findsOneWidget);
        if (ipad) {
          expect(
            tester.getTopLeft(find.text('Gameplay other-day')).dy,
            closeTo(initialTop, 0.5),
          );
          expect(
            tester.getCenter(find.text('Clear selection')).dy,
            closeTo(
              tester.getCenter(find.byTooltip('Refresh shared library')).dy,
              3,
            ),
          );
        }
        expect(
          tester.getBottomLeft(rings).dy,
          lessThan(tester.getTopLeft(find.text('Gameplay other-day')).dy),
        );
        await tester.tap(find.text('Clear selection'));
        await tester.pumpAndSettle();
        expect(rings, findsNothing);
        expect(tester.widget<Checkbox>(newerDayRecording).value, isFalse);
        final olderDay = find.widgetWithText(TextButton, 'Select day').last;
        await tester.ensureVisible(olderDay);
        await tester.tap(olderDay);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(
          find.text(ipad ? 'Download (2)' : 'Prepare 2 for editing'),
          findsOneWidget,
        );
        final selected = tester
            .widgetList<Checkbox>(find.byType(Checkbox))
            .where((checkbox) => checkbox.value == true);
        expect(selected, hasLength(2));
        expect(rings, findsNWidgets(2));
        await tester.drag(
          find.byType(CustomScrollView).last,
          const Offset(0, 750),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        await tester.tap(newerDayRecording);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('Unselect day'), findsNWidgets(2));
        await tester.tap(find.text('Unselect day').first);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('Select day'), findsOneWidget);
        expect(find.text('Unselect day'), findsOneWidget);
        expect(tester.widget<Checkbox>(newerDayRecording).value, isFalse);
        expect(rings, findsNWidgets(2));
        await tester.tap(
          find.text(ipad ? 'Download (2)' : 'Prepare 2 for editing'),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('Separate videos'), findsOneWidget);
        expect(find.text('Prepare for CapCut'), findsOneWidget);
        expect(find.text('Advanced export'), findsOneWidget);
        expect(find.text('Download originals'), findsNothing);
        await tester.tap(find.text('Cancel'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(model.downloads, isEmpty);
        if (ipad) {
          await tester.tap(find.text('Clear selection'));
          model.remoteRecordings = [];
          model.sharedFiles = [
            for (final name in ['a.mp4', 'b.mov', 'notes.txt'])
              RemoteFile(
                providerId: workspace.id,
                key: 'shared-files/$name',
                bytes: 50,
                sha256: 'a' * 64,
                createdUtc: DateTime.utc(2026, 12, 2),
              ),
          ];
          model.refreshFixture();
          await tester.pumpAndSettle();
          expect(find.text('notes.txt'), findsOneWidget);
          expect(find.byType(Checkbox), findsNWidgets(2));
          expect(model.downloads, isEmpty);
          await tester.tap(find.text('Select day'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          await tester.tap(find.text('Download (2)'));
          await tester.pumpAndSettle();
          expect(model.downloads, ['shared-files/a.mp4', 'shared-files/b.mov']);
          expect(find.textContaining('Download ('), findsNothing);
          // The successful download banner sits over the bottom actions.
          await tester.pump(const Duration(seconds: 5));
          await tester.pumpAndSettle();
        }
        if (!ipad) await tester.tap(find.text('Clear selection'));
        final day = DateTime.utc(2026, 12, 2);
        model.remoteRecordings = [remote('one', 'Player One', day)];
        model.sharedFiles = [
          for (final i in [0, 1])
            RemoteFile(
              providerId: workspace.id,
              key: 'shared-files/replay-$i.mp4',
              bytes: 50,
              sha256: 'a' * 64,
              createdUtc: day,
              metadata: {
                'mediaCollection': {'id': 'game'},
                'streamImport': {
                  'schemaVersion': 1,
                  'name': 'Player Two',
                  'recordedUtc': day.toIso8601String(),
                  'offsetUs': i * 300000000,
                },
              },
            ),
        ];
        model.refreshFixture();
        await tester.pumpAndSettle();
        await tester.tap(find.text('Select day'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        // Two Telegram parts make one replay, plus one full recording.
        await tester.tap(
          find.text(ipad ? 'Download (2)' : 'Prepare 2 for editing'),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        expect(find.text('Download originals'), findsOneWidget);
        expect(find.text('Separate videos'), findsOneWidget);
        expect(find.text('Prepare for CapCut'), findsOneWidget);
        expect(find.text('Advanced export'), findsNothing);
        await tester.tap(find.text('Cancel'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        await tester.tap(find.text('Clear selection'));
        await tester.pumpAndSettle();
        model.creatorName = 'Player';
        final start = DateTime.utc(2026, 12, 2).microsecondsSinceEpoch;
        await model.addMoment(Span(start, start + 30000000));
        await tester.tap(find.text('Clips'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Select day'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Unselect day'));
        await tester.pumpAndSettle();
        expect(find.text('Prepare for editing (1)'), findsNothing);
        await tester.tap(find.text('Select day'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Prepare for editing (1)'));
        await tester.pumpAndSettle();
        expect(find.text('Separate videos'), findsOneWidget);
        expect(find.text('Prepare for CapCut'), findsOneWidget);
        expect(find.textContaining('Voices'), findsOneWidget);
        expect(find.text('Advanced export'), findsNothing);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );
  }
}

/// Test-only UI fixture: retain an already-loaded last-known index while the
/// user navigates. Real provider refresh/cache behavior has separate tests.
class CachedLibraryTestController extends WorkspaceController {
  @override
  Future<void> synchronizeLibrary() async {}
  final downloads = <String>[];
  @override
  Future<String?> sharedThumbnail(RemoteFile file) async => null;
  @override
  Future<String> downloadSharedFile(RemoteFile file) async {
    downloads.add(file.key);
    return file.key;
  }

  void refreshFixture() => notifyListeners();
}
