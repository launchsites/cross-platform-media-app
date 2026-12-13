import 'dart:async';
import 'package:studio_core/studio_core.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

class TestEngine implements RecordingEngine {
  bool recording = false, failStart = false;
  int starts = 0, stops = 0;
  Completer<void>? gate;
  @override
  Stream<EngineEvent> get events => const Stream.empty();
  @override
  bool get supportsStreaming => false;
  @override
  Future<void> connect() async {}
  @override
  Future<void> dispose() async {}
  @override
  Future<List<CaptureSource>> sources({
    bool includeTestCameras = false,
  }) async => [];
  @override
  Future<void> selectSource(
    CaptureSource source, {
    CaptureFormat? format,
    double? fps,
  }) async {}
  @override
  Future<EngineSnapshot> snapshot() async =>
      EngineSnapshot(connected: true, recording: recording);
  @override
  Future<void> start(String id) async {
    starts++;
    await gate?.future;
    if (failStart) throw StateError('injected');
    recording = true;
  }

  @override
  Future<void> stop() async {
    stops++;
    recording = false;
  }
}

void main() {
  const source = CaptureSource(
    id: 'stable-id',
    name: 'Game',
    kind: SourceKind.game,
  );
  test(
    'source is required and recovery preserves an existing recording',
    () async {
      final e = TestEngine();
      final c = RecordingController(e);
      await c.recover();
      await expectLater(c.start('a'), throwsStateError);
      e.recording = true;
      await c.recover();
      expect(c.phase, CapturePhase.recording);
      expect(e.starts, 0);
      await c.stop();
      expect(e.stops, 1);
      await c.dispose();
    },
  );
  test('double click cannot dispatch a second start', () async {
    final e = TestEngine()..gate = Completer<void>();
    final c = RecordingController(e);
    await c.recover();
    await c.select(source);
    final start = c.start('a');
    await Future<void>.delayed(Duration.zero);
    await expectLater(c.start('b'), throwsStateError);
    e.gate!.complete();
    await start;
    expect(e.starts, 1);
    await c.dispose();
  });
  test(
    'a recording that becomes active before start is recovered without a new UUID start',
    () async {
      final engine = TestEngine();
      final controller = RecordingController(engine);
      await controller.recover();
      await controller.select(source);
      engine.recording = true;
      await expectLater(
        controller.start('fresh-pending-recording'),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('no new recording'),
          ),
        ),
      );
      expect(engine.starts, 0);
      expect(engine.stops, 0);
      expect(engine.recording, isTrue);
      expect(controller.phase, CapturePhase.recording);
      expect(controller.state.recording, isTrue);
      await controller.stop();
      expect(engine.stops, 1);
      await controller.dispose();
    },
  );

  test('ambiguous failure is reconciled without replay', () async {
    final e = TestEngine()..failStart = true;
    final c = RecordingController(e);
    await c.recover();
    await c.select(source);
    await expectLater(c.start('a'), throwsStateError);
    expect(c.phase, CapturePhase.interrupted);
    e.recording = true;
    await c.recover();
    expect(c.phase, CapturePhase.recording);
    expect(e.starts, 1);
    await c.dispose();
  });
  test('workspace date respects timezone and start date across midnight', () {
    tzdata.initializeTimeZones();
    final zone = tz.getLocation('America/Los_Angeles');
    expect(workspaceDate(DateTime.utc(2026, 12, 2, 3), zone), '2026-12-01');
    expect(workspaceDate(DateTime.utc(2026, 11, 1, 9, 30), zone), '2026-11-01');
  });
  test('clock alignment preserves uncertainty', () {
    final a = AlignmentEstimate.fromClocks(
      originUtc: DateTime.utc(2026),
      captureUtc: DateTime.utc(2026).add(const Duration(seconds: 2)),
      uncertainty: const Duration(milliseconds: 200),
    );
    expect(a.offset, const Duration(seconds: 2));
    expect(a.frameAccurate, false);
  });
}
