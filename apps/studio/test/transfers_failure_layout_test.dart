import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_storage/studio_storage.dart';

import 'onboarding_library_test.dart' as support;

void main() {
  LiveTestWidgetsFlutterBinding.ensureInitialized().framePolicy =
      LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;

  testWidgets(
    'Telegram shows the next video and expands in queue order without capture hardware',
    (tester) async {
      final dir = await Directory.systemTemp.createTemp();
      final h = await support.LibraryHarness.open(dir);
      try {
        final w = h.model.workspace!.copyWith(
          storageProviderId: 'telegram',
          storageDestinationId: '-1001234567890',
        );
        h.model.database!.saveWorkspace(w);
        h.model.workspace = w;
        h.model.database!.writeSetting('onboardingComplete', true);
        for (var i = 0; i < 3; i++) {
          final file = await File(
            p.join(dir.path, 'part$i.mp4'),
          ).writeAsBytes([1, 2]);
          h.model.transfers!.enqueueUpload(
            providerId: w.id,
            id: 'p$i',
            sourcePath: file.path,
            remoteKey: 'game/part$i.mp4',
            metadata: {
              'recording': {
                'creatorName': 'Player',
                'sourceName': 'Capture adapter',
              },
              'segment': {'sequence': i},
            },
          );
        }
        await support.mount(
          tester,
          h.model,
          size: const Size(1100, 800),
          textScale: 1,
        );
        await support.navigateTo(tester, 'Transfers');
        expect(find.text('Player · Video · Part 1'), findsOneWidget);
        expect(find.textContaining('Capture adapter'), findsNothing);
        expect(find.text('Player · Video · Part 2'), findsNothing);
        await tester.tap(find.text('Show queue (3)'));
        await tester.pumpAndSettle();
        expect(
          tester.getTopLeft(find.text('Player · Video · Part 2')).dy,
          lessThan(tester.getTopLeft(find.text('Player · Video · Part 3')).dy),
        );
        await tester.tap(find.text('Collapse queue'));
        await tester.pumpAndSettle();
        expect(find.text('Player · Video · Part 2'), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await support.closeWidget(tester, h);
        await dir.delete(recursive: true);
      }
    },
  );

  testWidgets(
    'populated transfers fit narrow large text and disclose folder versus cloud confirmation',
    (tester) async {
      final root = await Directory.systemTemp.createTemp(
        'studio-transfers-layout-',
      );
      final harness = await support.LibraryHarness.open(root);
      try {
        final workspace = harness.model.workspace!.copyWith(
          name: 'Weekend gameplay workspace',
          destinationPath: harness.provider.root.path,
        );
        harness.model.database!.saveWorkspace(workspace);
        harness.model.workspace = workspace;
        harness.model.database!.writeSetting('onboardingComplete', true);
        final first = await File(
          p.join(root.path, 'recording-source.bin'),
        ).writeAsBytes(List<int>.generate(4096, (i) => i % 256));
        final second = await File(
          p.join(root.path, 'editor-project.bin'),
        ).writeAsBytes(List<int>.generate(2048, (i) => i % 256));
        final waiting = harness.model.transfers!.enqueueUpload(
          providerId: workspace.id,
          sourcePath: first.path,
          remoteKey: 'shared-files/recording.bin',
          metadata: {
            'displayName': 'An extended gameplay session shared with friends',
          },
        );
        final paused = harness.model.transfers!.enqueueUpload(
          providerId: workspace.id,
          sourcePath: second.path,
          remoteKey: 'shared-files/project.bin',
          metadata: {'displayName': 'Editing project saved for the workspace'},
        );
        for (final item in [(waiting, first), (paused, second)]) {
          harness.model.transferDatabase!.setStatus(
            item.$1.id,
            TransferStatus.uploading,
          );
          harness.model.transferDatabase!.setProgress(
            item.$1.id,
            TransferProgress(0, await item.$2.length()),
            0,
          );
        }
        harness.model.transferDatabase!.setStatus(
          waiting.id,
          TransferStatus.waitingForProvider,
          nextAttemptUtc: DateTime.now().toUtc().add(
            const Duration(minutes: 1),
          ),
        );
        harness.model.transferDatabase!.setStatus(
          paused.id,
          TransferStatus.paused,
        );
        await support.mount(
          tester,
          harness.model,
          size: const Size(390, 844),
          textScale: 2,
        );
        await support.navigateTo(tester, 'Transfers');
        expect(tester.takeException(), isNull);
        expect(
          find.textContaining(
            'Completed means your workspace folder accepted the file.',
          ),
          findsOneWidget,
        );
        expect(
          find.textContaining(
            'check Files or your cloud app for any remaining sync.',
          ),
          findsOneWidget,
        );
        final scrollable = find
            .descendant(
              of: find.byType(ListView),
              matching: find.byType(Scrollable),
            )
            .first;
        await tester.scrollUntilVisible(
          find.text('Waiting for destination'),
          150,
          scrollable: scrollable,
          maxScrolls: 40,
        );
        expect(find.text('Waiting for destination'), findsOneWidget);
        expect(find.text('Weekend gameplay workspace · Sharing'), findsWidgets);
        expect(find.text('0.0%'), findsWidgets);
        expect(
          find.text('Studio will try again automatically'),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
        await tester.scrollUntilVisible(
          find.text('Paused'),
          150,
          scrollable: scrollable,
          maxScrolls: 40,
        );
        expect(find.text('Paused'), findsOneWidget);
        expect(find.byTooltip('Resume'), findsOneWidget);
        expect(tester.takeException(), isNull);
        expect(await first.exists(), isTrue);
        expect(await second.exists(), isTrue);
        expect(
          harness.model.jobs.where(
            (job) => job.status == TransferStatus.completed,
          ),
          isEmpty,
        );
      } finally {
        await support.closeWidget(tester, harness);
        await root.delete(recursive: true);
      }
    },
  );

  testWidgets(
    'completed files leave the list while waiting transfers remain visible',
    (tester) async {
      final root = await Directory.systemTemp.createTemp(
        'studio-transfer-progress-',
      );
      final harness = await support.LibraryHarness.open(root);
      try {
        harness.model.database!.writeSetting('onboardingComplete', true);
        final empty = await File(
          p.join(root.path, 'empty-project.txt'),
        ).writeAsBytes([]);
        final confirmed = await harness.provider.upload(
          sourcePath: empty.path,
          key: 'shared-files/empty-project.txt',
          cancellation: CancellationToken(),
          onProgress: (_) {},
          metadata: {'displayName': 'Confirmed empty project file'},
        );
        expect(confirmed.bytes, 0);
        final completed = harness.model.transfers!.enqueueUpload(
          providerId: harness.provider.id,
          sourcePath: empty.path,
          remoteKey: confirmed.key,
          metadata: {'displayName': 'Confirmed empty project file'},
        );
        harness.model.transferDatabase!.setStatus(
          completed.id,
          TransferStatus.uploading,
        );
        harness.model.transferDatabase!.setProgress(
          completed.id,
          const TransferProgress(0, 0),
          0,
        );
        harness.model.transferDatabase!.setStatus(
          completed.id,
          TransferStatus.completed,
          remote: confirmed,
        );
        final pending = await File(
          p.join(root.path, 'waiting-source.txt'),
        ).writeAsString('Local data has not started transferring.');
        final waiting = harness.model.transfers!.enqueueUpload(
          providerId: harness.provider.id,
          sourcePath: pending.path,
          remoteKey: 'shared-files/waiting-source.txt',
          metadata: {'displayName': 'Waiting source file'},
        );
        harness.model.transferDatabase!.setStatus(
          waiting.id,
          TransferStatus.waitingForProvider,
        );
        expect(
          harness.model.jobs
              .singleWhere((job) => job.id == waiting.id)
              .totalBytes,
          isNull,
        );
        await support.mount(tester, harness.model);
        await support.navigateTo(tester, 'Transfers');
        expect(find.text('Completed'), findsNothing);
        expect(find.text('Confirmed empty project file'), findsNothing);
        expect(find.text('Waiting for destination'), findsOneWidget);
        expect(find.text('100.0%'), findsNothing);
        expect(await empty.exists(), isTrue);
        expect(await pending.exists(), isTrue);
        expect(tester.takeException(), isNull);
      } finally {
        await support.closeWidget(tester, harness);
        await root.delete(recursive: true);
      }
    },
  );

  testWidgets(
    'fatal initialization state keeps footage reassurance and an enabled retry action visible',
    (tester) async {
      final model = WorkspaceController()
        ..loading = false
        ..initializationFailed = true
        ..error = 'Your local data folder is unavailable.';
      try {
        await support.mount(
          tester,
          model,
          size: const Size(390, 844),
          textScale: 2,
        );
        expect(find.text('Your library could not be opened'), findsOneWidget);
        expect(
          find.textContaining('Your original footage has not been deleted.'),
          findsOneWidget,
        );
        await tester.ensureVisible(find.text('Try again'));
        expect(find.text('Try again'), findsOneWidget);
        expect(
          tester
              .widget<FilledButton>(
                find.widgetWithText(FilledButton, 'Try again'),
              )
              .onPressed,
          isNotNull,
        );
        expect(find.byType(NavigationBar), findsNothing);
        expect(tester.takeException(), isNull);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        model.dispose();
      }
    },
  );
}
