import 'dart:io';
import 'clock_correction.dart';

/// The engine, not the exporter, is responsible for marking a segment closed.
final class MediaSegment {
  const MediaSegment({
    required this.path,
    required this.sequence,
    required this.closed,
  });
  final String path;
  final int sequence;
  final bool closed;
}

final class ExportRecording {
  ExportRecording({
    required this.id,
    required this.creatorDisplayName,
    required this.startUtc,
    required List<MediaSegment> segments,
    this.audioTrackNames = const {},
    this.manualOffset = Duration.zero,
    this.timingUncertainty,
    this.measuredClockDriftPpm,
    this.clockDriftConfidence,
    this.driftMeasurementInterval,
    this.applyMeasuredClockDrift = true,
    this.clockDriftAnchor = Duration.zero,
  }) : segments = List.unmodifiable(segments) {
    if (clockDriftAnchor.isNegative)
      throw ArgumentError('The clock drift anchor cannot be negative.');
    if ((measuredClockDriftPpm != null && !measuredClockDriftPpm!.isFinite) ||
        (clockDriftConfidence != null &&
            (!clockDriftConfidence!.isFinite ||
                clockDriftConfidence! < 0 ||
                clockDriftConfidence! > 1)) ||
        (driftMeasurementInterval != null &&
            driftMeasurementInterval!.isNegative)) {
      throw ArgumentError(
        'Clock drift evidence must contain finite, valid measurements.',
      );
    }
    if (id.isEmpty || !startUtc.isUtc || segments.isEmpty) {
      throw ArgumentError(
        'An ID, UTC capture start and segments are required.',
      );
    }
  }
  final String id;
  final String creatorDisplayName;

  /// First media presentation time translated to UTC, not the Record click time.
  final DateTime startUtc;
  final List<MediaSegment> segments;

  /// Zero-based audio-stream index to human-readable track name.
  final Map<int, String> audioTrackNames;
  final Duration manualOffset;

  /// Null means unknown. UTC agreement alone never establishes frame accuracy.
  final Duration? timingUncertainty;

  /// Eligible bounded observations may retime both audio and video. The user can
  /// disable correction independently of their constant manual adjustment.
  final double? measuredClockDriftPpm;
  final double? clockDriftConfidence;
  final Duration? driftMeasurementInterval;
  final bool applyMeasuredClockDrift;
  final Duration clockDriftAnchor;
  ClockCorrection get clockCorrection => ClockCorrection.fromMeasurement(
    enabled: applyMeasuredClockDrift,
    partsPerMillion: measuredClockDriftPpm,
    confidence: clockDriftConfidence,
    interval: driftMeasurementInterval,
    anchor: clockDriftAnchor,
  );
  DateTime get adjustedStart => startUtc.add(manualOffset);
  DateTime get correctedStart => adjustedStart.add(clockCorrection.epochShift);
}

final class ExportRequest {
  ExportRequest({
    required this.destinationDirectory,
    required List<ExportRecording> recordings,
    this.validateFullDecode = true,
    this.exportId,
    this.resumeInterrupted = true,
  }) : recordings = List.unmodifiable(recordings) {
    if (recordings.isEmpty)
      throw ArgumentError('Select at least one recording.');
    if (recordings.map((r) => r.id).toSet().length != recordings.length) {
      throw ArgumentError('Recording identifiers must be unique.');
    }
  }

  /// A new directory; existing directories are never overwritten.
  final String destinationDirectory;
  final List<ExportRecording> recordings;
  final bool validateFullDecode;

  /// Stable app operation ID; reuse it when resuming after an interruption.
  final String? exportId;
  final bool resumeInterrupted;
}

final class ExportResult {
  const ExportResult(this.directory, this.manifest);
  final Directory directory;
  final Map<String, Object?> manifest;
}

/// Cooperative cancellation; a running FFmpeg process is terminated too.
final class MediaCancellation {
  bool _cancelled = false;
  final Set<void Function()> _listeners = {};
  bool get isCancelled => _cancelled;
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    for (final listener in _listeners.toList()) {
      listener();
    }
  }

  void throwIfCancelled() {
    if (_cancelled) throw const MediaCancelled();
  }

  void Function() onCancel(void Function() listener) {
    _listeners.add(listener);
    if (_cancelled) listener();
    return () => _listeners.remove(listener);
  }
}

final class MediaCancelled implements Exception {
  const MediaCancelled();
  @override
  String toString() =>
      'Editing export cancelled. Original recordings are safe.';
}

final class MediaException implements Exception {
  const MediaException(this.message, {this.diagnostic});
  final String message;
  final String? diagnostic;
  @override
  String toString() => message;
}
