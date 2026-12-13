import 'dart:io';
import 'package:studio_media/studio_media.dart';
import 'package:studio_media/src/process_priority.dart';
import 'package:test/test.dart';

void main() {
  late Process child;
  setUp(() async {
    child = await Process.start('ffmpeg', ['-version']);
    child.stdout.drain<void>();
    child.stderr.drain<void>();
  });
  tearDown(() async {
    await child.exitCode;
  });
  test(
    'only the spawned child PID is opened with minimal noninherited rights; readback and close are observed',
    () {
      final api = _Api();
      final result = applyBelowNormalToChild(child, api);
      expect(api.processId, child.pid);
      expect(api.access, 0x1200);
      expect(api.inherited, false);
      expect(api.requestedPriority, 0x4000);
      expect(result.lowered, true);
      expect(result.observedPriorityClass, 0x4000);
      expect(result.handleClosed, true);
      expect(api.closed, [47]);
    },
  );
  test(
    'permission denial never attempts priority changes or closes a null handle',
    () {
      final api = _Api()..handle = 0;
      final result = applyBelowNormalToChild(child, api);
      expect(result.outcome, MediaPriorityOutcome.denied);
      expect(result.win32Error, 5);
      expect(api.requestedPriority, isNull);
      expect(api.closed, isEmpty);
    },
  );
  test(
    'set failure and thrown binding errors still close the acquired handle',
    () {
      final denied = _Api()..setSucceeds = false;
      final result = applyBelowNormalToChild(child, denied);
      expect(result.lowered, false);
      expect(result.win32Error, 5);
      expect(denied.closed, [47]);
      final broken = _Api()..throwDuringReadback = true;
      expect(
        applyBelowNormalToChild(child, broken).outcome,
        MediaPriorityOutcome.unavailable,
      );
      expect(broken.closed, [47]);
    },
  );
  test(
    'an exited child is not modified and an unexpected readback is not called verified',
    () {
      final exited = _Api()..code = 0;
      expect(
        applyBelowNormalToChild(child, exited).outcome,
        MediaPriorityOutcome.alreadyExited,
      );
      expect(exited.requestedPriority, isNull);
      expect(exited.closed, [47]);
      final changed = _Api()..observedPriority = 0x20;
      final result = applyBelowNormalToChild(child, changed);
      expect(result.lowered, false);
      expect(result.outcome, MediaPriorityOutcome.unverified);
      expect(result.observedPriorityClass, 0x20);
      expect(changed.closed, [47]);
    },
  );
  test(
    'priority limitations do not fail real media commands and diagnostic reflects actual platform',
    () async {
      final observations = <MediaPriorityResult>[];
      final text = await const MediaToolchain().run('ffmpeg', [
        '-version',
      ], onPriorityResult: observations.add);
      expect(text, contains('ffmpeg version'));
      expect(observations, hasLength(1));
      if (!Platform.isWindows)
        expect(observations.single.outcome, MediaPriorityOutcome.notApplicable);
    },
  );
  test(
    'Windows native bindings lower and read back a live owned media child',
    () async {
      final active = await Process.start('ffmpeg', [
        '-nostdin',
        '-v',
        'error',
        '-f',
        'lavfi',
        '-i',
        'testsrc2=size=160x90:rate=30',
        '-t',
        '1000000',
        '-f',
        'null',
        '-',
      ]);
      active.stdout.drain<void>();
      active.stderr.drain<void>();
      try {
        final result = lowerMediaChildPriority(active);
        expect(result.processId, active.pid);
        expect(result.lowered, true);
        expect(result.observedPriorityClass, 0x4000);
        expect(result.handleClosed, true);
      } finally {
        active.kill();
        await active.exitCode;
      }
    },
    skip: !Platform.isWindows,
  );
}

/// Test-only API fault injection; production always loads the real Windows API.
final class _Api implements ChildProcessPriorityApi {
  int handle = 47, code = 259, observedPriority = 0x4000;
  bool setSucceeds = true, throwDuringReadback = false;
  int? processId, access, requestedPriority;
  bool? inherited;
  final closed = <int>[];
  @override
  int openProcess(int access, bool inheritHandle, int processId) {
    this.access = access;
    inherited = inheritHandle;
    this.processId = processId;
    return handle;
  }

  @override
  int? exitCode(int handle) => code;
  @override
  bool setPriority(int handle, int priorityClass) {
    requestedPriority = priorityClass;
    return setSucceeds;
  }

  @override
  int priorityClass(int handle) {
    if (throwDuringReadback) throw StateError('Injected API failure');
    return observedPriority;
  }

  @override
  int lastError() => 5;
  @override
  bool closeHandle(int handle) {
    closed.add(handle);
    return true;
  }
}
