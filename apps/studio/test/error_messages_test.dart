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
    await tester.pumpWidget(
      MaterialApp(
        home: OnboardingPage(model: model, chooseSharing: () async {}),
      ),
    );
    expect(find.byType(TextField), findsNothing);
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(find.text('Your recordings'), findsOneWidget);
    expect(find.text('Connect your equipment'), findsNothing);
    await tester.ensureVisible(find.text('Back'));
    await tester.tap(find.text('Back'));
    await tester.pumpAndSettle();
    expect(find.textContaining('game or your whole screen'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
