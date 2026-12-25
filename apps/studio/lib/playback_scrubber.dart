import 'dart:async';
import 'dart:math' as math;
import 'package:material_ui/material_ui.dart';

/// A quick drag covers the full timeline. Holding the thumb scales distances
/// relative to the point grabbed, so entering precision mode never seeks.
class PlaybackScrubber extends StatefulWidget {
  const PlaybackScrubber({
    super.key,
    required this.value,
    required this.min,
    required this.max,
    required this.label,
    required this.onChanged,
    required this.onChangeStart,
    required this.onChangeEnd,
    required this.onCancel,
    this.preview,
  });
  final Widget? preview;
  final double value, min, max;
  final String label;
  final ValueChanged<double>? onChanged;
  final ValueChanged<double> onChangeStart, onChangeEnd;
  final VoidCallback onCancel;
  @override
  State<PlaybackScrubber> createState() => _PlaybackScrubberState();
}

class _PlaybackScrubberState extends State<PlaybackScrubber> {
  static const inset = 24.0;
  int? pointer;
  Timer? hold, edge;
  late Offset origin;
  late double anchor, target, width, fraction;
  bool near = false, active = false, fine = false, moved = false;
  double zoom = 0, speed = 0, pan = 0;
  double get span => widget.max - widget.min;
  double get window => math.min(span, 240000.0);
  double get range => span + (window - span) * zoom;
  double get left =>
      (anchor - widget.min) / span * (span - range) + widget.min + pan * zoom;
  double get track => math.max(1, width - 2 * inset);

  void begin() {
    if (active) return;
    active = true;
    widget.onChangeStart(anchor);
  }

  void down(PointerDownEvent e, double w) {
    if (pointer != null || widget.onChanged == null) return;
    pointer = e.pointer;
    origin = e.localPosition;
    width = w;
    target = anchor = widget.value;
    fraction = (anchor - widget.min) / span;
    near = (origin.dx - inset - fraction * track).abs() <= 24;
    if (near && span > window) {
      hold = Timer(const Duration(milliseconds: 380), () {
        if (!mounted || widget.onChanged == null || moved) return;
        begin();
        setState(() {
          fine = true;
          zoom = 1;
        });
        widget.onChanged?.call(anchor);
      });
    }
  }

  void update(Offset at) {
    final delta = at - origin;
    if (!moved && delta.dx.abs() < (fine ? 2 : 6)) return;
    moved = true;
    hold?.cancel();
    begin();
    // Pull upwards to progressively return to full-range seeking.
    if (fine) zoom = 1 - ((-delta.dy - 24) / 80).clamp(0.0, 1.0);
    final x = near ? fraction + delta.dx / track : (at.dx - inset) / track;
    target = (left + x * range).clamp(widget.min, widget.max);
    widget.onChanged?.call(target);
    speed =
        zoom *
        (x < .05 && delta.dx < 0
            ? -1
            : x > .95 && delta.dx > 0
            ? 1
            : 0);
    if (speed == 0) {
      edge?.cancel();
      edge = null;
    } else {
      edge ??= Timer.periodic(const Duration(milliseconds: 50), (_) {
        if (!mounted || widget.onChanged == null) return;
        final previous = target;
        target = (target + speed * 1500).clamp(widget.min, widget.max);
        if (target == previous) return;
        pan += (target - previous) / zoom;
        widget.onChanged?.call(target);
      });
    }
    if (fine) setState(() {});
  }

  void end({bool cancelled = false}) {
    hold?.cancel();
    edge?.cancel();
    edge = null;
    pointer = null;
    final commit = !cancelled && (moved || !near);
    if (!active && commit) {
      target = (widget.min + (origin.dx - inset) / track * span).clamp(
        widget.min,
        widget.max,
      );
    }
    if (active) {
      if (commit) {
        widget.onChangeEnd(target);
      } else {
        widget.onCancel();
      }
    } else if (commit) {
      widget.onChanged?.call(target);
    }
    setState(() {
      fine = false;
      zoom = 0;
      pan = 0;
      active = false;
      moved = false;
    });
  }

  @override
  void dispose() {
    hold?.cancel();
    edge?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final low = fine
          ? left
                .clamp(widget.min, math.max(widget.min, widget.max - range))
                .toDouble()
          : widget.min;
      final high = fine ? low + range : widget.max;
      final previewWidth = math.min(176.0, box.maxWidth);
      final thumbX =
          inset +
          (box.maxWidth - inset * 2) *
              ((widget.value - low) / (high - low)).clamp(0.0, 1.0);
      return Stack(
        clipBehavior: Clip.none,
        children: [
          SizedBox(
            height: 52,
            child: Slider(
              padding: const EdgeInsets.symmetric(horizontal: inset),
              value: widget.value.clamp(low, high),
              min: low,
              max: high,
              label: widget.label,
              semanticFormatterCallback: (_) => widget.label,
              onChangeStart: widget.onChangeStart,
              onChangeEnd: widget.onChangeEnd,
              onChanged: widget.onChanged,
            ),
          ),
          if (fine && zoom > 0)
            Positioned(
              left: inset,
              right: inset,
              top: 8,
              height: 11,
              child: IgnorePointer(
                child: TweenAnimationBuilder<double>(
                  tween: Tween(begin: 0, end: zoom),
                  duration: MediaQuery.disableAnimationsOf(context)
                      ? Duration.zero
                      : const Duration(milliseconds: 140),
                  builder: (context, opacity, _) => Opacity(
                    opacity: opacity,
                    child: CustomPaint(
                      painter: _TimeMarks(
                        low - widget.min,
                        range,
                        Theme.of(context).colorScheme.primary,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          if (fine && zoom > 0)
            Positioned(
              left: 0,
              right: 0,
              bottom: 46,
              child: Center(
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: Colors.black87,
                      borderRadius: BorderRadius.circular(18),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 6,
                      ),
                      child: Text(
                        'Fine seeking  ·  ${widget.label}  ·  Slide up to zoom out',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 14,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          if (widget.preview case final preview?)
            Positioned(
              bottom: fine && zoom > 0 ? 92 : 50,
              left: (thumbX - previewWidth / 2).clamp(
                0.0,
                box.maxWidth - previewWidth,
              ),
              width: previewWidth,
              child: IgnorePointer(
                child: Material(
                  color: Colors.black,
                  elevation: 6,
                  clipBehavior: Clip.antiAlias,
                  shape: RoundedRectangleBorder(
                    side: const BorderSide(color: Colors.white54),
                    borderRadius: BorderRadius.circular(14),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      AspectRatio(aspectRatio: 16 / 9, child: preview),
                      if (!fine || zoom == 0)
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 5),
                          child: Text(
                            widget.label,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 14,
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
          Positioned.fill(
            child: Listener(
              behavior: HitTestBehavior.opaque,
              onPointerDown: (e) => down(e, box.maxWidth),
              onPointerMove: (e) {
                if (pointer == e.pointer) update(e.localPosition);
              },
              onPointerUp: (e) {
                if (pointer == e.pointer) {
                  end(cancelled: widget.onChanged == null);
                }
              },
              onPointerCancel: (e) {
                if (pointer == e.pointer) end(cancelled: true);
              },
            ),
          ),
        ],
      );
    },
  );
}

/// The long marks are exact minute boundaries at full magnification.
class _TimeMarks extends CustomPainter {
  const _TimeMarks(this.low, this.range, this.color);
  final double low, range;
  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    final step = range <= 300000 ? 10000 : (range / 30 / 10000).ceil() * 10000;
    final pen = Paint()..strokeCap = StrokeCap.round;
    for (var t = (low / step).ceil() * step; t <= low + range; t += step) {
      final x = (t - low) * size.width / range;
      final major = t % (step * 6) == 0;
      pen.color = color.withValues(alpha: major ? 0.9 : 0.45);
      pen.strokeWidth = major ? 2 : 1;
      canvas.drawLine(Offset(x, major ? 0 : 6), Offset(x, size.height), pen);
    }
  }

  @override
  bool shouldRepaint(_TimeMarks oldDelegate) =>
      oldDelegate.low != low ||
      oldDelegate.range != range ||
      oldDelegate.color != color;
}
