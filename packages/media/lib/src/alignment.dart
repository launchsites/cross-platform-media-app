import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'models.dart';
import 'toolchain.dart';

final class WaveformAlignmentResult {
  const WaveformAlignmentResult({
    required this.accepted,
    required this.confidence,
    required this.correlation,
    required this.peakMargin,
    required this.reason,
    required this.overlap,
    this.candidateTimelineOffset,
    this.suggestedManualAdjustment,
    this.resolution = const Duration(milliseconds: 5),
    this.referenceAnchor,
    this.candidateAnchor,
  });
  final bool accepted;

  /// A conservative correlation/uniqueness score, not a calibrated probability.
  final double confidence;
  final double correlation;
  final double peakMargin;
  final String reason;
  final Duration overlap;

  /// Candidate sample zero occurs at this offset from reference sample zero.
  /// Null means no reliable adjustment was found; retain manual/UTC alignment.
  final Duration? candidateTimelineOffset;
  final Duration? suggestedManualAdjustment;
  final Duration resolution;

  /// Matched overlap centers in each recording's original media coordinates.
  final Duration? referenceAnchor, candidateAnchor;
  Map<String, Object?> toJson() => {
    'schemaVersion': 1,
    'method': 'normalized-energy-envelope-correlation',
    'accepted': accepted,
    'confidence': confidence,
    'correlation': correlation,
    'peakMargin': peakMargin,
    'reason': reason,
    'overlapUs': overlap.inMicroseconds,
    'candidateTimelineOffsetUs': candidateTimelineOffset?.inMicroseconds,
    'suggestedManualAdjustmentUs': suggestedManualAdjustment?.inMicroseconds,
    'resolutionUs': resolution.inMicroseconds,
    'referenceAnchorUs': referenceAnchor?.inMicroseconds,
    'candidateAnchorUs': candidateAnchor?.inMicroseconds,
    'limitations':
        'Windowed audio correlation does not measure long-session drift or establish frame-perfect synchronization.',
  };
}

/// Bounded decoded-PCM analysis. Silence, periodic sounds, unrelated audio and
/// ambiguous peaks retain the caller's manual/UTC timing instead of inventing a match.
final class WaveformAligner {
  const WaveformAligner(this.tools);
  final MediaToolchain tools;

  Future<WaveformAlignmentResult> align({
    required String referencePath,
    required String candidatePath,
    Duration expectedOffset = Duration.zero,
    Duration searchRadius = const Duration(seconds: 10),
    Duration analysisDuration = const Duration(seconds: 60),
    Duration analysisStart = Duration.zero,
    int referenceAudioStream = 0,
    int candidateAudioStream = 0,
    MediaCancellation? cancellation,
  }) async {
    _validateOptions(searchRadius, analysisDuration);
    if (referenceAudioStream < 0 ||
        candidateAudioStream < 0 ||
        expectedOffset.inHours.abs() > 24 ||
        analysisStart.isNegative ||
        analysisStart > const Duration(hours: 24))
      throw ArgumentError('Invalid audio stream or expected offset.');
    cancellation?.throwIfCancelled();
    final expectedSeconds = expectedOffset.inMicroseconds / 1000000;
    final radiusSeconds = searchRadius.inMicroseconds / 1000000;
    final referenceStart =
        analysisStart +
        Duration(
          microseconds: (math.max(0, expectedSeconds - radiusSeconds) * 1000000)
              .round(),
        );
    final candidateStart =
        analysisStart +
        Duration(
          microseconds:
              (math.max(0, -expectedSeconds - radiusSeconds) * 1000000).round(),
        );
    final directory = await Directory.systemTemp.createTemp('media-alignment-');
    try {
      final reference = await _decode(
        referencePath,
        referenceAudioStream,
        referenceStart,
        analysisDuration,
        File(p.join(directory.path, 'reference.pcm')),
        cancellation,
      );
      final candidate = await _decode(
        candidatePath,
        candidateAudioStream,
        candidateStart,
        analysisDuration,
        File(p.join(directory.path, 'candidate.pcm')),
        cancellation,
      );
      return await alignPcm(
        referenceSamples: reference,
        candidateSamples: candidate,
        expectedOffset: expectedOffset,
        searchRadius: searchRadius,
        referenceWindowStart: referenceStart,
        candidateWindowStart: candidateStart,
        cancellation: cancellation,
      );
    } finally {
      await directory.delete(recursive: true);
    }
  }

  /// Native platforms may supply decoded mono PCM without invoking FFmpeg.
  /// The samples must be normalized to [-1,1], with identical sample rates.
  Future<WaveformAlignmentResult> alignPcm({
    required List<double> referenceSamples,
    required List<double> candidateSamples,
    int sampleRate = 16000,
    Duration expectedOffset = Duration.zero,
    Duration searchRadius = const Duration(seconds: 10),
    Duration referenceWindowStart = Duration.zero,
    Duration candidateWindowStart = Duration.zero,
    MediaCancellation? cancellation,
  }) async {
    _validateOptions(searchRadius, const Duration(seconds: 120));
    if (sampleRate < 8000 ||
        sampleRate > 48000 ||
        sampleRate % 200 != 0 ||
        referenceSamples.length > sampleRate * 120 ||
        candidateSamples.length > sampleRate * 120 ||
        referenceWindowStart.isNegative ||
        candidateWindowStart.isNegative) {
      throw ArgumentError(
        'PCM analysis requires at most 120 seconds of mono audio at 8–48 kHz in multiples of 200 Hz.',
      );
    }
    cancellation?.throwIfCancelled();
    final reference = _energy(referenceSamples, sampleRate);
    final candidate = _energy(candidateSamples, sampleRate);
    final baseOffset =
        expectedOffset + candidateWindowStart - referenceWindowStart;
    final estimate = await Isolate.run(
      () => _correlate(
        reference,
        candidate,
        baseOffset.inMicroseconds / 5000,
        searchRadius.inMicroseconds ~/ 5000,
      ),
    );
    cancellation?.throwIfCancelled();
    final offset =
        Duration(microseconds: estimate.lag * 5000) +
        referenceWindowStart -
        candidateWindowStart;
    return WaveformAlignmentResult(
      accepted: estimate.accepted,
      confidence: estimate.confidence,
      correlation: estimate.score,
      peakMargin: estimate.margin,
      reason: estimate.reason,
      overlap: Duration(microseconds: estimate.overlap * 5000),
      candidateTimelineOffset: estimate.accepted ? offset : null,
      suggestedManualAdjustment: estimate.accepted
          ? offset - expectedOffset
          : null,
      referenceAnchor: estimate.accepted
          ? referenceWindowStart +
                Duration(
                  microseconds:
                      ((math.max(0, estimate.lag) + estimate.overlap / 2) *
                              5000)
                          .round(),
                )
          : null,
      candidateAnchor: estimate.accepted
          ? candidateWindowStart +
                Duration(
                  microseconds:
                      ((math.max(0, -estimate.lag) + estimate.overlap / 2) *
                              5000)
                          .round(),
                )
          : null,
    );
  }

  Future<Float64List> _decode(
    String path,
    int audio,
    Duration start,
    Duration duration,
    File output,
    MediaCancellation? cancellation,
  ) async {
    final source = File(p.absolute(path));
    if (RegExp(r'[\x00-\x1f\x7f]').hasMatch(source.path) ||
        await FileSystemEntity.type(source.path, followLinks: false) !=
            FileSystemEntityType.file) {
      throw const MediaException(
        'The audio source is missing or has an unsafe path.',
      );
    }
    final before = await source.stat();
    await tools.run(tools.ffmpegPath, [
      '-nostdin',
      '-hide_banner',
      '-v',
      'error',
      '-xerror',
      '-n',
      '-ss',
      (start.inMicroseconds / 1000000).toStringAsFixed(6),
      ...safeMediaInputOptions,
      '-i',
      source.path,
      '-t',
      (duration.inMicroseconds / 1000000).toStringAsFixed(6),
      '-map',
      '0:a:$audio',
      '-vn',
      '-ac',
      '1',
      '-ar',
      '16000',
      '-c:a',
      'pcm_s16le',
      '-f',
      's16le',
      output.path,
    ], cancellation: cancellation);
    final after = await source.stat();
    if (before.size != after.size || before.modified != after.modified) {
      throw const MediaException(
        'The recording changed during audio analysis. Wait for it to finish saving.',
      );
    }
    final length = await output.length();
    if (length > 16000 * 120 * 2 || length.isOdd) {
      throw const MediaException(
        'The decoded audio exceeded the analysis limit.',
      );
    }
    final bytes = ByteData.sublistView(await output.readAsBytes());
    final samples = Float64List(length ~/ 2);
    for (var i = 0; i < samples.length; i++) {
      samples[i] = bytes.getInt16(i * 2, Endian.little) / 32768;
    }
    return samples;
  }
}

void _validateOptions(Duration radius, Duration duration) {
  if (radius < const Duration(milliseconds: 500) ||
      radius > const Duration(seconds: 30) ||
      duration < const Duration(seconds: 5) ||
      duration > const Duration(seconds: 120)) {
    throw ArgumentError(
      'Analyze 5–120 seconds and search a radius of 0.5–30 seconds.',
    );
  }
}

Float64List _energy(List<double> samples, int sampleRate) {
  final bin = sampleRate ~/ 200;
  final result = Float64List(samples.length ~/ bin);
  for (var i = 0; i < result.length; i++) {
    var sum = 0.0;
    for (var j = 0; j < bin; j++) {
      final value = samples[i * bin + j];
      if (!value.isFinite || value.abs() > 1.001)
        throw ArgumentError('PCM samples must be finite and normalized.');
      sum += value * value;
    }
    // Log energy reduces sensitivity to differing microphone gain and compression.
    result[i] = math.log(1 + math.sqrt(sum / bin) * 1000);
  }
  return result;
}

final class _Estimate {
  const _Estimate(
    this.accepted,
    this.confidence,
    this.score,
    this.margin,
    this.lag,
    this.overlap,
    this.reason,
  );
  final bool accepted;
  final double confidence, score, margin;
  final int lag, overlap;
  final String reason;
}

_Estimate _correlate(
  Float64List reference,
  Float64List candidate,
  double center,
  int radius,
) {
  if (reference.length < 1000 || candidate.length < 1000) {
    return const _Estimate(
      false,
      0,
      0,
      0,
      0,
      0,
      'There is not enough common audio to align. Use a manual timing adjustment.',
    );
  }
  final scores = <({int lag, double score, int overlap})>[];
  var bestScore = -2.0, bestLag = 0, bestOverlap = 0;
  final minimumOverlap = math.max(
    1000,
    (math.min(reference.length, candidate.length) * 0.5).round(),
  );
  final low = center.round() - radius, high = center.round() + radius;
  for (var lag = low; lag <= high; lag++) {
    final start = math.max(0, lag),
        end = math.min(reference.length, candidate.length + lag);
    final count = end - start;
    if (count < minimumOverlap) continue;
    var x = 0.0, y = 0.0, xx = 0.0, yy = 0.0, xy = 0.0;
    for (var i = start; i < end; i++) {
      final a = reference[i], b = candidate[i - lag];
      x += a;
      y += b;
      xx += a * a;
      yy += b * b;
      xy += a * b;
    }
    final varianceX = xx - x * x / count, varianceY = yy - y * y / count;
    if (varianceX / count < 0.0005 ||
        varianceY / count < 0.0005 ||
        x / count < 0.1 ||
        y / count < 0.1)
      continue;
    final score = ((xy - x * y / count) / math.sqrt(varianceX * varianceY))
        .clamp(-1.0, 1.0);
    scores.add((lag: lag, score: score, overlap: count));
    if (score > bestScore) {
      bestScore = score;
      bestLag = lag;
      bestOverlap = count;
    }
  }
  if (scores.isEmpty)
    return const _Estimate(
      false,
      0,
      0,
      0,
      0,
      0,
      'The audio is silent, too short or has too little variation. Use a manual timing adjustment.',
    );
  var alternative = -1.0;
  for (final item in scores) {
    if ((item.lag - bestLag).abs() > 50 && item.score > alternative)
      alternative = item.score;
  }
  final margin = math.max(0.0, bestScore - math.max(0.0, alternative));
  final boundary = bestLag == low || bestLag == high;
  final confidence = (bestScore.clamp(0.0, 1.0) * math.min(1.0, margin / 0.15))
      .clamp(0.0, 1.0);
  final accepted = bestScore >= 0.72 && margin >= 0.08 && !boundary;
  return _Estimate(
    accepted,
    confidence,
    bestScore,
    margin,
    bestLag,
    bestOverlap,
    accepted
        ? 'Common audio aligned within the analysis window. Check a shared cue before editing.'
        : boundary
        ? 'The possible match is outside the search window. Increase the search range or adjust timing manually.'
        : 'No unique common-audio match was found. Keep the current timing or adjust it manually.',
  );
}

/// A two-window linear drift estimate. Eligible observations can drive bounded retiming.
/// Two points establish a slope but cannot bound nonlinear drift or residuals.
final class WaveformDriftEstimate {
  const WaveformDriftEstimate._({
    required this.driftPartsPerMillion,
    required this.confidence,
    required this.safeCorrectionEligible,
    required this.explanation,
    required this.windowSeparation,
    required this.quantizationOnlyUncertaintyPpm,
    this.measurementUncertaintyPpm,
  });

  factory WaveformDriftEstimate.fromWindows({
    required WaveformAlignmentResult earlier,
    required WaveformAlignmentResult later,
    required Duration windowSeparation,
    Duration? perWindowTimingUncertainty,
  }) {
    if (windowSeparation.isNegative ||
        (perWindowTimingUncertainty?.isNegative ?? false)) {
      throw ArgumentError(
        'Drift window separation and uncertainty must be nonnegative.',
      );
    }
    final confidence = math.min(earlier.confidence, later.confidence);
    final seconds = windowSeparation.inMicroseconds / 1000000;
    final quantization = seconds > 0
        ? (earlier.resolution.inMicroseconds +
                  later.resolution.inMicroseconds) /
              2 /
              seconds
        : double.infinity;
    if (windowSeparation < const Duration(seconds: 60) ||
        !earlier.accepted ||
        !later.accepted ||
        earlier.candidateTimelineOffset == null ||
        later.candidateTimelineOffset == null) {
      return WaveformDriftEstimate._(
        driftPartsPerMillion: null,
        confidence: confidence,
        safeCorrectionEligible: false,
        windowSeparation: windowSeparation,
        quantizationOnlyUncertaintyPpm: quantization,
        explanation:
            'Two reliable common-audio windows at least one minute apart are needed to estimate drift.',
      );
    }
    final ppm =
        (later.candidateTimelineOffset! - earlier.candidateTimelineOffset!)
            .inMicroseconds /
        seconds;
    final eligible = ppm.abs() <= 500 && confidence >= 0.8;
    return WaveformDriftEstimate._(
      driftPartsPerMillion: ppm,
      confidence: confidence,
      safeCorrectionEligible: eligible,
      windowSeparation: windowSeparation,
      quantizationOnlyUncertaintyPpm: quantization,
      measurementUncertaintyPpm: perWindowTimingUncertainty == null
          ? null
          : 2 * perWindowTimingUncertainty.inMicroseconds / seconds,
      explanation: eligible
          ? 'A modest delay slope was measured. Two windows cannot validate nonlinear drift or residual error; a bounded linear correction may be applied with the manual override available.'
          : 'The measured drift or match uncertainty requires manual review. Automatic correction has not been applied.',
    );
  }

  /// Positive means the measured candidate delay increases over time.
  final double? driftPartsPerMillion;
  double? get partsPerMillion => driftPartsPerMillion;
  final double confidence;

  /// Numerical/confidence preconditions for a bounded linear correction.
  /// Two windows do not establish nonlinear residual error.
  final bool safeCorrectionEligible;
  final Duration windowSeparation;

  /// Quantization alone excludes acoustic/matching error and clock uncertainty.
  final double quantizationOnlyUncertaintyPpm;

  /// Null unless caller supplied an independently measured per-window bound.
  final double? measurementUncertaintyPpm;
  final String explanation;
  bool get residualValidated => false;
  double? get residualBoundSeconds => null;
  bool get automaticCorrectionPermitted => safeCorrectionEligible;
  Map<String, Object?> toJson() => {
    'schemaVersion': 1,
    'method': 'two-window-delay-slope',
    'driftPartsPerMillion': driftPartsPerMillion,
    'confidence': confidence,
    'windowSeparationUs': windowSeparation.inMicroseconds,
    'quantizationOnlyUncertaintyPpm': quantizationOnlyUncertaintyPpm.isFinite
        ? quantizationOnlyUncertaintyPpm
        : null,
    'measurementUncertaintyPpm': measurementUncertaintyPpm,
    'safeCorrectionEligible': safeCorrectionEligible,
    'automaticCorrectionPermitted': automaticCorrectionPermitted,
    'correctionApplied': false,
    'residualValidated': false,
    'residualBoundSeconds': null,
    'explanation': explanation,
  };
}
