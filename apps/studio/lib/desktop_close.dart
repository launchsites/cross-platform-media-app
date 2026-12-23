// The upstream 0.7.2 compatibility API is intentionally pinned for its tested
// synchronous setPreventClose/WindowListener semantics. Migrate explicitly when
// changing that dependency; never silently replace its native close veto.
// ignore_for_file: deprecated_member_use

import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
// This pinned package documents its WindowListener compatibility API here.
import 'package:window_manager/legacy.dart' as desktop;

import 'branding.dart';

enum DesktopCloseChoice { keepOpen, stopAndClose, continueInBackground, close }

enum DesktopCloseOutcome { keptOpen, closed }

/// Actual output state, queried after any in-flight start/initialisation settles.
/// [hasPendingTransfers] includes queued work, not just currently moving bytes.
class DesktopCloseState {
  final bool recording;
  final bool streaming;
  final bool hasPendingTransfers;
  final bool exporting;

  const DesktopCloseState({
    required this.recording,
    required this.streaming,
    this.hasPendingTransfers = false,
    this.exporting = false,
  });

  bool get hasActiveOutputs => recording || streaming;
  bool get needsDecision =>
      hasActiveOutputs || hasPendingTransfers || exporting;
}

/// The app adapter must read actual engine state and use explicit stop methods.
/// Neither a cached UI flag nor a record/stream toggle is a safe substitute.
class DesktopCloseCallbacks {
  final bool Function() isBusy;
  final Future<DesktopCloseState> Function() readState;
  final Future<void> Function() stopRecording;
  final Future<void> Function() stopStreaming;
  final Future<bool> Function() closeIdleEngine;
  final Future<void> Function() shutdown;

  /// Disables new UI operations for the entire close decision and finalisation.
  /// Do not include this flag itself in [isBusy], which waits for existing work.
  final ValueChanged<bool>? onClosingChanged;

  const DesktopCloseCallbacks({
    required this.isBusy,
    required this.readState,
    required this.stopRecording,
    required this.stopStreaming,
    required this.closeIdleEngine,
    required this.shutdown,
    this.onClosingChanged,
  });
}

abstract interface class DesktopWindowPort {
  Future<void> initialize();
  Future<void> preventClose(bool value);
  void listen(VoidCallback onClose);
  void unlisten();
  Future<void> destroy();
}

/// The compatibility layer cancels the native request before invoking this
/// listener. Async dialogs never need to race the host's window destruction.
class WindowsDesktopWindowPort
    with desktop.WindowListener
    implements DesktopWindowPort {
  VoidCallback? _onClose;

  @override
  Future<void> initialize() async {
    await desktop.windowManager.ensureInitialized();
    if (await desktop.windowManager.getId() <= 0) {
      throw StateError('The main app window is unavailable.');
    }
  }

  @override
  Future<void> preventClose(bool value) =>
      desktop.windowManager.setPreventClose(value);
  @override
  void listen(VoidCallback onClose) {
    _onClose = onClose;
    desktop.windowManager.addListener(this);
  }

  @override
  void onWindowClose() => _onClose?.call();
  @override
  void unlisten() {
    desktop.windowManager.removeListener(this);
    _onClose = null;
  }

  @override
  Future<void> destroy() => desktop.windowManager.destroy();
}

/// Coordinates a graceful user-requested close. Crashes never invoke this path:
/// the independent native engine therefore continues to preserve active output.
class DesktopCloseCoordinator {
  final DesktopWindowPort window;
  final DesktopCloseCallbacks callbacks;
  final Future<DesktopCloseChoice> Function(DesktopCloseState) choose;
  final Future<void> Function(String) inform;
  final Duration busyWait;
  final Duration stateTimeout;
  final Duration pollInterval;
  Future<DesktopCloseOutcome>? _request;
  bool _installed = false;
  bool _disposed = false;
  bool _closed = false;

  DesktopCloseCoordinator({
    required this.window,
    required this.callbacks,
    required this.choose,
    required this.inform,
    this.busyWait = const Duration(seconds: 5),
    this.stateTimeout = const Duration(seconds: 5),
    this.pollInterval = const Duration(milliseconds: 50),
  });

  Future<void> install() async {
    if (_installed || _disposed) return;
    await window.initialize();
    if (_disposed) return;
    // Register before setting the veto: no close event is left without a handler.
    window.listen(() => unawaited(requestClose()));
    try {
      await window.preventClose(true);
      _installed = true;
    } catch (_) {
      window.unlisten();
      rethrow;
    }
  }

  Future<DesktopCloseOutcome> requestClose() {
    if (_closed) return Future.value(DesktopCloseOutcome.closed);
    if (_disposed) return Future.value(DesktopCloseOutcome.keptOpen);
    return _request ??= _run().whenComplete(() => _request = null);
  }

  Future<void> _waitUntilSettled() async {
    final watch = Stopwatch()..start();
    while (callbacks.isBusy()) {
      if (watch.elapsed >= busyWait) {
        throw const _CloseRefused(
          'Your equipment is still being prepared or a recording control is finishing. Keep the app open and try closing again when it is ready.',
        );
      }
      await Future<void>.delayed(pollInterval);
      if (_disposed) {
        throw const _CloseRefused('The window is no longer ready.');
      }
    }
  }

  Future<DesktopCloseState> _state() async {
    await _waitUntilSettled();
    final actual = await callbacks.readState().timeout(stateTimeout);
    if (callbacks.isBusy()) {
      // A start raced the status request. Wait for its acknowledgement and query
      // again; never infer that an in-flight start failed from the old status.
      await _waitUntilSettled();
      return callbacks.readState().timeout(stateTimeout);
    }
    return actual;
  }

  Future<DesktopCloseOutcome> _run() async {
    callbacks.onClosingChanged?.call(true);
    try {
      var actual = await _state();
      while (!_disposed) {
        final decision = actual.needsDecision
            ? await choose(actual)
            : DesktopCloseChoice.close;
        if (decision == DesktopCloseChoice.keepOpen || _disposed) {
          return DesktopCloseOutcome.keptOpen;
        }
        final latest = await _state();
        if (latest.recording != actual.recording ||
            latest.streaming != actual.streaming ||
            (!actual.hasPendingTransfers && latest.hasPendingTransfers) ||
            (!actual.exporting && latest.exporting)) {
          // Consent covers only the outputs/work shown in the decision dialog.
          actual = latest;
          continue;
        }
        actual = latest;
        if (decision == DesktopCloseChoice.close && actual.hasActiveOutputs) {
          // Programmatic callers cannot smuggle active outputs through the idle
          // close action. Only the explicit background or stop choice permits it.
          return DesktopCloseOutcome.keptOpen;
        }
        if (decision == DesktopCloseChoice.stopAndClose) {
          Object? stopError;
          if (actual.recording) {
            try {
              await callbacks.stopRecording();
            } catch (e) {
              stopError = e;
            }
          }
          if (actual.streaming) {
            try {
              await callbacks.stopStreaming();
            } catch (e) {
              stopError = e;
            }
          }
          actual = await _state();
          if (stopError != null || actual.hasActiveOutputs) {
            throw const _CloseRefused(
              'Recording or streaming could not be confirmed stopped. The app has stayed open so you can check it. Existing footage has been kept.',
            );
          }
        }
        if (!actual.hasActiveOutputs && !await callbacks.closeIdleEngine()) {
          throw const _CloseRefused(
            'The app stayed open because OBS did not close. Check for a recording, stream or open dialog in OBS, then try again.',
          );
        }
        // This cancels/requeues transfers and exports, drains saved segment
        // ingestion and releases clients. It must never stop active outputs.
        // No timeout/force-exit races durable writes or native file finalisation.
        await callbacks.shutdown();
        await window.destroy();
        _closed = true;
        return DesktopCloseOutcome.closed;
      }
    } catch (e) {
      if (!_disposed) {
        await inform(
          e is _CloseRefused
              ? e.message
              : 'The app could not close safely. It has stayed open so you can check your equipment and saved footage.',
        );
      }
    } finally {
      callbacks.onClosingChanged?.call(false);
    }
    return DesktopCloseOutcome.keptOpen;
  }

  /// Does not stop output, release the native veto, or force-close the window.
  void dispose() {
    _disposed = true;
    if (_installed) window.unlisten();
  }
}

class _CloseRefused implements Exception {
  final String message;
  const _CloseRefused(this.message);
}

/// Place under MaterialApp (for dialogs), above the shell. It is inert on iPad.
/// Root owns the callbacks so native media and lifecycle state stay out of UI.
class DesktopCloseGuard extends StatefulWidget {
  final DesktopCloseCallbacks callbacks;
  final Widget child;
  final bool? enabled;
  final DesktopWindowPort? window;

  const DesktopCloseGuard({
    super.key,
    required this.callbacks,
    required this.child,
    this.enabled,
    this.window,
  });

  @override
  State<DesktopCloseGuard> createState() => _DesktopCloseGuardState();
}

class _DesktopCloseGuardState extends State<DesktopCloseGuard> {
  DesktopCloseCoordinator? _coordinator;
  bool _closing = false;

  @override
  void initState() {
    super.initState();
    if (widget.enabled ?? Platform.isWindows) {
      _coordinator = DesktopCloseCoordinator(
        window: widget.window ?? WindowsDesktopWindowPort(),
        callbacks: DesktopCloseCallbacks(
          isBusy: () => widget.callbacks.isBusy(),
          readState: () => widget.callbacks.readState(),
          stopRecording: () => widget.callbacks.stopRecording(),
          stopStreaming: () => widget.callbacks.stopStreaming(),
          closeIdleEngine: () => widget.callbacks.closeIdleEngine(),
          shutdown: () => widget.callbacks.shutdown(),
          onClosingChanged: (value) {
            if (mounted) setState(() => _closing = value);
            widget.callbacks.onClosingChanged?.call(value);
          },
        ),
        choose: _choose,
        inform: _inform,
      );
      unawaited(
        _coordinator!.install().catchError((Object _) async {
          // A platform failure is visible and never substitutes a fake veto.
          if (mounted) {
            await _inform(
              'Close protection could not start. Stop recording and streaming before closing this window.',
            );
          }
        }),
      );
    }
  }

  Future<void> _inform(String message) async {
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (context) => AlertDialog(
        title: const Text('Keep the app open'),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  Future<DesktopCloseChoice> _choose(DesktopCloseState state) async {
    if (!mounted) return DesktopCloseChoice.keepOpen;
    return await showDialog<DesktopCloseChoice>(
          context: context,
          barrierDismissible: false,
          builder: (context) => AlertDialog(
            title: Text(
              state.hasActiveOutputs
                  ? 'Before you close'
                  : 'Close ${Brand.name}?',
            ),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (state.hasActiveOutputs) ...[
                    Text(
                      state.recording && state.streaming
                          ? 'Recording and livestreaming are still running.'
                          : state.recording
                          ? 'Your recording is still running.'
                          : 'Your livestream is still running.',
                    ),
                    const SizedBox(height: 12),
                    Text(
                      'Stop before closing, or leave the recording engine running in the background. Reopen ${Brand.name} to stop it. Completed footage stays on this computer. Automatic sharing pauses until you reopen the app.',
                    ),
                  ],
                  if (state.hasPendingTransfers) ...[
                    const SizedBox(height: 12),
                    const Text(
                      'Transfer work pauses when you close. Pending jobs remain queued for the next launch.',
                    ),
                  ],
                  if (state.exporting) ...[
                    const SizedBox(height: 12),
                    const Text(
                      'Editing preparation will be cancelled. Choose Prepare for editing again after reopening. Your original recordings are kept.',
                    ),
                  ],
                ],
              ),
            ),
            actions: [
              TextButton(
                autofocus: true,
                onPressed: () =>
                    Navigator.of(context).pop(DesktopCloseChoice.keepOpen),
                child: const Text('Keep open'),
              ),
              if (state.hasActiveOutputs)
                TextButton(
                  onPressed: () => Navigator.of(
                    context,
                  ).pop(DesktopCloseChoice.continueInBackground),
                  child: const Text('Continue in background'),
                ),
              FilledButton(
                onPressed: () => Navigator.of(context).pop(
                  state.hasActiveOutputs
                      ? DesktopCloseChoice.stopAndClose
                      : DesktopCloseChoice.close,
                ),
                child: Text(
                  state.recording
                      ? 'Stop, save and close'
                      : state.streaming
                      ? 'Stop streaming and close'
                      : 'Close app',
                ),
              ),
            ],
          ),
        ) ??
        DesktopCloseChoice.keepOpen;
  }

  @override
  void dispose() {
    _coordinator?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_closing,
    child: Stack(
      children: [
        ExcludeFocus(excluding: _closing, child: widget.child),
        if (_closing)
          Positioned.fill(
            child: AbsorbPointer(
              child: ColoredBox(
                color: const Color(0x66000000),
                child: Center(
                  child: Semantics(
                    liveRegion: true,
                    child: Card(
                      child: Padding(
                        padding: const EdgeInsets.all(24),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: const [
                            CircularProgressIndicator(),
                            SizedBox(height: 16),
                            Text('Preparing to close…'),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    ),
  );
}
