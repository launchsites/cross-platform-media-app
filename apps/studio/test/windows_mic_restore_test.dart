import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_core/studio_core.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';
import 'package:studio_windows/studio_windows.dart';

void main() {
  for (final muted in [true, false]) {
    test(
      'refresh restores only the latest Windows mic (muted: $muted)',
      () async {
        final root = Directory.systemTemp.createTempSync('studio-mic-');
        addTearDown(() => root.deleteSync(recursive: true));
        final database = StudioDatabase.open(':memory:');
        addTearDown(database.close);
        final engine = _MicEngine(root.path);
        final model = WorkspaceController()
          ..database = database
          ..recorder = (RecordingController(engine)..phase = CapturePhase.ready)
          ..loading = false;
        addTearDown(model.dispose);
        database.writeSetting('sourceId', 'screen');
        database.writeSetting('audioInputId', 'old');
        await model.chooseAudio('microphone', {'id': 'new', 'name': 'Headset'});
        if (muted) await model.enableAudio('microphone', false);
        engine.selections.clear();
        await model.refreshSources();
        expect(engine.selections, [('new', muted)]);
        expect(model.audioEnabled['microphone'], !muted);
        expect(model.audioNames['microphone'], 'Headset');
        expect(database.readSetting('audio.microphone'), {
          'id': 'new',
          'name': 'Headset',
          'enabled': !muted,
        });
      },
    );
  }
}

class _MicEngine extends WindowsRecordingEngine {
  _MicEngine(String root)
    : super(
        ManagedObs(
          rootDirectory: '$root/engine',
          launcherScript: '$root/windows-engine.ps1',
        ),
      );
  final selections = <(String, bool)>[];
  @override
  Future<void> setSegmentDuration(Duration duration) async {}
  @override
  Future<List<CaptureSource>> sources({
    bool includeTestCameras = false,
  }) async => const [
    CaptureSource(id: 'screen', name: 'Screen', kind: SourceKind.display),
  ];
  @override
  Future<void> selectSource(
    CaptureSource source, {
    CaptureFormat? format,
    double? fps,
  }) async {}
  @override
  Future<List<Map<String, dynamic>>> audioChoices(String slot) async => [
    {'id': 'old', 'name': 'Old microphone'},
    {'id': 'new', 'name': 'Headset'},
  ];
  @override
  Future<void> chooseAudio(String id) async => selections.add((id, false));
  @override
  Future<void> restoreMutedAudio(String id) async => selections.add((id, true));
  @override
  Future<void> setAudioEnabled(String slot, bool value) async {}
}
