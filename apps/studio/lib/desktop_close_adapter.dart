import 'dart:async';

import 'package:studio_core/studio_core.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';

import 'desktop_close.dart';
import 'workspace_controller.dart';

/// Actual engine state and explicit actions for the Windows window close guard.
/// Installing this adapter never prepares hardware or requests permissions.
DesktopCloseCallbacks desktopCloseCallbacks(WorkspaceController model) {
  Future<EngineSnapshot?> actualEngine() async {
    final recorder = model.recorder;
    if (recorder == null) return null;
    final engine = recorder.engine;
    if (engine is WindowsRecordingEngine && !engine.hasClient) {
      if (!await engine.isPrepared()) {
        return null; // First-run, never installed.
      }
      await recorder.recover();
    }
    return engine.snapshot();
  }

  return DesktopCloseCallbacks(
    isBusy: () => model.loading || model.busy || model.streamingBusy,
    readState: () async {
      final actual = await actualEngine();
      final stream = await model.broadcast?.snapshot();
      return DesktopCloseState(
        recording: actual?.recording == true,
        streaming: actual?.streaming == true || stream?.active == true,
        hasPendingTransfers: model.hasPendingSharing,
        exporting: model.exportPhase != null,
      );
    },
    stopRecording: () async {
      if ((await actualEngine())?.recording == true) {
        await model.recorder!.recover();
        await model.stop();
        if ((await actualEngine())?.recording == true) {
          throw StateError('Recording could not be confirmed stopped.');
        }
      }
    },
    stopStreaming: () async {
      final session = model.broadcast;
      if (session != null) {
        await session.stop(); // Explicit stop cancels reconnect intent as well.
      } else {
        final engine = model.recorder?.engine;
        if (engine is WindowsRecordingEngine) await engine.stopStream();
      }
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while ((await actualEngine())?.streaming == true) {
        if (DateTime.now().isAfter(deadline)) {
          throw StateError('Livestreaming could not be confirmed stopped.');
        }
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
    },
    closeIdleEngine: () async {
      final engine = model.recorder?.engine;
      if (engine is! WindowsRecordingEngine) return true;
      if (!engine.hasClient && !await engine.isPrepared()) return true;
      // Clear an idle stream controller's pending retries before closing OBS.
      await model.broadcast?.stop();
      return engine.closeIfIdle();
    },
    shutdown:
        model.shutdown, // Independent native outputs survive background choice.
  );
}
