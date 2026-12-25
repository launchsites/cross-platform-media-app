import 'dart:math' as math;
import 'package:lottie/lottie.dart';
import 'package:material_ui/material_ui.dart';
import 'branding.dart';
import 'connections_page.dart';
import 'workspace_controller.dart';

class OnboardingPage extends StatefulWidget {
  const OnboardingPage({super.key, required this.model, this.preview = false});
  final bool preview;
  final WorkspaceController model;
  @override
  State<OnboardingPage> createState() => _OnboardingPageState();
}

enum _Step { welcome, record, upload, clips, sync, sharing }

class _OnboardingPageState extends State<OnboardingPage> {
  _Step step = _Step.welcome;
  bool working = false;
  String? failure;
  bool forward = true;
  bool? previewUploads;

  void move(int delta) {
    final next = step.index + delta;
    if (working || next < 0 || next >= _Step.values.length) return;
    setState(() {
      forward = delta > 0;
      step = _Step.values[next];
      failure = null;
    });
  }

  Future<void> run(Future<void> Function() action) async {
    if (working) return;
    setState(() {
      working = true;
      failure = null;
    });
    try {
      await action();
    } catch (e) {
      if (mounted) setState(() => failure = WorkspaceController.messageFor(e));
    } finally {
      if (mounted) setState(() => working = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final m = widget.model;
    final theme = Theme.of(context);
    final ipad = theme.platform == TargetPlatform.iOS;
    final reduced = MediaQuery.disableAnimationsOf(context);
    final welcome = step == _Step.welcome;
    final last = step == _Step.sharing;
    final connected = m.connections?.telegram?.ready == true;
    final channel = connected && m.workspace?.storageProviderId == 'telegram';
    final canLink = m.connections?.telegramConfigured == true;
    final (title, description) = switch (step) {
      _Step.welcome => ('Welcome to ${Brand.name}', ''),
      _Step.record =>
        ipad
            ? (
                'Record your gameplay',
                'Connect your console to your iPad with a capture card. Tap Record and play on your TV as usual.',
              )
            : (
                'Record your gameplay',
                'Choose an open game or your whole screen. Then press Record.',
              ),
      _Step.upload => (
        'One shared library',
        'Turn on automatic uploads to save videos to a private Telegram channel. Friends can watch them there, and you can free up space on this device.',
      ),
      _Step.clips => (
        'Save the best bits',
        'Something funny just happened? Tap Highlight to save the last few minutes. Find it later in Clips without searching the whole video.',
      ),
      _Step.sync => (
        'Every angle, in sync',
        'Tap “Prepare for CapCut” to line up everyone’s videos. Then switch between players as you edit.',
      ),
      _Step.sharing when channel => (
        'Your channel is ready',
        'You can change where your videos go at any time in Settings.',
      ),
      _Step.sharing when connected => (
        'Choose your channel',
        'Pick a private Telegram channel for your shared library. Everyone in it can see the videos you upload.',
      ),
      _Step.sharing when canLink => (
        'Share with friends',
        'Sign in to Telegram to choose a private channel. Your first name appears on shared videos. You can change it in Settings.',
      ),
      _Step.sharing => (
        'Ready to record',
        'Your videos stay on this device. You can choose a shared folder later in Settings.',
      ),
    };
    final more = !widget.preview && last && !channel && (connected || canLink);
    final action = !last
        ? 'Next'
        : widget.preview
        ? 'Done'
        : channel || !more
        ? 'Open Studio'
        : connected
        ? 'Choose private channel'
        : 'Sign in with Telegram';
    void finish() {
      if (widget.preview) {
        Navigator.of(context).pop();
        return;
      }
      m.completeOnboarding();
    }

    void primary() {
      if (!last) return move(1);
      if (!more) return finish();
      run(
        () => connected
            ? chooseTelegramChannel(context, m)
            : showTelegramSignIn(context, m),
      );
    }

    return PopScope(
      canPop: welcome && !working,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) move(-1);
      },
      child: Scaffold(
        body: SafeArea(
          child: LayoutBuilder(
            builder: (context, box) {
              final compact = box.maxWidth < 540 || box.maxHeight < 630;
              final height = box.maxHeight;
              final artSize = math.min(
                box.maxWidth * .65,
                (height * .29).clamp(130.0, 285.0),
              );
              final card = Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ExcludeSemantics(
                    child: switch (step) {
                      _Step.welcome => ClipRRect(
                        borderRadius: BorderRadius.circular(artSize * .14),
                        child: Image.asset(
                          Brand.logoAsset,
                          fit: BoxFit.cover,
                          width: artSize * .62,
                          height: artSize * .62,
                        ),
                      ),
                      _Step.record when ipad => SizedBox(
                        height: artSize,
                        width: artSize * 1.4,
                        child: _Consoles(still: reduced),
                      ),
                      _ => OnboardingSticker(
                        name: switch (step) {
                          _Step.record => 'streaming',
                          _Step.upload => 'saved_messages',
                          _Step.clips => 'gallery',
                          _Step.sync => 'schedule',
                          _ => 'private',
                        },
                        size: artSize * .85,
                      ),
                    },
                  ),
                  SizedBox(height: compact ? 24 : 40),
                  Semantics(
                    header: true,
                    liveRegion: true,
                    child: Text(
                      title,
                      textAlign: TextAlign.center,
                      style: theme.textTheme.headlineLarge?.copyWith(
                        fontSize: compact
                            ? 34
                            : welcome
                            ? 54
                            : 46,
                        fontWeight: welcome ? FontWeight.w700 : FontWeight.w600,
                        letterSpacing: -1.1,
                        height: 1.12,
                      ),
                    ),
                  ),
                  if (description.isNotEmpty) ...[
                    SizedBox(height: compact ? 16 : 24),
                    Text(
                      description,
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodyLarge?.copyWith(
                        fontSize: compact ? 18 : 23,
                        fontWeight: FontWeight.w300,
                        letterSpacing: 0,
                        height: 1.43,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                  if (last && channel) ...[
                    const SizedBox(height: 24),
                    SwitchListTile.adaptive(
                      title: const Text('Upload automatically'),
                      subtitle: Text(m.workspace!.name),
                      value: previewUploads ?? m.workspace!.autoShare,
                      onChanged: widget.preview
                          ? (value) => setState(() => previewUploads = value)
                          : working
                          ? null
                          : (value) => run(
                              () => m.saveWorkspace(
                                m.workspace!.copyWith(autoShare: value),
                              ),
                            ),
                    ),
                  ],
                  if (failure != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 18),
                      child: Text(
                        failure!,
                        textAlign: TextAlign.center,
                        style: TextStyle(color: theme.colorScheme.error),
                      ),
                    ),
                ],
              );
              return GestureDetector(
                behavior: HitTestBehavior.translucent,
                onHorizontalDragEnd: (event) {
                  final v = event.primaryVelocity ?? 0;
                  if (v.abs() > 250) move(v < 0 ? 1 : -1);
                },
                child: SingleChildScrollView(
                  key: PageStorageKey(step),
                  padding: EdgeInsets.symmetric(horizontal: compact ? 22 : 44),
                  child: Center(
                    child: ConstrainedBox(
                      constraints: BoxConstraints(
                        maxWidth: 560,
                        minHeight: height,
                      ),
                      child: IntrinsicHeight(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            SizedBox(
                              height: compact ? 58 : 80,
                              child: Row(
                                children: [
                                  if (!welcome)
                                    IconButton(
                                      tooltip: 'Back',
                                      icon: const Icon(
                                        Icons.arrow_back_ios_new_rounded,
                                      ),
                                      onPressed: working
                                          ? null
                                          : () => move(-1),
                                    ),
                                  if (widget.preview) ...[
                                    const Spacer(),
                                    IconButton(
                                      tooltip: 'Close preview',
                                      onPressed: finish,
                                      icon: const Icon(Icons.close_rounded),
                                    ),
                                  ],
                                ],
                              ),
                            ),
                            Expanded(
                              child: Center(
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 16,
                                  ),
                                  child: TweenAnimationBuilder<double>(
                                    key: ValueKey(step),
                                    duration: Duration(
                                      milliseconds: reduced ? 0 : 390,
                                    ),
                                    curve: Curves.easeOutCubic,
                                    tween: Tween(begin: 0, end: 1),
                                    builder: (_, v, child) => Opacity(
                                      opacity: v,
                                      child: Transform.translate(
                                        offset: Offset(
                                          0,
                                          (1 - v) * (forward ? 18 : -18),
                                        ),
                                        child: child,
                                      ),
                                    ),
                                    child: card,
                                  ),
                                ),
                              ),
                            ),
                            SizedBox(height: compact ? 16 : 32),
                            if (!welcome)
                              Semantics(
                                label: 'Step ${step.index} of 5',
                                child: Row(
                                  mainAxisAlignment: MainAxisAlignment.center,
                                  children: [
                                    for (
                                      int i = 1;
                                      i < _Step.values.length;
                                      i++
                                    )
                                      AnimatedContainer(
                                        duration: Duration(
                                          milliseconds: reduced ? 0 : 250,
                                        ),
                                        curve: Curves.easeOut,
                                        margin: const EdgeInsets.symmetric(
                                          horizontal: 4,
                                        ),
                                        height: 8,
                                        width: step.index == i ? 26 : 8,
                                        decoration: BoxDecoration(
                                          borderRadius: BorderRadius.circular(
                                            8,
                                          ),
                                          color: step.index == i
                                              ? const Color(0xff0a84ff)
                                              : theme.colorScheme.onSurface
                                                    .withValues(alpha: .22),
                                        ),
                                      ),
                                  ],
                                ),
                              ),
                            SizedBox(height: compact ? 22 : 34),
                            FilledButton(
                              style: FilledButton.styleFrom(
                                backgroundColor: const Color(0xff086edc),
                                foregroundColor: Colors.white,
                                minimumSize: Size(0, compact ? 58 : 72),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 24,
                                  vertical: 16,
                                ),
                                textStyle: theme.textTheme.labelLarge?.copyWith(
                                  fontSize: compact ? 19 : 23,
                                  fontWeight: FontWeight.w600,
                                ),
                                shape: RoundedRectangleBorder(
                                  borderRadius: BorderRadius.circular(22),
                                ),
                              ),
                              onPressed: working ? null : primary,
                              child: Text(
                                working ? 'Please wait…' : action,
                                textAlign: TextAlign.center,
                              ),
                            ),
                            if (more) ...[
                              const SizedBox(height: 12),
                              TextButton(
                                onPressed: working ? null : finish,
                                child: const Text(
                                  'Set up later',
                                  style: TextStyle(fontSize: 18),
                                ),
                              ),
                            ],
                            SizedBox(
                              height: compact
                                  ? 26
                                  : more
                                  ? 32
                                  : 68,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              );
            },
          ),
        ),
      ),
    );
  }
}

// These slots in the guide's two transparent turntables are Switch 2,
// Series X, PS5 and Series S respectively. Never load the Switch 1 strip.
class _Consoles extends StatefulWidget {
  const _Consoles({required this.still});
  final bool still;
  @override
  State<_Consoles> createState() => _ConsoleState();
}

class _ConsoleState extends State<_Consoles>
    with SingleTickerProviderStateMixin {
  static const models = [
    ('family', 0),
    ('family', 2),
    ('family', 1),
    ('Xbox', 1),
  ];
  late final controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 19200),
  );
  @override
  void didUpdateWidget(_Consoles old) {
    super.didUpdateWidget(old);
    if (old.still != widget.still) animate();
  }

  @override
  void initState() {
    super.initState();
    animate();
  }

  void animate() {
    if (widget.still) {
      controller.stop();
      controller.value = 0;
    } else {
      controller.repeat();
    }
  }

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    const width = 896 / 3;
    return FittedBox(
      child: SizedBox(
        width: width - 2,
        height: 310,
        child: Stack(
          children: [
            for (final (index, (film, slot)) in models.indexed)
              if (!widget.still || index == 0)
                AnimatedBuilder(
                  animation: controller,
                  child: ClipRect(
                    child: SizedBox(
                      width: width - 2,
                      height: 310,
                      child: Stack(
                        children: [
                          Positioned(
                            left: -width * slot - 1,
                            top: -97,
                            width: 896,
                            height: 504,
                            child: Image.asset(
                              'assets/guide/$film${widget.still ? '-still' : ''}.webp',
                              filterQuality: FilterQuality.medium,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                  builder: (context, child) {
                    final position = (controller.value * 4 - index + 4) % 4;
                    final t = Curves.easeInOutCubic.transform(
                      ((position - .87) / .13).clamp(0, 1),
                    );
                    final incoming = position >= 3;
                    if (position > 1 && position < 3.87) {
                      return const SizedBox.shrink();
                    }
                    final fraction = incoming
                        ? Curves.easeInOutCubic.transform(
                            ((position - 3.87) / .13).clamp(0, 1),
                          )
                        : 1 - t;
                    return Opacity(
                      opacity: fraction,
                      child: Transform.translate(
                        offset: Offset(
                          (1 - fraction) * (incoming ? 130 : -130),
                          0,
                        ),
                        child: Transform.scale(
                          scale: .84 + .16 * fraction,
                          child: child,
                        ),
                      ),
                    );
                  },
                ),
          ],
        ),
      ),
    );
  }
}

class OnboardingSticker extends StatelessWidget {
  const OnboardingSticker({super.key, required this.name, required this.size});
  final String name;
  final double size;

  @override
  Widget build(BuildContext context) {
    final still = Image.asset(
      'assets/guide/intro-$name.png',
      width: size,
      height: size,
      fit: BoxFit.contain,
    );
    if (MediaQuery.disableAnimationsOf(context)) return still;
    return Lottie.asset(
      'assets/guide/utyan_$name.json',
      key: ValueKey(name),
      width: size,
      height: size,
      fit: BoxFit.contain,
      frameBuilder: (_, child, composition) =>
          composition == null ? still : child,
      errorBuilder: (_, _, _) => still,
    );
  }
}
