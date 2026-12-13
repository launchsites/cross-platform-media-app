/// Linear capture-clock correction derived from common-audio delay slope.
/// A positive slope means candidate time advances more slowly than reference.
final class ClockCorrection {
  const ClockCorrection._(
    this.applied,
    this.timeScale,
    this.anchor,
    this.reason,
  );
  factory ClockCorrection.fromMeasurement({
    required bool enabled,
    double? partsPerMillion,
    double? confidence,
    Duration? interval,
    Duration anchor = Duration.zero,
  }) {
    if (!enabled)
      return ClockCorrection._(
        false,
        1,
        anchor,
        'Disabled by the recording timing preference.',
      );
    if (partsPerMillion == null ||
        confidence == null ||
        interval == null ||
        !partsPerMillion.isFinite ||
        !confidence.isFinite ||
        confidence < .8 ||
        confidence > 1 ||
        partsPerMillion.abs() > 500 ||
        interval < const Duration(seconds: 60) ||
        anchor.isNegative) {
      return ClockCorrection._(
        false,
        1,
        anchor,
        'Two reliable bounded drift measurements at least one minute apart are required.',
      );
    }
    if (partsPerMillion == 0)
      return ClockCorrection._(
        false,
        1,
        anchor,
        'No measurable linear clock correction is needed.',
      );
    return ClockCorrection._(
      true,
      1 / (1 - partsPerMillion / 1000000),
      anchor,
      'Bounded measured linear clock correction; nonlinear residuals remain unverified.',
    );
  }
  final bool applied;
  final double timeScale;

  /// Candidate-local time at the common-audio match used for constant offset.
  final Duration anchor;
  final String reason;
  Duration get epochShift =>
      Duration(microseconds: ((1 - timeScale) * anchor.inMicroseconds).round());
  Duration correctedDuration(Duration source) =>
      Duration(microseconds: (source.inMicroseconds * timeScale).round());
  Duration mapTime(Duration source) => epochShift + correctedDuration(source);
}

/// Chooses native sample-rate integers approximating the requested clock ratio.
/// DSP remains in libswresample; bounded arithmetic avoids coarse rounding at
/// the original sample rate without inventing an arbitrary resampler.
final class ClockResamplingPlan {
  const ClockResamplingPlan._(
    this.inputRate,
    this.interpretedRate,
    this.requestedScale,
  );
  factory ClockResamplingPlan.forScale(int sampleRate, double scale) {
    if (sampleRate < 8000 ||
        sampleRate > 96000 ||
        !scale.isFinite ||
        scale < .999 ||
        scale > 1.001) {
      throw ArgumentError(
        'A bounded audio clock ratio and supported sample rate are required.',
      );
    }
    var bestInput = sampleRate, bestInterpreted = (sampleRate / scale).round();
    var error = (bestInput / bestInterpreted - scale).abs();
    for (var rate = sampleRate; rate <= sampleRate * 4; rate++) {
      final interpreted = (rate / scale).round();
      final candidate = (rate / interpreted - scale).abs();
      if (candidate < error) {
        error = candidate;
        bestInput = rate;
        bestInterpreted = interpreted;
      }
      if (error < 1e-13) break;
    }
    return ClockResamplingPlan._(bestInput, bestInterpreted, scale);
  }
  final int inputRate, interpretedRate;
  final double requestedScale;
  double get realizedScale => inputRate / interpretedRate;
  double get ratioErrorPpm => (realizedScale / requestedScale - 1) * 1000000;
}
