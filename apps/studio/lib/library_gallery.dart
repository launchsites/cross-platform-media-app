part of 'main.dart';

({int saved, int expected, String? problem}) _inspectGalleryParts(
  List<SegmentRecord> parts, {
  required int? expectedCount,
}) {
  final examples = <int>[];
  var missing = 0, saved = 0, next = 0, endOffsetUs = 0;
  int? discontinuity;
  void noteMissing(int first, int last) {
    if (last < first) return;
    missing += last - first + 1;
    for (var part = first; examples.length < 3 && part <= last; part++) {
      examples.add(part);
    }
  }

  for (final part in parts) {
    noteMissing(next + 1, part.sequence);
    next = part.sequence + 1;
    // Use the same timestamp precision as recordingMediaComplete.
    if ((part.startOffsetUs - endOffsetUs).abs() > 2000) {
      discontinuity ??= next;
    }
    endOffsetUs = part.endOffsetUs;
    if (FileSystemEntity.typeSync(part.path, followLinks: false) ==
        FileSystemEntityType.file) {
      saved++;
    } else {
      noteMissing(next, next);
    }
  }
  final expected = math.max(next, expectedCount ?? 0);
  noteMissing(next + 1, expected);
  final problem = missing > 0
      ? _missingGalleryParts(examples, count: missing)
      : discontinuity != null
      ? 'Recording timestamps are discontinuous before part $discontinuity.'
      : parts.isEmpty
      ? 'No playable parts are saved on this device.'
      : null;
  return (saved: saved, expected: expected, problem: problem);
}

String _missingGalleryParts(List<int> parts, {required int count}) {
  if (count == 1) return 'Part ${parts.single} is missing.';
  if (count == 2) return 'Parts ${parts.join(' and ')} are missing.';
  if (count == 3) {
    return 'Parts ${parts.take(2).join(', ')} and ${parts.last} are missing.';
  }
  return '$count parts are missing, including ${parts.join(', ')}.';
}

Future<String?> _verifyGalleryPlayback(
  List<SegmentRecord> segments,
  bool Function() isCurrent,
) async {
  for (final segment in segments) {
    if (!isCurrent()) return null;
    final part = segment.sequence + 1;
    final file = File(segment.path);
    try {
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
          FileSystemEntityType.file) {
        return 'Part $part is missing. Return to Gallery to check for a shared copy.';
      }
      // Watching must not read hours of video before showing the first frame.
      // Check size and container metadata here. Downloads and exports still
      // verify the entire file against its recorded digest independently.
      if (segment.sizeBytes <= 0 || await file.length() != segment.sizeBytes) {
        return 'Part $part has changed size. Return to Gallery to check for a shared copy.';
      }
      if (!isCurrent()) return null;
      if (Platform.isIOS) {
        await AppleRecordingEngine.validateFile(file.path);
      } else if (await const Mp4ContainerProbe().inspect(file) == null) {
        return 'Part $part could not be read as video. Return to Gallery to check for a shared copy.';
      }
    } catch (_) {
      return 'Part $part could not be checked for playback. Your saved footage has been kept.';
    }
  }
  return null;
}

class _GalleryLoading extends StatelessWidget {
  const _GalleryLoading({required this.refreshing});
  final bool refreshing;

  @override
  Widget build(BuildContext context) => Semantics(
    liveRegion: true,
    child: Center(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Wrap(
          alignment: WrapAlignment.center,
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 12,
          runSpacing: 8,
          children: [
            const ExcludeSemantics(
              child: SizedBox.square(
                dimension: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ),
            Text(
              refreshing
                  ? 'Refreshing shared recordings…'
                  : 'Loading shared recordings…',
            ),
          ],
        ),
      ),
    ),
  );
}

/// Keeps whole cards in reach at large text sizes and only builds visible rows.
class _GalleryGrid extends StatelessWidget {
  const _GalleryGrid({required this.itemCount, required this.itemBuilder});

  final int itemCount;
  final Widget Function(int index) itemBuilder;
  static const _gap = 28.0;

  @override
  Widget build(BuildContext context) {
    return SliverLayoutBuilder(
      builder: (context, constraints) {
        final scale = MediaQuery.textScalerOf(context).scale(14) / 14;
        final minimumWidth = 244 * math.max(1.0, scale);
        final columns =
            ((constraints.crossAxisExtent + _gap) / (minimumWidth + _gap))
                .floor()
                .clamp(1, 5);
        return SliverList.builder(
          itemCount: (itemCount + columns - 1) ~/ columns,
          itemBuilder: (context, row) {
            final first = row * columns;
            return Padding(
              padding: const EdgeInsets.only(bottom: _gap),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (var column = 0; column < columns; column++) ...[
                    if (column > 0) const SizedBox(width: _gap),
                    Expanded(
                      child: first + column < itemCount
                          ? itemBuilder(first + column)
                          : const SizedBox.shrink(),
                    ),
                  ],
                ],
              ),
            );
          },
        );
      },
    );
  }
}

/// Reserve the most distinct colours first. Persist only the first twelve
/// identities as digests so adding videos or changing filters never reshuffles
/// the palette. Further creators share those colours deterministically.
class GalleryCreatorPalette {
  static const _colors = [
    Color(0xff1875c0), // ocean
    Color(0xffc14064), // rose
    Color(0xff168054), // emerald
    Color(0xff9751be),
    Color(0xffab630e),
    Color(0xff00828b),
    Color(0xffbf4727),
    Color(0xff5858c2),
    Color(0xff64801a),
    Color(0xffaf4198),
    Color(0xff46758c),
    Color(0xff895c45),
  ];

  StudioDatabase? _database;
  String? _scope;
  final _reserved = <String>[];
  bool _saveScheduled = false;

  Color color(
    String creator, {
    StudioDatabase? database,
    String? workspace,
    String? destination,
  }) {
    final scope = jsonEncode([workspace, destination]);
    if (scope != _scope || !identical(database, _database)) {
      _scope = scope;
      _database = database;
      _reserved.clear();
      _saveScheduled = false;
      final saved = database?.readSetting(_key);
      if (saved is List) {
        _reserved.addAll(saved.whereType<String>().take(_colors.length));
      }
    }
    final digest = sha256.convert(utf8.encode(creator.trim().toLowerCase()));
    final id = digest.toString();
    final known = _reserved.indexOf(id);
    if (known >= 0) return _colors[known];
    if (_reserved.length == _colors.length) {
      return _colors[digest.bytes.first % _colors.length];
    }
    _reserved.add(id);
    if (database != null && !_saveScheduled) {
      _saveScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (identical(database, _database) && scope == _scope) {
          _saveScheduled = false;
          try {
            database.writeSetting(_key, _reserved);
          } on Exception {
            // Retain the session's palette when storage is unavailable.
          } on StateError {
            // The workspace may have closed since the frame was built.
          }
        }
      });
    }
    return _colors[_reserved.length - 1];
  }

  String get _key => 'gallery.colors.${sha256.convert(utf8.encode(_scope!))}';
}

class _GalleryCard extends StatelessWidget {
  const _GalleryCard({
    super.key,
    required this.title,
    required this.creatorName,
    required this.creatorTint,
    required this.time,
    required this.fileDescription,
    required this.status,
    required this.selected,
    required this.onSelected,
    required this.actionLabel,
    required this.actionIcon,
    required this.onActivate,
    this.onPlay,
    this.duration,
    this.loadLocalThumbnail,
    this.localThumbnailKey,
    this.previewFile,
    this.ready = false,
    this.shared = false,
    this.remote = false,
  });

  final Color creatorTint;
  final String title, creatorName, time, fileDescription, status;
  final String? duration;
  final Future<String?> Function()? loadLocalThumbnail;
  final Object? localThumbnailKey;
  final RemoteFile? previewFile;
  final bool selected, ready, shared, remote;
  final ValueChanged<bool> onSelected;
  final String actionLabel;
  final IconData actionIcon;
  final VoidCallback? onActivate, onPlay;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final metadata = theme.textTheme.bodySmall?.copyWith(
      color: scheme.onSurfaceVariant,
    );
    final dark = theme.brightness == Brightness.dark;
    final creatorColor = dark
        ? Color.lerp(creatorTint, Colors.white, .40)!
        : creatorTint;
    final titleColor = selected && dark && !MediaQuery.highContrastOf(context)
        ? creatorColor
        : scheme.onSurface;
    final ipad = theme.platform == TargetPlatform.iOS;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _GalleryHighlight(
          color: creatorColor,
          selected: selected,
          child: AspectRatio(
            aspectRatio: 16 / 9,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(16),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  GalleryThumbnail(
                    key: ValueKey((localThumbnailKey, previewFile)),
                    load: loadLocalThumbnail,
                    preview: previewFile == null
                        ? null
                        : () => telegramVideoThumbnail(previewFile!),
                    fallback: _fallback(scheme, creatorColor),
                  ),
                  Semantics(
                    label: onPlay != null
                        ? 'Play recording'
                        : ipad
                        ? actionLabel
                        : null,
                    child: Material(
                      type: MaterialType.transparency,
                      child: InkWell(
                        excludeFromSemantics: !ipad && onPlay == null,
                        canRequestFocus: ipad || onPlay != null,
                        onTap: onPlay ?? onActivate,
                      ),
                    ),
                  ),
                  if (duration case final length?)
                    PositionedDirectional(
                      start: 10,
                      bottom: 10,
                      end: 10,
                      child: Align(
                        alignment: AlignmentDirectional.centerStart,
                        child: Semantics(
                          label: 'Duration',
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: const Color(0xcc11131b),
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
                                vertical: 4,
                              ),
                              child: Text(
                                length,
                                style: theme.textTheme.labelMedium?.copyWith(
                                  color: Colors.white,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  PositionedDirectional(
                    top: 8,
                    end: 8,
                    child: Material(
                      color: ipad ? Colors.black26 : scheme.surface,
                      shape: const CircleBorder(),
                      child: Checkbox(
                        activeColor: scheme.primary,
                        checkColor: scheme.onPrimary,
                        shape: ipad ? const CircleBorder() : null,
                        side: ipad
                            ? const BorderSide(color: Colors.white, width: 2)
                            : null,
                        value: selected,
                        semanticLabel: 'Select $title',
                        onChanged: (value) => onSelected(value ?? false),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
        if (ipad)
          Padding(
            padding: const EdgeInsets.fromLTRB(2, 16, 2, 0),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleMedium?.copyWith(
                    color: titleColor,
                    fontSize: 18,
                    letterSpacing: -.35,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 5),
                Row(
                  children: [
                    DecoratedBox(
                      decoration: BoxDecoration(
                        color: creatorColor,
                        shape: BoxShape.circle,
                      ),
                      child: const SizedBox.square(dimension: 8),
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        '$creatorName · $time',
                        style: theme.textTheme.bodyMedium?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                    if (onPlay != null)
                      IconButton(
                        tooltip: actionLabel,
                        icon: Icon(actionIcon),
                        onPressed: onActivate,
                      ),
                    if (remote)
                      Icon(
                        Icons.cloud_download_outlined,
                        size: 18,
                        color: scheme.onSurfaceVariant,
                      ),
                  ],
                ),
                if (!ready && (!remote || status != 'Shared footage'))
                  Text(status, style: metadata),
              ],
            ),
          )
        else
          Padding(
            padding: const EdgeInsets.fromLTRB(2, 10, 2, 4),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        title,
                        style: theme.textTheme.titleMedium?.copyWith(
                          color: titleColor,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    IconButton(
                      tooltip: actionLabel,
                      icon: Icon(actionIcon),
                      onPressed: onActivate,
                    ),
                  ],
                ),
                Row(
                  children: [
                    DecoratedBox(
                      decoration: BoxDecoration(
                        color: creatorColor,
                        shape: BoxShape.circle,
                      ),
                      child: const SizedBox.square(dimension: 8),
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        creatorName,
                        style: theme.textTheme.bodyMedium,
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 5),
                Text('$time · $fileDescription', style: metadata),
                const SizedBox(height: 7),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    if (ready)
                      DecoratedBox(
                        decoration: BoxDecoration(
                          color: scheme.secondaryContainer,
                          borderRadius: BorderRadius.circular(12),
                        ),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 9,
                            vertical: 3,
                          ),
                          child: Text(
                            'Ready',
                            style: theme.textTheme.labelMedium?.copyWith(
                              color: scheme.onSecondaryContainer,
                            ),
                          ),
                        ),
                      )
                    else
                      Text(status, style: metadata),
                    if (shared) Text('Shared', style: metadata),
                  ],
                ),
              ],
            ),
          ),
      ],
    );
  }

  Widget _fallback(ColorScheme scheme, Color creatorColor) => DecoratedBox(
    decoration: BoxDecoration(
      gradient: LinearGradient(
        begin: AlignmentDirectional.topStart,
        end: AlignmentDirectional.bottomEnd,
        colors: [
          Color.alphaBlend(
            creatorColor.withValues(alpha: .32),
            scheme.surfaceContainerHigh,
          ),
          scheme.surfaceContainerLow,
        ],
      ),
    ),
    child: Center(
      child: DecoratedBox(
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: scheme.surface.withValues(alpha: .84),
        ),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Icon(
            remote ? Icons.cloud_download_outlined : Icons.movie_outlined,
            size: 28,
            color: scheme.onSurfaceVariant,
          ),
        ),
      ),
    ),
  );
}

class _GalleryHighlight extends StatefulWidget {
  const _GalleryHighlight({
    required this.selected,
    required this.child,
    required this.color,
  });
  final Color color;
  final bool selected;
  final Widget child;
  @override
  State<_GalleryHighlight> createState() => _GalleryHighlightState();
}

class _GalleryHighlightState extends State<_GalleryHighlight>
    with SingleTickerProviderStateMixin {
  late final _phase = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 3400),
  );
  bool _hovered = false;
  bool _focused = false;
  bool _still = false;
  bool get _active => widget.selected || _hovered || _focused;

  void _sync() {
    if (_active && !_still) {
      if (!_phase.isAnimating) _phase.repeat();
    } else if (_phase.isAnimating) {
      _phase.stop();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _still =
        MediaQuery.disableAnimationsOf(context) ||
        MediaQuery.highContrastOf(context);
    _sync();
  }

  @override
  void didUpdateWidget(_GalleryHighlight oldWidget) {
    super.didUpdateWidget(oldWidget);
    _sync();
  }

  @override
  void dispose() {
    _phase.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FocusableActionDetector(
    onShowHoverHighlight: (value) {
      setState(() => _hovered = value);
      _sync();
    },
    onShowFocusHighlight: (value) {
      setState(() => _focused = value);
      _sync();
    },
    child: Stack(
      clipBehavior: Clip.none,
      children: [
        widget.child,
        if (_active)
          Positioned.fill(
            left: -9,
            top: -9,
            right: -9,
            bottom: -9,
            child: IgnorePointer(
              child: RepaintBoundary(
                child: CustomPaint(
                  key: const ValueKey('gallery-focus-ring'),
                  painter: _FlowingBorder(
                    _phase,
                    widget.color,
                    MediaQuery.highContrastOf(context)
                        ? Theme.of(context).colorScheme.primary
                        : null,
                  ),
                ),
              ),
            ),
          ),
      ],
    ),
  );
}

/// Only the ring repaints. The thumbnail and text stay in their own layer.
class _FlowingBorder extends CustomPainter {
  _FlowingBorder(this.phase, this.color, this.solid) : super(repaint: phase);
  final Animation<double> phase;
  final Color color;
  final Color? solid;

  @override
  void paint(Canvas canvas, Size size) {
    final bounds = (Offset.zero & size).deflate(3.5);
    final outline = RRect.fromRectAndRadius(
      bounds,
      const Radius.circular(21.5),
    );
    final stroke = Paint()
      ..style = PaintingStyle.stroke
      ..strokeWidth = 5;
    if (solid != null) {
      stroke.color = solid!;
    } else {
      // Keep a strong, steady silhouette. Two soft highlights travel at
      // constant speed around the perimeter, including the short edges.
      stroke.color = color;
      final hue = HSLColor.fromColor(color);
      final glow = hue
          .withHue((hue.hue + 20) % 360)
          .withSaturation(.86)
          .withLightness(.69)
          .toColor();
      canvas.drawRRect(outline, stroke);
      final contour = (Path()..addRRect(outline)).computeMetrics().first;
      for (final offset in [0.0, .5]) {
        final center = (phase.value + offset) % 1 * contour.length;
        stroke.shader = ui.Gradient.radial(
          contour.getTangentForOffset(center)!.position,
          bounds.shortestSide * .88,
          [
            Color.lerp(glow, Colors.white, .57)!,
            glow,
            glow.withValues(alpha: 0),
          ],
          const [0, .38, 1],
        );
        canvas.drawRRect(outline, stroke);
      }
      return;
    }
    canvas.drawRRect(outline, stroke);
  }

  @override
  bool shouldRepaint(_FlowingBorder oldDelegate) =>
      oldDelegate.color != color ||
      oldDelegate.solid != solid ||
      oldDelegate.phase != phase;
}

// Keep the viewport edge-to-edge. Scaffold supplies the actual height of the
// floating controls, including the home indicator and larger accessibility text.
class GalleryViewport extends StatelessWidget {
  const GalleryViewport({
    super.key,
    required this.underNavigation,
    required this.slivers,
  });
  final bool underNavigation;
  final List<Widget> slivers;

  @override
  Widget build(BuildContext context) {
    final inset = underNavigation ? MediaQuery.paddingOf(context).bottom : 0.0;
    final scroll = CustomScrollView(
      slivers: [
        ...slivers,
        if (inset > 0) SliverToBoxAdapter(child: SizedBox(height: inset)),
      ],
    );
    if (inset == 0) return scroll;
    return Stack(
      fit: StackFit.expand,
      children: [
        scroll,
        Positioned(
          left: 0,
          right: 0,
          bottom: 0,
          height: inset,
          child: const IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [Color(0x00000000), Color(0x24000000)],
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}
