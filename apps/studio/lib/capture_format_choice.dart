import 'package:studio_core/studio_core.dart';

/// Picks the highest supported iPad recording resolution, then the fastest
/// advertised cadence at that resolution. Pass the advertised rate unchanged
/// so fractional HDMI timings reach the capture engine intact.
(CaptureFormat, double)? preferredIpadCaptureFormat(CaptureSource source) {
  (CaptureFormat, double)? preferred;
  var largestArea = 0;
  for (final format in source.formats) {
    if (format.width <= 0 ||
        format.width > 1920 ||
        format.height <= 0 ||
        format.height > 1080) {
      continue;
    }
    final area = format.width * format.height;
    for (final rate in format.frameRates) {
      if (!rate.isFinite || rate <= 0 || rate > 60) continue;
      if (preferred == null ||
          area > largestArea ||
          (area == largestArea && rate > preferred.$2)) {
        preferred = (format, rate);
        largestArea = area;
      }
    }
  }
  return preferred;
}
