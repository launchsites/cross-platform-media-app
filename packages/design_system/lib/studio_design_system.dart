import 'package:material_ui/material_ui.dart';

abstract final class StudioTokens {
  static const accent = Color(0xff5865e8);
  static const gap = 24.0;
  static const radius = 24.0;
  static ThemeData theme(
    Brightness brightness, {
    Color accent = accent,
    String? fontFamily,
  }) {
    final dark = brightness == Brightness.dark;
    final blue = accent == StudioTokens.accent
        ? const Color(0xff006bda)
        : accent;
    final scheme =
        ColorScheme.fromSeed(
          seedColor: blue,
          brightness: brightness,
          surface: dark ? const Color(0xff202123) : const Color(0xfff2f5fa),
        ).copyWith(
          primary: accent == StudioTokens.accent
              ? (dark ? const Color(0xff58e7e0) : blue)
              : null,
          onPrimary: dark && accent == StudioTokens.accent
              ? const Color(0xff07282a)
              : null,
          primaryContainer: dark && accent == StudioTokens.accent
              ? const Color(0xff164546)
              : null,
          onPrimaryContainer: dark && accent == StudioTokens.accent
              ? const Color(0xff88fff3)
              : null,
          surfaceContainer: dark ? const Color(0xff313338) : null,
          surfaceContainerHigh: dark ? const Color(0xff3c3e42) : null,
          surfaceContainerLowest: dark ? const Color(0xff18191c) : null,
          onSurface: dark ? const Color(0xfff3f6fb) : const Color(0xff121923),
          onSurfaceVariant: dark
              ? const Color(0xffc1c6ce)
              : const Color(0xff526174),
          surfaceContainerLow: dark ? const Color(0xff2c2e32) : Colors.white,
          outlineVariant: dark
              ? const Color(0xff494c51)
              : const Color(0xffdfe6ee),
        );
    return ThemeData(
      useMaterial3: true,
      splashFactory: NoSplash.splashFactory,
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          side: BorderSide.none,
          backgroundColor: scheme.primary.withValues(alpha: .09),
          minimumSize: const Size(48, 48),
          shape: const StadiumBorder(),
        ),
      ),
      fontFamily: fontFamily,
      colorScheme: scheme,
      scaffoldBackgroundColor: scheme.surface,
      navigationRailTheme: NavigationRailThemeData(
        backgroundColor: scheme.surface,
        selectedIconTheme: IconThemeData(color: scheme.primary),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: scheme.onSurface.withValues(alpha: .06),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(22),
          borderSide: BorderSide.none,
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          minimumSize: const Size(48, 52),
          shape: const StadiumBorder(),
        ),
      ),
      textTheme: const TextTheme(
        headlineLarge: TextStyle(
          fontSize: 36,
          fontWeight: FontWeight.w600,
          letterSpacing: -1.2,
        ),
        headlineSmall: TextStyle(
          fontSize: 24,
          fontWeight: FontWeight.w600,
          letterSpacing: -.5,
        ),
        bodyLarge: TextStyle(fontSize: 16, height: 1.5),
        bodyMedium: TextStyle(fontSize: 14, height: 1.45),
      ),
      dividerTheme: DividerThemeData(
        color: scheme.outlineVariant.withValues(alpha: .5),
        space: 1,
      ),
    );
  }
}

/// A static wash under the floating controls, with no live blur over video.
class StudioBackdrop extends StatelessWidget {
  const StudioBackdrop({
    super.key,
    required this.child,
    this.safeBottom = true,
  });
  final bool safeBottom;
  final Widget child;
  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: dark
              ? const [Color(0xff252629), Color(0xff202123), Color(0xff1c1d20)]
              : const [Color(0xffd9efff), Color(0xfff4f8fc), Color(0xffe6e6ff)],
        ),
      ),
      child: SafeArea(bottom: safeBottom, child: child),
    );
  }
}

class QuietPanel extends StatelessWidget {
  final Widget child;
  final EdgeInsetsGeometry padding;
  const QuietPanel({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(24),
  });
  @override
  Widget build(BuildContext context) => DecoratedBox(
    decoration: BoxDecoration(
      color: Theme.of(
        context,
      ).colorScheme.surfaceContainerLow.withValues(alpha: .9),
      boxShadow: const [
        BoxShadow(
          color: Color(0x0d16385a),
          blurRadius: 22,
          offset: Offset(0, 6),
        ),
      ],
      borderRadius: BorderRadius.circular(StudioTokens.radius),
    ),
    child: Padding(padding: padding, child: child),
  );
}

class EmptyState extends StatelessWidget {
  final IconData icon;
  final String title, detail;
  final Widget? action;
  const EmptyState({
    super.key,
    required this.icon,
    required this.title,
    required this.detail,
    this.action,
  });
  @override
  Widget build(BuildContext context) => Center(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 480),
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 48, color: Theme.of(context).colorScheme.primary),
            const SizedBox(height: 24),
            Text(
              title,
              style: Theme.of(context).textTheme.headlineSmall,
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            Text(detail, textAlign: TextAlign.center),
            if (action != null) ...[const SizedBox(height: 24), action!],
          ],
        ),
      ),
    ),
  );
}
