import 'dart:io';
import 'dart:math' as math;
import 'package:material_ui/material_ui.dart';
import 'branding.dart';
import 'capture_guide.dart';
import 'connections_page.dart';
import 'capture_preview.dart';
import 'workspace_controller.dart';

class OnboardingPage extends StatefulWidget {
  final WorkspaceController model;
  final Future<void> Function() chooseSource, chooseSharing;
  final Widget? audioControls;
  const OnboardingPage({
    super.key,
    required this.model,
    required this.chooseSource,
    required this.chooseSharing,
    this.audioControls,
  });
  @override
  State<OnboardingPage> createState() => _OnboardingPageState();
}

class _OnboardingPageState extends State<OnboardingPage> {
  int step = 0;
  bool working = false;
  String? failure;
  Future<void> run(Future<void> Function() action) async {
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
    if (step == 1 && Theme.of(context).platform == TargetPlatform.iOS) {
      return CaptureGuide(
        model: widget.model,
        onClose: () => setState(() => step = 0),
        onSkip: () => setState(() => step = 2),
        onFinish: () => setState(() => step = 2),
      );
    }
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(32),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Image.asset(Brand.logoAsset, width: 56, height: 56),
                  const SizedBox(height: 32),
                  Text(switch (step) {
                    0 => 'Welcome to ${Brand.name}',
                    1 => 'Connect your equipment',
                    _ => 'Choose where footage goes',
                  }, style: Theme.of(context).textTheme.headlineLarge),
                  const SizedBox(height: 16),
                  Text(switch (step) {
                    0 =>
                      widget.model.connections?.telegramConfigured == true
                          ? 'Sign in to share videos with friends. You can also record without an account.'
                          : 'Record your gameplay and keep your videos together.',
                    1 =>
                      Platform.isIOS
                          ? 'Connect your HDMI capture card, then choose its video and USB audio input. You can test an internal camera in advanced settings.'
                          : 'We’ll prepare an isolated recording engine. Your existing recording software and settings stay separate.',
                    _ =>
                      'Record locally now, or choose a folder shared with your workspace. Automatic sharing is always your choice.',
                  }),
                  const SizedBox(height: 24),
                  LinearProgressIndicator(value: (step + 1) / 3),
                  const SizedBox(height: 32),
                  if (step == 0 &&
                      widget.model.connections?.telegramConfigured == true) ...[
                    if (widget.model.connections?.telegram?.ready == true)
                      Text('Telegram connected · ${widget.model.creatorName}')
                    else ...[
                      FilledButton.icon(
                        onPressed: working
                            ? null
                            : () => run(() async {
                                await showTelegramSignIn(context, widget.model);
                                if (mounted &&
                                    widget.model.connections?.telegram?.ready ==
                                        true) {
                                  setState(() => step = 1);
                                }
                              }),
                        icon: const Icon(Icons.send_rounded),
                        label: const Text('Sign in with Telegram'),
                      ),
                      const SizedBox(height: 12),
                      const Text(
                        'Studio uses your Telegram first name on videos you share. You can change it in Settings.',
                      ),
                    ],
                  ],
                  if (step == 1) ...[
                    if (widget.model.notice != null) Text(widget.model.notice!),
                    if (widget.model.error != null)
                      Text(
                        widget.model.error!,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    const SizedBox(height: 16),
                    OutlinedButton.icon(
                      onPressed: working
                          ? null
                          : () => run(widget.model.prepareEquipment),
                      icon: const Icon(Icons.usb),
                      label: Text(
                        Platform.isWindows
                            ? 'Prepare recording equipment'
                            : 'Check permissions and equipment',
                      ),
                    ),
                    const SizedBox(height: 12),
                    OutlinedButton.icon(
                      onPressed: working
                          ? null
                          : () => run(widget.chooseSource),
                      icon: const Icon(Icons.videocam_outlined),
                      label: Text(
                        widget.model.recorder?.source?.name ??
                            'Choose and preview video source',
                      ),
                    ),
                    if (widget.model.recorder?.source != null) ...[
                      if ((widget.model.format, widget.model.fps)
                          case (final format?, final rate?)
                          when Theme.of(context).platform ==
                              TargetPlatform.iOS) ...[
                        const SizedBox(height: 8),
                        Text(
                          '${format.label} · ${rate.toStringAsFixed(rate % 1 == 0 ? 0 : 2)} FPS',
                        ),
                      ],
                      const SizedBox(height: 20),
                      ClipRRect(
                        borderRadius: BorderRadius.circular(12),
                        child: LayoutBuilder(
                          builder: (context, constraints) => SizedBox(
                            height: math.max(
                              constraints.maxWidth * 9 / 16,
                              220 * MediaQuery.textScalerOf(context).scale(1),
                            ),
                            child: ColoredBox(
                              color: const Color(0xff101116),
                              child: CapturePreview(model: widget.model),
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 16),
                      if (widget.audioControls != null) widget.audioControls!,
                      if (Platform.isIOS) ...[
                        Text(
                          widget.model.audioNames['game'] ??
                              'No audio input selected',
                        ),
                        if (widget.model.audioMeters.any(
                          (m) => m['slot'] == 'game',
                        ))
                          LinearProgressIndicator(
                            value:
                                ((widget.model.audioMeters.firstWhere(
                                              (m) => m['slot'] == 'game',
                                            )['peak']
                                            as num)
                                        .toDouble())
                                    .clamp(0, 1),
                            semanticsLabel: 'Capture audio activity',
                          ),
                      ],
                    ],
                    const SizedBox(height: 16),
                    const Text(
                      'Let everyone in your conversation know when audio is recorded or shared.',
                    ),
                  ],
                  if (step == 2) ...[
                    if (widget.model.connections?.telegram?.ready == true) ...[
                      FilledButton.icon(
                        onPressed: working
                            ? null
                            : () => run(() async {
                                await Navigator.of(context).push(
                                  MaterialPageRoute<void>(
                                    builder: (_) =>
                                        ConnectionsPage(model: widget.model),
                                  ),
                                );
                              }),
                        icon: const Icon(Icons.send_rounded),
                        label: const Text('Choose a private Telegram channel'),
                      ),
                      const SizedBox(height: 12),
                    ],
                    OutlinedButton.icon(
                      onPressed: working
                          ? null
                          : () => run(widget.chooseSharing),
                      icon: const Icon(Icons.folder_shared_outlined),
                      label: const Text('Choose workspace sharing folder'),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      widget.model.workspace?.autoShare == true
                          ? 'Automatic sharing is enabled for ${widget.model.workspace!.name}.'
                          : 'Automatic sharing is off. You can enable it in Settings.',
                    ),
                  ],
                  if (failure != null) ...[
                    const SizedBox(height: 16),
                    Text(
                      failure!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  ],
                  const SizedBox(height: 32),
                  Wrap(
                    spacing: 16,
                    runSpacing: 12,
                    children: [
                      if (step > 0)
                        TextButton(
                          onPressed: working
                              ? null
                              : () => setState(() => step--),
                          child: const Text('Back'),
                        ),
                      FilledButton(
                        onPressed: working
                            ? null
                            : () => run(() async {
                                if (step < 2) {
                                  setState(() => step++);
                                } else {
                                  widget.model.completeOnboarding();
                                }
                              }),
                        child: Text(
                          working
                              ? 'Preparing…'
                              : step == 2
                              ? 'Open your studio'
                              : step == 0 &&
                                    widget
                                            .model
                                            .connections
                                            ?.telegramConfigured ==
                                        true &&
                                    widget.model.connections?.telegram?.ready !=
                                        true
                              ? 'Continue without Telegram'
                              : 'Continue',
                        ),
                      ),
                      if (step == 1)
                        TextButton(
                          onPressed: working
                              ? null
                              : () => setState(() => step = 2),
                          child: const Text('Connect equipment later'),
                        ),
                    ],
                  ),
                  if (step == 2) ...[
                    const SizedBox(height: 20),
                    Text(
                      widget.model.canRecord
                          ? 'Your selected source is ready for a short test recording.'
                          : 'Your studio is set up. Choose your recording equipment when you are ready.',
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
