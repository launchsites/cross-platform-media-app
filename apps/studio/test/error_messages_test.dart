import 'dart:io';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:studio_app/onboarding.dart';
import 'package:studio_app/workspace_controller.dart';

void main() {
  test(
    'native failures show the useful message without codes or private details',
    () {
      final error = PlatformException(
        code: '-11800',
        message: 'Your capture card disconnected.',
        details: {'streamKey': 'private-test-detail'},
      );
      expect(
        WorkspaceController.messageFor(error),
        'Your capture card disconnected.',
      );
      expect(
        WorkspaceController.messageFor(error),
        isNot(contains('private-test-detail')),
      );
    },
  );
  test(
    'missing native components and file access errors have actionable messages',
    () {
      expect(
        WorkspaceController.messageFor(
          MissingPluginException('technical channel'),
        ),
        contains('Repair the app'),
      );
      final message = WorkspaceController.messageFor(
        const FileSystemException('OS error 5', '/private/test/path'),
      );
      expect(message, contains('permissions'));
      expect(message, isNot(contains('/private/test/path')));
    },
  );
  testWidgets('local onboarding advances without a name or Telegram account', (
    tester,
  ) async {
    final model = WorkspaceController()..loading = false;
    addTearDown(model.dispose);
    await tester.pumpWidget(MaterialApp(home: OnboardingPage(model: model)));
    expect(find.byType(TextField), findsNothing);
    await tester.tap(find.text('Next'));
    // The console illustration loops continuously on this page.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    expect(find.text('Record your gameplay'), findsOneWidget);
    expect(find.text('Connect your equipment'), findsNothing);
    await tester.ensureVisible(find.byTooltip('Back'));
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Welcome to'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
