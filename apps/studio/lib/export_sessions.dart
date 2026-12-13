import 'package:studio_core/studio_core.dart';
import 'package:studio_database/studio_database.dart';
import 'package:timezone/timezone.dart' as tz;

/// One connected set of actual overlapping capture intervals. Files remain
/// separate perspectives; grouping does not concatenate independent recordings.
final class ExportSession {
  ExportSession._({
    required List<RecordingRecord> recordings,
    required this.startUtc,
    required this.endUtc,
    required this.dateLabel,
    required this.label,
    required this.folderLabel,
  }) : recordings = List.unmodifiable(recordings);
  final List<RecordingRecord> recordings;
  final DateTime startUtc, endUtc;

  /// Start date in the workspace timezone, including sessions crossing midnight.
  final String dateLabel;
  final String label;

  /// Safe single folder name: no separators, colons, user labels or device IDs.
  final String folderLabel;
}

/// Groups completed or explicitly selected salvaged recordings by actual overlap.
/// Uses segment offsets rather than a provisional UI stop/finalization time.
/// Legacy completed recordings with no expected count can still use their
/// contiguous validated segments; their clock accuracy remains unverified.
///
/// By default, exact touching and separate intervals remain independent. A caller
/// may explicitly permit a tolerance up to one second for measured clock jitter.
/// A shared calendar date alone never joins sessions.
List<ExportSession> groupExportSessions(
  List<RecordingRecord> recordings, {
  required List<SegmentRecord> Function(String recordingId) segmentsFor,
  required tz.Location timezone,
  Duration touchingTolerance = Duration.zero,
}) {
  if (touchingTolerance.isNegative ||
      touchingTolerance > const Duration(seconds: 1)) {
    throw ArgumentError(
      'Session touching tolerance must be between zero and one second.',
    );
  }
  if (recordings.length > 10000) {
    throw ArgumentError('Too many recordings selected for one export.');
  }
  if (recordings.isEmpty) return const [];
  final workspace = recordings.first.workspaceId;
  final unique = <String, _Interval>{};
  for (final recording in recordings) {
    if (recording.workspaceId != workspace) {
      throw ArgumentError('Choose recordings from one workspace.');
    }
    if (!{'completed', 'interrupted'}.contains(recording.status)) {
      throw StateError(
        'Wait for active recording to finish, or recover failed footage before exporting.',
      );
    }
    final parts = List<SegmentRecord>.of(segmentsFor(recording.id))
      ..sort((a, b) => a.sequence.compareTo(b.sequence));
    if (parts.isEmpty || parts.length > 10000) {
      throw StateError('A selected recording has no validated footage.');
    }
    var lastEnd = 0;
    for (var index = 0; index < parts.length; index++) {
      final part = parts[index];
      if (part.recordingId != recording.id ||
          part.sequence != index ||
          (part.startOffsetUs - lastEnd).abs() > 2000) {
        throw StateError(
          'A selected recording has missing or discontinuous parts.',
        );
      }
      lastEnd = part.endOffsetUs;
    }
    if (recording.captureComplete &&
        recording.expectedSegmentCount != parts.length) {
      throw StateError('A selected recording is still missing expected parts.');
    }
    final interval = _Interval(
      recording,
      recording.startUtc,
      recording.startUtc.add(Duration(microseconds: lastEnd)),
    );
    final previous = unique[recording.id];
    if (previous != null &&
        (previous.start != interval.start ||
            previous.end != interval.end ||
            previous.recording.creatorId != recording.creatorId ||
            previous.recording.creatorName != recording.creatorName ||
            previous.recording.sourceName != recording.sourceName)) {
      throw StateError(
        'Conflicting metadata uses the same recording identifier.',
      );
    }
    unique.putIfAbsent(recording.id, () => interval);
  }
  final intervals = unique.values.toList()
    ..sort((a, b) {
      final start = a.start.compareTo(b.start);
      if (start != 0) return start;
      final end = a.end.compareTo(b.end);
      return end != 0 ? end : a.recording.id.compareTo(b.recording.id);
    });
  final groups = <_Group>[];
  for (final interval in intervals) {
    final previous = groups.lastOrNull;
    final overlaps =
        previous != null &&
        (interval.start.isBefore(previous.end) ||
            (touchingTolerance > Duration.zero &&
                !interval.start.isAfter(previous.end.add(touchingTolerance))));
    if (!overlaps) {
      groups.add(_Group(interval));
      continue;
    }
    previous.items.add(interval);
    if (interval.end.isAfter(previous.end)) previous.end = interval.end;
  }
  final counts = <String, int>{};
  return List.unmodifiable(
    groups.map((group) {
      final start = group.items.first.start;
      final date = workspaceDate(start, timezone);
      final count = (counts[date] ?? 0) + 1;
      counts[date] = count;
      final local = tz.TZDateTime.from(start, timezone);
      final hour = local.hour.toString().padLeft(2, '0');
      final minute = local.minute.toString().padLeft(2, '0');
      return ExportSession._(
        recordings: group.items.map((v) => v.recording).toList(),
        startUtc: start,
        endUtc: group.end,
        dateLabel: date,
        label: 'Session $count · $hour:$minute',
        folderLabel: '$date Session $count $hour-$minute',
      );
    }),
  );
}

final class _Interval {
  const _Interval(this.recording, this.start, this.end);
  final RecordingRecord recording;
  final DateTime start, end;
}

final class _Group {
  _Group(_Interval first) : items = [first], end = first.end;
  final List<_Interval> items;
  DateTime end;
}
