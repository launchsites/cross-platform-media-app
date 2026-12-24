import 'package:material_ui/material_ui.dart';
import 'branding.dart';
import 'capture_guide.dart';
import 'connections_page.dart';
import 'workspace_controller.dart';

class OnboardingPage extends StatefulWidget {
  final WorkspaceController model;
  final Future<void> Function() chooseSharing;
  const OnboardingPage({
    super.key,
    required this.model,
    required this.chooseSharing,
  });
  @override
  State<OnboardingPage> createState() => _OnboardingPageState();
}

enum _Step { welcome, guide, sharing }

class _OnboardingPageState extends State<OnboardingPage> {
  _Step step = _Step.welcome;
  bool working = false;
  String? failure;

  void go(_Step next) => setState(() {
    failure = null;
    step = next;
  });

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
    final theme = Theme.of(context);
    final ipad = theme.platform == TargetPlatform.iOS;
    final welcome = step == _Step.welcome;
    final connected = widget.model.connections?.telegram?.ready == true;
    final signIn =
        !connected && widget.model.connections?.telegramConfigured == true;
    final next = ipad ? _Step.guide : _Step.sharing;
    final workspace = widget.model.workspace;
    final small = MediaQuery.sizeOf(context).width < 480;
    final reduced = MediaQuery.disableAnimationsOf(context);
    final copy = theme.textTheme.bodyLarge?.copyWith(
      fontSize: small ? 17 : 19,
      height: 1.45,
      color: theme.colorScheme.onSurfaceVariant,
    );
    final hint = theme.textTheme.bodyMedium?.copyWith(
      height: 1.5,
      color: theme.colorScheme.onSurfaceVariant,
    );
    final primary = FilledButton.styleFrom(
      minimumSize: const Size(0, 56),
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
      textStyle: theme.textTheme.titleMedium,
    );
    return TweenAnimationBuilder<double>(
      key: ValueKey(step),
      tween: Tween(begin: 0, end: 1),
      duration: reduced ? Duration.zero : const Duration(milliseconds: 260),
      curve: Curves.easeOutCubic,
      builder: (context, value, child) => Opacity(
        opacity: value,
        child: Transform.translate(
          offset: Offset(0, reduced ? 0 : 14 * (1 - value)),
          child: child,
        ),
      ),
      child: step == _Step.guide
          ? CaptureGuide(
              model: widget.model,
              onClose: () => go(_Step.welcome),
              onSkip: () => go(_Step.sharing),
              onFinish: () => go(_Step.sharing),
            )
          : Scaffold(
              body: SafeArea(
                child: Center(
                  child: SingleChildScrollView(
                    padding: EdgeInsets.symmetric(
                      horizontal: small ? 24 : 40,
                      vertical: 40,
                    ),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 480),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Center(
                            child: welcome
                                ? ClipRRect(
                                    borderRadius: BorderRadius.circular(22),
                                    child: Image.asset(
                                      Brand.logoAsset,
                                      width: 88,
                                      height: 88,
                                    ),
                                  )
                                : Icon(
                                    Icons.video_library_outlined,
                                    size: 64,
                                    color: theme.colorScheme.primary,
                                  ),
                          ),
                          const SizedBox(height: 32),
                          Semantics(
                            header: true,
                            child: Text(
                              welcome
                                  ? 'Welcome to ${Brand.name}'
                                  : 'Your recordings',
                              textAlign: TextAlign.center,
                              style: theme.textTheme.headlineLarge?.copyWith(
                                fontSize: small ? 32 : 40,
                                fontWeight: FontWeight.w700,
                                letterSpacing: -.8,
                              ),
                            ),
                          ),
                          const SizedBox(height: 18),
                          Text(
                            welcome
                                ? ipad
                                      ? 'Connect a capture card to record your console on this iPad.'
                                      : 'Record a game or your whole screen. Choose what to capture when you’re ready.'
                                : ipad
                                ? 'Videos are saved on this iPad. You can also share them with friends.'
                                : 'Videos are saved on this PC. You can also share them with friends.',
                            textAlign: TextAlign.center,
                            style: copy,
                          ),
                          const SizedBox(height: 40),
                          if (welcome) ...[
                            if (signIn) ...[
                              FilledButton.icon(
                                style: primary,
                                onPressed: working
                                    ? null
                                    : () => run(() async {
                                        await showTelegramSignIn(
                                          context,
                                          widget.model,
                                        );
                                        if (mounted &&
                                            widget
                                                    .model
                                                    .connections
                                                    ?.telegram
                                                    ?.ready ==
                                                true) {
                                          go(next);
                                        }
                                      }),
                                icon: const Icon(Icons.send_rounded),
                                label: const Text('Sign in with Telegram'),
                              ),
                              const SizedBox(height: 12),
                              TextButton(
                                onPressed: working ? null : () => go(next),
                                child: const Text('Continue without Telegram'),
                              ),
                              const SizedBox(height: 24),
                              Text(
                                'Sign in to share videos in a private channel. Shared videos show your Telegram first name unless you change it in Settings.',
                                style: hint,
                                textAlign: TextAlign.center,
                              ),
                            ] else ...[
                              if (connected) ...[
                                Text(
                                  'Telegram connected · ${widget.model.creatorName}',
                                  textAlign: TextAlign.center,
                                  style: hint,
                                ),
                                const SizedBox(height: 20),
                              ],
                              FilledButton(
                                style: primary,
                                onPressed: working ? null : () => go(next),
                                child: const Text('Continue'),
                              ),
                            ],
                          ] else ...[
                            if (connected) ...[
                              OutlinedButton.icon(
                                onPressed: working
                                    ? null
                                    : () => run(() async {
                                        await Navigator.of(context).push(
                                          MaterialPageRoute<void>(
                                            builder: (_) => ConnectionsPage(
                                              model: widget.model,
                                              sharingOnly: true,
                                            ),
                                          ),
                                        );
                                      }),
                                icon: const Icon(Icons.send_rounded),
                                label: const Text(
                                  'Choose a private Telegram channel',
                                ),
                              ),
                              const SizedBox(height: 16),
                            ],
                            OutlinedButton.icon(
                              onPressed: working
                                  ? null
                                  : () => run(widget.chooseSharing),
                              icon: const Icon(Icons.folder_shared_outlined),
                              label: const Text('Choose a shared folder'),
                            ),
                            const SizedBox(height: 20),
                            Text(
                              workspace?.autoShare == true
                                  ? 'Automatic sharing is enabled for ${workspace!.name}.'
                                  : 'Automatic sharing is off. You can enable it in Settings.',
                              textAlign: TextAlign.center,
                              style: hint,
                            ),
                            const SizedBox(height: 40),
                            FilledButton(
                              style: primary,
                              onPressed: working
                                  ? null
                                  : () => run(() async {
                                      widget.model.completeOnboarding();
                                    }),
                              child: const Text('Open your studio'),
                            ),
                            const SizedBox(height: 12),
                            TextButton(
                              onPressed: working
                                  ? null
                                  : () =>
                                        go(ipad ? _Step.guide : _Step.welcome),
                              child: const Text('Back'),
                            ),
                          ],
                          if (failure != null) ...[
                            const SizedBox(height: 20),
                            Text(
                              failure!,
                              textAlign: TextAlign.center,
                              style: TextStyle(color: theme.colorScheme.error),
                            ),
                          ],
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
