part of 'main.dart';

class _DesktopNavigation extends StatelessWidget {
  const _DesktopNavigation({
    required this.labels,
    required this.selectedIndex,
    required this.onSelected,
    this.compact = false,
  });

  final List<String> labels;
  final int selectedIndex;
  final ValueChanged<int> onSelected;
  final bool compact;
  static const _icons = [
    Icons.fiber_manual_record_outlined,
    Icons.video_library_outlined,
    Icons.swap_vert_rounded,
    Icons.settings_outlined,
  ];

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final dark = theme.brightness == Brightness.dark;
    final highContrast = MediaQuery.highContrastOf(context);
    final edge = highContrast ? colors.outline : colors.outlineVariant;
    final tint = Color.lerp(colors.surface, colors.primaryContainer, .25)!;
    final items = [
      for (final (index, label) in labels.indexed)
        _destination(context, index, label),
    ];
    final decoration = BoxDecoration(
      gradient: LinearGradient(
        begin: Alignment.topLeft,
        end: Alignment.bottomRight,
        colors: [
          dark ? colors.surfaceContainerLow : colors.surface,
          dark ? colors.surface : tint,
        ],
      ),
      border: compact
          ? Border(top: BorderSide(color: edge))
          : Border(right: BorderSide(color: edge)),
    );
    const navigationKey = ValueKey('desktop-navigation');
    if (compact) {
      return DecoratedBox(
        key: navigationKey,
        decoration: decoration,
        child: SafeArea(
          top: false,
          minimum: const EdgeInsets.fromLTRB(8, 7, 8, 7),
          child: Row(
            children: [for (final item in items) Expanded(child: item)],
          ),
        ),
      );
    }
    return SizedBox(
      key: navigationKey,
      width: MediaQuery.sizeOf(context).width < 1100 ? 204 : 224,
      child: DecoratedBox(
        decoration: decoration,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(14, 28, 14, 18),
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 2, 12, 26),
              child: Row(
                children: [
                  Image.asset(
                    Brand.logoAsset,
                    width: 30,
                    height: 30,
                    excludeFromSemantics: true,
                  ),
                  const SizedBox(width: 11),
                  Flexible(
                    child: Text(
                      Brand.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleLarge?.copyWith(
                        color: colors.onSurface,
                        fontSize: 23,
                        fontWeight: FontWeight.w700,
                        letterSpacing: -.7,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            for (final item in items)
              Padding(padding: const EdgeInsets.only(bottom: 6), child: item),
          ],
        ),
      ),
    );
  }

  Widget _destination(BuildContext context, int index, String label) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final selected = index == selectedIndex;
    final foreground = selected ? colors.onPrimary : colors.onSurfaceVariant;
    final disableAnimations = MediaQuery.disableAnimationsOf(context);
    final radius = BorderRadius.circular(compact ? 13 : 14);
    final icon = Icon(
      _icons[index],
      color: foreground,
      size: compact ? 20 : 21,
    );
    final text = Text(
      label,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: theme.textTheme.labelLarge?.copyWith(
        color: foreground,
        fontSize: compact ? 11.5 : 16,
        fontWeight: selected ? FontWeight.w700 : FontWeight.w600,
        height: 1.25,
      ),
    );
    return Semantics(
      key: ValueKey('desktop-destination-$index'),
      button: true,
      selected: selected,
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: radius,
          boxShadow: [
            if (selected && !compact && !MediaQuery.highContrastOf(context))
              BoxShadow(
                color: colors.primary.withValues(alpha: .26),
                blurRadius: 9,
                offset: const Offset(0, 3),
              ),
          ],
        ),
        child: Material(
          color: selected ? colors.primary : Colors.transparent,
          borderRadius: radius,
          clipBehavior: Clip.antiAlias,
          animationDuration: disableAnimations
              ? Duration.zero
              : kThemeAnimationDuration,
          child: InkWell(
            onTap: () => onSelected(index),
            borderRadius: radius,
            splashFactory: disableAnimations ? NoSplash.splashFactory : null,
            hoverColor: foreground.withValues(alpha: .09),
            focusColor: foreground.withValues(alpha: .19),
            highlightColor: foreground.withValues(alpha: .16),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Padding(
                padding: compact
                    ? const EdgeInsets.symmetric(horizontal: 3, vertical: 7)
                    : const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                child: compact
                    ? Column(
                        mainAxisSize: MainAxisSize.min,
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [icon, const SizedBox(height: 3), text],
                      )
                    : Row(
                        children: [
                          icon,
                          const SizedBox(width: 12),
                          Flexible(child: text),
                        ],
                      ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DesktopHeader extends StatelessWidget {
  const _DesktopHeader({
    required this.title,
    required this.wide,
    required this.season,
    required this.workspaceMenu,
  });

  final String title;
  final bool wide;
  final Widget? season;
  final Widget Function(bool compact)? workspaceMenu;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return LayoutBuilder(
      builder: (context, constraints) {
        final compactMenu =
            constraints.maxWidth < 500 ||
            MediaQuery.textScalerOf(context).scale(1) > 1.4;
        return Padding(
          padding: EdgeInsets.fromLTRB(wide ? 24 : 12, 12, wide ? 24 : 12, 8),
          child: Material(
            color: colors.surfaceContainerLow.withValues(alpha: .86),
            shape: StadiumBorder(
              side: BorderSide(
                color: colors.outlineVariant.withValues(alpha: .6),
              ),
            ),
            child: Padding(
              padding: EdgeInsets.symmetric(
                horizontal: wide ? 28 : 16,
                vertical: wide ? 9 : 8,
              ),
              child: Row(
                children: [
                  Expanded(
                    child: Semantics(
                      header: true,
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.headlineLarge?.copyWith(
                          fontSize: wide ? 26 : 23,
                          fontWeight: FontWeight.w700,
                          letterSpacing: -.85,
                        ),
                      ),
                    ),
                  ),
                  if (season case final accent?) ...[
                    accent,
                    const SizedBox(width: 10),
                  ],
                  if (workspaceMenu case final menu?) menu(compactMenu),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

class _DesktopWorkspaceChip extends StatelessWidget {
  const _DesktopWorkspaceChip({
    required this.workspace,
    required this.compact,
    required this.enabled,
  });

  final WorkspaceRecord workspace;
  final bool compact;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Semantics(
      label: compact ? workspace.name : null,
      child: Ink(
        decoration: BoxDecoration(
          color: colors.surfaceContainerLow,
          border: Border.all(color: colors.outlineVariant),
          borderRadius: BorderRadius.circular(24),
        ),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(7, 5, 11, 5),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _WorkspaceAvatar(workspace: workspace),
                if (!compact) ...[
                  const SizedBox(width: 9),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 170),
                    child: Text(
                      workspace.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelLarge?.copyWith(
                        color: enabled
                            ? colors.onSurface
                            : colors.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
                const SizedBox(width: 4),
                Icon(
                  Icons.expand_more_rounded,
                  size: 18,
                  color: colors.onSurfaceVariant,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _WorkspaceAvatar extends StatelessWidget {
  const _WorkspaceAvatar({required this.workspace});

  final WorkspaceRecord workspace;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final initial = workspace.name.characters.first.toUpperCase();
    return ExcludeSemantics(
      child: Container(
        width: 28,
        height: 28,
        decoration: BoxDecoration(
          color: Color.alphaBlend(
            Color(workspace.appearance.accentArgb).withValues(alpha: .18),
            colors.surfaceContainerHigh,
          ),
          shape: BoxShape.circle,
        ),
        padding: const EdgeInsets.all(5),
        child: FittedBox(
          fit: BoxFit.scaleDown,
          child: Text(
            initial,
            style: theme.textTheme.labelMedium?.copyWith(
              color: colors.onSurface,
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
      ),
    );
  }
}
