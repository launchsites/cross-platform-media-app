import 'dart:async';
import 'dart:math' as math;
import 'package:material_ui/material_ui.dart';
import 'voice_engine.dart';

/// Five recent peak windows, with newest samples on the right.
class VoiceMeter extends StatefulWidget {
  const VoiceMeter(this.source, {super.key});
  final VoiceLevels source;

  @override
  State<VoiceMeter> createState() => _VoiceMeterState();
}

class _VoiceMeterState extends State<VoiceMeter> {
  static const interval = Duration(milliseconds: 80);
  final bars = List<double>.filled(5, 0);
  Timer? timer;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!TickerMode.valuesOf(context).enabled) {
      timer?.cancel();
      timer = null;
      bars.fillRange(0, bars.length, 0);
    } else {
      timer ??= Timer.periodic(interval, (_) => sample());
    }
  }

  void sample() {
    final peak = widget.source.takePeak().clamp(0, 32768);
    // Map -54 dBFS through full scale to a readable range.
    final level = peak <= 65
        ? 0.0
        : (1 + 20 * math.log(peak / 32768) / math.ln10 / 54).clamp(0.0, 1.0);
    if (bars.every((v) => v == level)) return;
    setState(() {
      bars.setRange(0, 4, bars, 1);
      bars.last = level;
    });
  }

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final live = bars.any((v) => v > 0);
    return Semantics(
      label: live ? 'Discord audio detected' : 'Discord audio quiet',
      child: RepaintBoundary(
        child: SizedBox.square(
          dimension: 24,
          child: Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              for (final value in bars)
                AnimatedContainer(
                  duration: MediaQuery.disableAnimationsOf(context)
                      ? Duration.zero
                      : interval,
                  curve: Curves.easeOut,
                  width: 3,
                  height: 4 + 19 * value,
                  decoration: BoxDecoration(
                    color: live ? colors.primary : colors.onSurfaceVariant,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}
