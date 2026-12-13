import 'dart:ffi';
import 'dart:io';
import 'package:ffi/ffi.dart';

const _processSetInformation = 0x0200;
const _processQueryLimitedInformation = 0x1000;
const _belowNormalPriorityClass = 0x00004000;
const _stillActive = 259;

enum MediaPriorityOutcome {
  notApplicable,
  applied,
  unavailable,
  denied,
  alreadyExited,
  unverified,
}

/// Describes observed OS results. A successful call is never described as a
/// measured recording-performance improvement or physical-hardware validation.
final class MediaPriorityResult {
  const MediaPriorityResult({
    required this.processId,
    required this.outcome,
    this.observedPriorityClass,
    this.win32Error,
    this.handleClosed,
  });
  final int processId;
  final MediaPriorityOutcome outcome;
  final int? observedPriorityClass, win32Error;
  final bool? handleClosed;
  bool get lowered => outcome == MediaPriorityOutcome.applied;
}

/// Testable handle lifetime boundary; implementations do not enumerate processes.
abstract interface class ChildProcessPriorityApi {
  int openProcess(int access, bool inheritHandle, int processId);
  int? exitCode(int handle);
  bool setPriority(int handle, int priorityClass);
  int priorityClass(int handle);
  int lastError();
  bool closeHandle(int handle);
}

/// Only accepts a Process returned by the caller's own Process.start. No PID,
/// process-name search, OBS handle or parent-process priority is accepted here.
MediaPriorityResult lowerMediaChildPriority(Process child) {
  if (!Platform.isWindows)
    return MediaPriorityResult(
      processId: child.pid,
      outcome: MediaPriorityOutcome.notApplicable,
    );
  try {
    return applyBelowNormalToChild(child, _WindowsPriorityApi());
  } catch (_) {
    return MediaPriorityResult(
      processId: child.pid,
      outcome: MediaPriorityOutcome.unavailable,
    );
  }
}

/// Separated for platform-neutral failure/handle-cleanup tests. Production uses
/// lowerMediaChildPriority, which constructs the documented Windows bindings.
MediaPriorityResult applyBelowNormalToChild(
  Process child,
  ChildProcessPriorityApi api,
) {
  var handle = 0;
  bool? closed;
  var outcome = MediaPriorityOutcome.unavailable;
  int? observed, error;
  try {
    handle = api.openProcess(
      _processSetInformation | _processQueryLimitedInformation,
      false,
      child.pid,
    );
    if (handle == 0) {
      outcome = MediaPriorityOutcome.denied;
      error = api.lastError();
    } else {
      final exitCode = api.exitCode(handle);
      if (exitCode == null) {
        outcome = MediaPriorityOutcome.unavailable;
        error = api.lastError();
      } else if (exitCode != _stillActive) {
        outcome = MediaPriorityOutcome.alreadyExited;
      } else if (!api.setPriority(handle, _belowNormalPriorityClass)) {
        outcome = MediaPriorityOutcome.denied;
        error = api.lastError();
      } else {
        observed = api.priorityClass(handle);
        if (observed == _belowNormalPriorityClass) {
          outcome = MediaPriorityOutcome.applied;
        } else {
          outcome = MediaPriorityOutcome.unverified;
          if (observed == 0) error = api.lastError();
        }
      }
    }
  } catch (_) {
    outcome = MediaPriorityOutcome.unavailable;
  } finally {
    if (handle != 0) {
      try {
        closed = api.closeHandle(handle);
      } catch (_) {
        closed = false;
      }
    }
  }
  return MediaPriorityResult(
    processId: child.pid,
    outcome: outcome,
    observedPriorityClass: observed,
    win32Error: error,
    handleClosed: closed,
  );
}

final class _WindowsPriorityApi implements ChildProcessPriorityApi {
  _WindowsPriorityApi() {
    final kernel = DynamicLibrary.open('kernel32.dll');
    _open = kernel
        .lookupFunction<
          Pointer<Void> Function(Uint32, Int32, Uint32),
          Pointer<Void> Function(int, int, int)
        >('OpenProcess');
    _exit = kernel
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Uint32>),
          int Function(Pointer<Void>, Pointer<Uint32>)
        >('GetExitCodeProcess');
    _set = kernel
        .lookupFunction<
          Int32 Function(Pointer<Void>, Uint32),
          int Function(Pointer<Void>, int)
        >('SetPriorityClass');
    _get = kernel
        .lookupFunction<
          Uint32 Function(Pointer<Void>),
          int Function(Pointer<Void>)
        >('GetPriorityClass');
    _error = kernel.lookupFunction<Uint32 Function(), int Function()>(
      'GetLastError',
    );
    _close = kernel
        .lookupFunction<
          Int32 Function(Pointer<Void>),
          int Function(Pointer<Void>)
        >('CloseHandle');
  }
  late final Pointer<Void> Function(int, int, int) _open;
  late final int Function(Pointer<Void>, Pointer<Uint32>) _exit;
  late final int Function(Pointer<Void>, int) _set;
  late final int Function(Pointer<Void>) _get, _close;
  late final int Function() _error;
  int? _savedExitError;
  @override
  int openProcess(int access, bool inheritHandle, int processId) =>
      _open(access, inheritHandle ? 1 : 0, processId).address;
  @override
  int? exitCode(int handle) {
    final value = calloc<Uint32>();
    try {
      if (_exit(Pointer<Void>.fromAddress(handle), value) != 0)
        return value.value;
      _savedExitError =
          _error(); // Preserve before allocator cleanup may call Win32.
      return null;
    } finally {
      calloc.free(value);
    }
  }

  @override
  bool setPriority(int handle, int priorityClass) =>
      _set(Pointer<Void>.fromAddress(handle), priorityClass) != 0;
  @override
  int priorityClass(int handle) => _get(Pointer<Void>.fromAddress(handle));
  @override
  int lastError() => _savedExitError ?? _error();
  @override
  bool closeHandle(int handle) =>
      _close(Pointer<Void>.fromAddress(handle)) != 0;
}
