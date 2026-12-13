import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/export_sessions.dart';
import 'package:studio_database/studio_database.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;

void main() {
  final origin = DateTime.utc(2026, 12, 2, 16);
  late Map<String, List<SegmentRecord>> media;
  RecordingRecord recording(
    String id,
    int startSeconds,
    int durationSeconds, {
    int? provisionalEndSeconds,
    String workspace = 'friends',
    String status = 'completed',
  }) {
    final started = origin.add(Duration(seconds: startSeconds));
    media[id] = [
      SegmentRecord(
        id: '$id-0',
        recordingId: id,
        sequence: 0,
        path: p.join(Directory.systemTemp.path, '$id.mp4'),
        startOffsetUs: 0,
        endOffsetUs: durationSeconds * 1000000,
        sizeBytes: 1,
        sha256: 'a' * 64,
      ),
    ];
    return RecordingRecord(
      id: id,
      workspaceId: workspace,
      creatorName: 'Player $id',
      sourceName: 'Gameplay',
      startUtc: started,
      endUtc: origin.add(
        Duration(
          seconds: provisionalEndSeconds ?? startSeconds + durationSeconds,
        ),
      ),
      status: status,
      expectedSegmentCount: 1,
      captureComplete: true,
    );
  }

  List<ExportSession> group(
    List<RecordingRecord> recordings, {
    Duration tolerance = Duration.zero,
    tz.Location? timezone,
  }) => groupExportSessions(
    recordings,
    segmentsFor: (id) => media[id]!,
    timezone: timezone ?? tz.UTC,
    touchingTolerance: tolerance,
  );
  setUpAll(tzdata.initializeTimeZones);
  setUp(() {
    media = {};
  });

  test(
    'overlapping perspectives share a session while later same-day footage stays independent',
    () {
      final a = recording('a', 0, 10);
      final b = recording('b', 2, 10);
      final later = recording('later', 60, 10);
      final sessions = group([later, b, a]);
      expect(sessions, hasLength(2));
      expect(sessions.first.recordings.map((r) => r.id), ['a', 'b']);
      expect(sessions.first.startUtc, origin);
      expect(sessions.first.endUtc, origin.add(const Duration(seconds: 12)));
      expect(sessions.last.recordings.single.id, 'later');
      expect(sessions.map((s) => s.dateLabel).toSet(), hasLength(1));
      expect(sessions.first.folderLabel, '2026-12-02 Session 1 16-00');
      expect(sessions.last.folderLabel, '2026-12-02 Session 2 16-01');
    },
  );
  test(
    'transitive overlaps use the union end instead of only the previous camera',
    () {
      final a = recording('a', 0, 20);
      final b = recording('b', 2, 3);
      final c = recording('c', 18, 10);
      final result = group([c, b, a]);
      expect(result, hasLength(1));
      expect(result.single.endUtc, origin.add(const Duration(seconds: 28)));
    },
  );
  test(
    'UI finalization delay does not connect unrelated recording sessions',
    () {
      final a = recording('a', 0, 8, provisionalEndSeconds: 18);
      final b = recording('b', 10, 4);
      final result = group([a, b]);
      expect(result, hasLength(2));
      expect(result.first.endUtc, origin.add(const Duration(seconds: 8)));
    },
  );
  test(
    'exact touching is independent by default and opt-in jitter tolerance is bounded',
    () {
      final a = recording('a', 0, 8);
      final touching = recording('touching', 8, 3);
      expect(group([a, touching]), hasLength(2));
      expect(
        group([a, touching], tolerance: const Duration(milliseconds: 1)),
        hasLength(1),
      );
      final after = recording('after', 9, 3);
      expect(
        group([a, after], tolerance: const Duration(seconds: 1)),
        hasLength(1),
      );
      expect(
        () => group([a, after], tolerance: const Duration(milliseconds: 1001)),
        throwsArgumentError,
      );
    },
  );
  test(
    'workspace timezone labels follow the session start across midnight',
    () {
      final midnight = DateTime.utc(2026, 12, 3, 4, 59, 59);
      final a = recording('a', 0, 10);
      final b = recording('b', 2, 10);
      final changed = [
        a.copyWith(
          startUtc: midnight,
          endUtc: midnight.add(const Duration(seconds: 10)),
        ),
        b.copyWith(
          startUtc: midnight.add(const Duration(seconds: 2)),
          endUtc: midnight.add(const Duration(seconds: 12)),
        ),
      ];
      final result = group(
        changed,
        timezone: tz.getLocation('America/New_York'),
      );
      expect(result, hasLength(1));
      expect(result.single.dateLabel, '2026-12-02');
      expect(result.single.label, 'Session 1 · 23:59');
      expect(result.single.folderLabel, isNot(contains('/')));
      expect(result.single.folderLabel, isNot(contains(':')));
    },
  );
  test(
    'reordered or repeated selections produce a deterministic deduplicated timeline',
    () {
      final b = recording('b', 0, 10);
      final a = recording('a', 0, 10);
      expect(group([b, a, a]).single.recordings.map((r) => r.id), ['a', 'b']);
      expect(
        group([a, b]).single.folderLabel,
        group([b, a]).single.folderLabel,
      );
    },
  );
  test(
    'explicit salvage export retains interrupted status and uses contiguous saved parts',
    () {
      final measured = recording('salvaged', 0, 10, status: 'interrupted');
      final salvage = RecordingRecord(
        id: measured.id,
        workspaceId: measured.workspaceId,
        creatorName: measured.creatorName,
        sourceName: measured.sourceName,
        startUtc: measured.startUtc,
        status: 'interrupted',
      );
      final result = group([salvage]);
      expect(result.single.recordings.single.status, 'interrupted');
      expect(result.single.endUtc, origin.add(const Duration(seconds: 10)));
    },
  );

  test('active incomplete or mixed-workspace selections fail explicitly', () {
    final active = recording('active', 0, 10, status: 'recording');
    expect(() => group([active]), throwsStateError);
    final complete = recording('complete', 0, 10);
    final other = recording('other', 0, 10, workspace: 'different');
    expect(() => group([complete, other]), throwsArgumentError);
    final missing = complete.copyWith(expectedSegmentCount: 2);
    expect(() => group([missing]), throwsStateError);
    expect(group([]), isEmpty);
  });
}
