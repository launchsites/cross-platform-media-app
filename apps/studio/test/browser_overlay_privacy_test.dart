import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:studio_app/application_secrets.dart';
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_core/studio_core.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';

// These test-only boundaries exercise persistence policy, not native encryption.
class _TestSecrets extends ApplicationSecrets {
  _TestSecrets(super.directory);
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

class _TestOverlayEngine extends AppleRecordingEngine {
  bool fail = false;
  List<Map<String, Object?>> applied = [];
  @override
  Future<void> setStreamOverlayLayers(List<Map<String, Object?>> layers) async {
    if (fail) throw StateError('The native overlay rejected the change.');
    applied = layers;
  }
}

void main() {
  late Directory root;
  late WorkspaceController model;
  late _TestOverlayEngine engine;
  late _TestSecrets secrets;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('overlay-privacy-');
    secrets = _TestSecrets(root);
    model = WorkspaceController(accountSecrets: secrets)..support = root;
    model.database = StudioDatabase.open(p.join(root.path, 'metadata.sqlite'));
    model.workspace = WorkspaceRecord(id: 'private-overlays', name: 'Personal');
    model.database!.saveWorkspace(model.workspace!);
    engine = _TestOverlayEngine();
    model.recorder = RecordingController(engine);
  });
  tearDown(() async {
    await model.shutdown();
    model.dispose();
    await root.delete(recursive: true);
  });
  test(
    'browser widget URLs reach the chosen native renderer but SQLite stores only opaque references',
    () async {
      const url =
          'https://widgets.example.invalid/overlay?token=test-only-sensitive-value';
      await model.applyOverlay('browser', url, includeInRecording: false);
      final stored = model.database!.readSetting('overlayLayers') as List;
      expect(stored.single['content'], '');
      expect(stored.single['contentReference'], isA<String>());
      expect(stored.toString(), isNot(contains('sensitive-value')));
      expect(stored.toString(), isNot(contains('widgets.example.invalid')));
      expect(engine.applied.single['url'], url);
      expect(model.overlayLayers.single['content'], url);
      expect(secrets.values.values, contains(url));
    },
  );
  test(
    'a rejected native update preserves the previous protected URL and saved layer',
    () async {
      const first = 'https://widgets.example.invalid/one?token=first-fixture';
      await model.applyOverlay('browser', first, includeInRecording: false);
      final before = model.database!.readSetting('overlayLayers').toString();
      final id = model.overlayLayers.single['id'] as String;
      engine.fail = true;
      await expectLater(
        model.applyOverlay(
          'browser',
          'https://widgets.example.invalid/two?token=second-fixture',
          layerId: id,
          includeInRecording: false,
        ),
        throwsStateError,
      );
      expect(model.database!.readSetting('overlayLayers').toString(), before);
      expect(model.overlayLayers.single['content'], first);
      expect(engine.applied.single['url'], first);
    },
  );
}
