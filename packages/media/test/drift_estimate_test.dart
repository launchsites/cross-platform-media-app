import 'package:studio_media/studio_media.dart';
import 'package:test/test.dart';

void main() {
  WaveformAlignmentResult match(
    int offsetUs, {
    double confidence = 0.95,
    bool accepted = true,
  }) => WaveformAlignmentResult(
    accepted: accepted,
    confidence: confidence,
    correlation: 0.95,
    peakMargin: 0.3,
    reason: 'Synthetic measured window',
    overlap: const Duration(seconds: 30),
    candidateTimelineOffset: accepted ? Duration(microseconds: offsetUs) : null,
  );

  test('measures a 300ppm delay slope eligible for bounded correction', () {
    final estimate = WaveformDriftEstimate.fromWindows(
      earlier: match(1000000),
      later: match(1036000),
      windowSeparation: const Duration(seconds: 120),
    );
    expect(estimate.driftPartsPerMillion, closeTo(300, 1e-8));
    expect(estimate.confidence, 0.95);
    expect(estimate.safeCorrectionEligible, true);
    expect(estimate.automaticCorrectionPermitted, true);
    expect(estimate.residualValidated, false);
    expect(estimate.residualBoundSeconds, isNull);
    expect(estimate.measurementUncertaintyPpm, isNull);
    expect(
      estimate.quantizationOnlyUncertaintyPpm,
      closeTo(41.6666667, 0.0001),
    );
  });
  test('refuses short, ambiguous or excessive-drift measurements', () {
    final short = WaveformDriftEstimate.fromWindows(
      earlier: match(0),
      later: match(1000),
      windowSeparation: const Duration(seconds: 59),
    );
    expect(short.driftPartsPerMillion, isNull);
    final ambiguous = WaveformDriftEstimate.fromWindows(
      earlier: match(0),
      later: match(0, accepted: false),
      windowSeparation: const Duration(minutes: 2),
    );
    expect(ambiguous.driftPartsPerMillion, isNull);
    final excessive = WaveformDriftEstimate.fromWindows(
      earlier: match(0),
      later: match(120000),
      windowSeparation: const Duration(minutes: 2),
    );
    expect(excessive.driftPartsPerMillion, 1000);
    expect(excessive.safeCorrectionEligible, false);
    final uncertain = WaveformDriftEstimate.fromWindows(
      earlier: match(0, confidence: 0.7),
      later: match(12000),
      windowSeparation: const Duration(minutes: 2),
    );
    expect(uncertain.safeCorrectionEligible, false);
  });
  test('reports a supplied measurement bound separately from quantization', () {
    final estimate = WaveformDriftEstimate.fromWindows(
      earlier: match(10000),
      later: match(4000),
      windowSeparation: const Duration(minutes: 2),
      perWindowTimingUncertainty: const Duration(milliseconds: 10),
    );
    expect(estimate.driftPartsPerMillion, -50);
    expect(estimate.measurementUncertaintyPpm, closeTo(166.666667, 0.0001));
    expect(estimate.toJson()['correctionApplied'], false);
  });
}
