part of 'main.dart';

/// Keeps whole cards in reach at large text sizes and only builds visible rows.
class _GalleryGrid extends StatelessWidget {
  const _GalleryGrid({required this.itemCount, required this.itemBuilder});

  final int itemCount;
  final Widget Function(int index) itemBuilder;
  static const _gap = 16.0;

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

class _GalleryCard extends StatelessWidget {
  const _GalleryCard({
    super.key,
    required this.title,
    required this.creatorName,
    required this.creatorKey,
    required this.time,
    required this.fileDescription,
    required this.status,
    required this.selected,
    required this.onSelected,
    required this.actionLabel,
    required this.actionIcon,
    required this.onActivate,
    this.duration,
    this.thumbnail,
    this.ready = false,
    this.shared = false,
    this.remote = false,
  });

  final String title, creatorName, creatorKey, time, fileDescription, status;
  final String? duration;
  final Future<String?>? thumbnail;
  final bool selected, ready, shared, remote;
  final ValueChanged<bool> onSelected;
  final String actionLabel;
  final IconData actionIcon;
  final VoidCallback onActivate;

  static const _creatorColors = [
    Color(0xff7962aa),
    Color(0xff457b9a),
    Color(0xff3c8578),
    Color(0xffaa596e),
    Color(0xff9b7340),
    Color(0xff5e68b1),
  ];

  Color get _creatorColor {
    var index = 0;
    for (final codeUnit in creatorKey.codeUnits) {
      index = (index * 31 + codeUnit) % _creatorColors.length;
    }
    return _creatorColors[index];
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final scheme = theme.colorScheme;
    final metadata = theme.textTheme.bodySmall?.copyWith(
      color: scheme.onSurfaceVariant,
    );
    final creatorColor = _creatorColor;
    final ipad = theme.platform == TargetPlatform.iOS;
    return Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      color: ipad ? Colors.transparent : scheme.surfaceContainerLowest,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: BorderSide(
          color: selected
              ? scheme.primary
              : ipad
              ? Colors.transparent
              : scheme.outlineVariant,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          AspectRatio(
            aspectRatio: 16 / 9,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(ipad ? 18 : 0),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  FutureBuilder<String?>(
                    future: thumbnail,
                    builder: (context, snapshot) {
                      final path = snapshot.data;
                      if (path == null) return _fallback(scheme, creatorColor);
                      return Image.file(
                        File(path),
                        fit: BoxFit.cover,
                        excludeFromSemantics: true,
                        errorBuilder: (_, _, _) =>
                            _fallback(scheme, creatorColor),
                      );
                    },
                  ),
                  Semantics(
                    label: ipad ? actionLabel : null,
                    child: Material(
                      type: MaterialType.transparency,
                      child: InkWell(
                        excludeFromSemantics: !ipad,
                        canRequestFocus: ipad,
                        onTap: onActivate,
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
          if (ipad)
            Padding(
              padding: const EdgeInsets.fromLTRB(4, 8, 4, 4),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      DecoratedBox(
                        decoration: BoxDecoration(
                          color: creatorColor,
                          shape: BoxShape.circle,
                        ),
                        child: const SizedBox.square(dimension: 9),
                      ),
                      const SizedBox(width: 7),
                      Expanded(
                        child: Text(
                          creatorName,
                          style: theme.textTheme.titleMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      if (remote)
                        Icon(
                          Icons.cloud_download_outlined,
                          size: 18,
                          color: scheme.onSurfaceVariant,
                        ),
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    '$title · $time',
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                  if (!ready && (!remote || status != 'Shared footage'))
                    Text(status, style: metadata),
                ],
              ),
            )
          else
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 6, 8, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          title,
                          style: theme.textTheme.titleMedium?.copyWith(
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
      ),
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
