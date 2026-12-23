import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// Keys refer to the reference hardware in assets/guide/credits.txt.
/// Variants share a family reference only when the guide explicitly says so.
const consoleFilms = {
  'oled': 'oled',
  'pc': 'pc',
  'other': 'other',
  'switch2': 'switch2',
  'switch': 'switch',
  'ps5Pro': 'ps5',
  'ps5Slim': 'ps5',
  'ps5': 'ps5',
  'ps4Pro': 'ps4',
  'ps4Slim': 'ps4',
  'ps4': 'ps4',
  'seriesX': 'seriesX',
  'seriesS': 'seriesS',
  'xboxOneX': 'xboxOne',
  'xboxOneS': 'xboxOne',
  'xboxOne': 'xboxOne',
};

bool showsBothEnds(String film) => film == 'output' || film == 'outputU';
const setupFilms = {
  'intro',
  'connected',
  'kit',
  'kitU',
  'usb',
  'input',
  'inputU',
  'output',
  'outputU',
  'access',
};
const pickerFilms = {
  'family',
  'Nintendo',
  'PlayStation',
  'Xbox',
  'heroSwitch',
  'heroPS5',
  'heroPS4',
  'heroOne',
};
bool holdsLastPose(String film) =>
    consoleFilms.containsValue(film) ||
    const {
      'usb',
      'input',
      'inputU',
      'output',
      'outputU',
      'access',
    }.contains(film);

class ConsoleFilm extends StatefulWidget {
  const ConsoleFilm({
    super.key,
    required this.film,
    required this.still,
    this.slot = 0,
    this.slots = 1,
  }) : assert(slot >= 0 && slot < slots);
  final int slot, slots;
  final String film;
  final bool still;
  @override
  State<ConsoleFilm> createState() => _ConsoleFilmState();
}

class _ConsoleFilmState extends State<ConsoleFilm> {
  // Each visit starts at frame zero. Flutter decodes on demand.
  late final Future<MemoryImage> image = _load();
  MemoryImage? _provider;
  Future<MemoryImage> _load() async {
    final bytes = await rootBundle.load(
      'assets/guide/${widget.film}${widget.still ? '-still' : ''}.webp',
    );
    return _provider = MemoryImage(Uint8List.sublistView(bytes));
  }

  @override
  void dispose() {
    _provider?.evict();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    // Cards share a single decoded animation. Clip each slot before scaling
    // so every model stays in sync and has its own independent hit target.
    if (widget.slots > 1) {
      final width = 896 / widget.slots;
      final height = widget.slots == 2 ? 304.0 : 310.0;
      return FittedBox(
        fit: BoxFit.contain,
        child: SizedBox(
          width: width - 2,
          height: height,
          child: Stack(
            clipBehavior: Clip.hardEdge,
            children: [
              Positioned(
                left: -width * widget.slot - 1,
                top: (height - 504) / 2,
                width: 896,
                height: 504,
                child: Image.asset(
                  'assets/guide/${widget.film}${widget.still ? '-still' : ''}.webp',
                  errorBuilder: (_, _, _) => const SizedBox.shrink(),
                ),
              ),
            ],
          ),
        ),
      );
    }
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final label = widget.film == 'xboxOne' ? 'HDMI OUT TO TV' : 'HDMI OUT';
    final port = consoleFilms.containsValue(widget.film);
    final fallback = !port
        ? const SizedBox.shrink()
        : Center(child: Text(label, style: theme.textTheme.titleMedium));
    return FutureBuilder<MemoryImage>(
      future: image,
      builder: (context, snapshot) {
        if (snapshot.hasError) return fallback;
        if (!snapshot.hasData) {
          return const SizedBox.shrink();
        }
        return Image(
          image: snapshot.requireData,
          fit: BoxFit.contain,
          errorBuilder: (_, _, _) => fallback,
          frameBuilder: (context, child, frame, _) => LayoutBuilder(
            builder: (context, box) {
              final diameter = box.maxHeight * .235;
              final phase = (frame ?? 0) % 80;
              final show =
                  port &&
                  frame != null &&
                  (widget.still || (phase >= 45 && phase <= 55));
              final both = showsBothEnds(widget.film);
              final caption = both
                  ? ((frame ?? 0) % 160 < 80
                        ? 'Card · HDMI OUT'
                        : 'Screen · HDMI IN')
                  : label;
              if (!holdsLastPose(widget.film)) return child;
              // Hold the connected pose on frame 76. Fade across the reset.
              final opacity = widget.still
                  ? 1.0
                  : phase < 4
                  ? phase / 4
                  : phase > 76
                  ? (80 - phase) / 4
                  : 1.0;
              return Opacity(
                opacity: opacity,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    child,
                    if (show || both) ...[
                      if (show)
                        Center(
                          child: Container(
                            width: diameter,
                            height: diameter,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              border: Border.all(
                                color: colors.primary,
                                width: 3,
                              ),
                              boxShadow: const [
                                BoxShadow(
                                  color: Colors.black45,
                                  blurRadius: 3,
                                  blurStyle: BlurStyle.outer,
                                ),
                              ],
                            ),
                          ),
                        ),
                      Align(
                        alignment: const Alignment(0, .93),
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            color: colors.primary,
                            borderRadius: BorderRadius.circular(32),
                            boxShadow: const [
                              BoxShadow(color: Colors.black26, blurRadius: 8),
                            ],
                          ),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 18,
                              vertical: 7,
                            ),
                            child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: Text(
                                caption,
                                style: theme.textTheme.labelLarge?.copyWith(
                                  color: colors.onPrimary,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                ),
              );
            },
          ),
        );
      },
    );
  }
}

Future<void> showConsoleCredits(BuildContext context) async {
  final text = await rootBundle.loadString('assets/guide/credits.txt');
  if (!context.mounted) return;
  await showDialog<void>(
    context: context,
    builder: (context) => AlertDialog(
      title: const Text('Model credits'),
      content: SingleChildScrollView(child: SelectableText(text)),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Done'),
        ),
      ],
    ),
  );
}
