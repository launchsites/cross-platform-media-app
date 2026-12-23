import 'dart:async';
import 'dart:io';
import 'package:material_ui/material_ui.dart';
import 'package:studio_core/studio_core.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';
import 'package:url_launcher/url_launcher.dart';
import 'capture_format_choice.dart';
import 'capture_preview.dart';
import 'console_film.dart';
import 'workspace_controller.dart';

const _families = {
  'Nintendo': {
    'switch2': 'Nintendo Switch 2',
    'oled': 'Nintendo Switch OLED',
    'switch': 'Nintendo Switch',
    'lite': 'Nintendo Switch Lite',
  },
  'PlayStation': {
    'ps5Pro': 'PS5 Pro',
    'ps5Slim': 'PS5 Slim',
    'ps5': 'PS5',
    'ps4Pro': 'PS4 Pro',
    'ps4Slim': 'PS4 Slim',
    'ps4': 'PS4',
  },
  'Xbox': {
    'seriesX': 'Xbox Series X',
    'seriesS': 'Xbox Series S',
    'xboxOneX': 'Xbox One X',
    'xboxOneS': 'Xbox One S',
    'xboxOne': 'Xbox One',
  },
  'PC': {'pc': 'PC'},
  'Other': {'other': 'Other HDMI device'},
};

// Single-model generations skip the variant page.
const _generations = {
  'Nintendo': ['switch2', 'switch'],
  'PlayStation': ['ps5', 'ps4'],
  'Xbox': ['seriesX', 'seriesS', 'xboxOne'],
};
const _variants = {
  'ps5': {'ps5Pro': 'Pro', 'ps5': 'Regular', 'ps5Slim': 'Slim'},
  'ps4': {'ps4Pro': 'Pro', 'ps4': 'Regular', 'ps4Slim': 'Slim'},
  'switch': {'oled': 'OLED', 'switch': 'Regular', 'lite': 'Lite'},
  'xboxOne': {'xboxOneX': 'One X', 'xboxOneS': 'One S', 'xboxOne': 'Regular'},
};

bool isGuideUgreen(String name) =>
    RegExp(r'\bugreen[\s_-]*25773\b', caseSensitive: false).hasMatch(name);

enum _Page {
  intro,
  family,
  console,
  variant,
  unsupported,
  kit,
  usb,
  source,
  input,
  output,
  access,
  preview,
}

class CaptureGuide extends StatefulWidget {
  final WorkspaceController model;
  final VoidCallback onClose, onFinish;
  final VoidCallback? onSkip;
  const CaptureGuide({
    super.key,
    required this.model,
    required this.onClose,
    required this.onFinish,
    this.onSkip,
  });
  @override
  State<CaptureGuide> createState() => _CaptureGuideState();
}

class _CaptureGuideState extends State<CaptureGuide> {
  final history = <(_Page, String, String, String)>[];
  String generation = '';
  _Page page = _Page.intro;
  String family = 'Nintendo', device = 'switch';
  String? _detectedCard;
  bool get ugreen => isGuideUgreen(_detectedCard ?? '');
  bool working = false, denied = false;
  String? issue;
  WorkspaceController get m => widget.model;
  bool get locked =>
      working ||
      m.busy ||
      m.recording ||
      m.broadcastHealth.active ||
      m.streamingBusy ||
      m.finalizingCapture;
  bool get dock => family == 'Nintendo';
  String get name => _families[family]![device]!;
  StreamSubscription<EngineEvent>? _hotplug;
  int _scan = 0;
  @override
  void initState() {
    super.initState();
    final engine = m.recorder?.engine;
    if (engine is AppleRecordingEngine) {
      // Discovery only. Opening the guide must not prepare audio or request access.
      _hotplug = engine.events.listen(
        (e) {
          if (e.type == 'sourcesChanged' || e.type == 'sourceUnavailable') {
            unawaited(_identify(engine));
          }
        },
        onError: (Object _) {
          if (mounted) {
            _scan++;
            setState(() => _detectedCard = null);
          }
        },
      );
      unawaited(_identify(engine));
    }
  }

  Future<void> _identify(AppleRecordingEngine engine) async {
    final scan = ++_scan;
    String? detected;
    try {
      final cards = (await engine.sources()).where(
        (s) => s.kind == SourceKind.captureCard,
      );
      if (cards.length == 1) detected = cards.single.name;
    } catch (_) {
      /* A generic diagram remains usable without discovery. */
    }
    if (mounted && scan == _scan && detected != _detectedCard) {
      setState(() => _detectedCard = detected);
    }
  }

  @override
  void dispose() {
    _hotplug?.cancel();
    super.dispose();
  }

  void go(
    _Page next, {
    String? selectedFamily,
    String? selectedGeneration,
    String? selectedDevice,
  }) {
    setState(() {
      history.add((page, family, generation, device));
      family = selectedFamily ?? family;
      generation = selectedGeneration ?? generation;
      device = selectedDevice ?? device;
      page = next;
      issue = null;
    });
  }

  void back() {
    if (working) return;
    if (history.isEmpty) {
      widget.onClose();
      return;
    }
    setState(() {
      final previous = history.removeLast();
      page = previous.$1;
      family = previous.$2;
      generation = previous.$3;
      device = previous.$4;
      issue = null;
    });
  }

  Future<T?> pick<T>(
    String title,
    String hint,
    List<T> options,
    String Function(T) label,
  ) => showDialog<T>(
    context: context,
    builder: (c) => SimpleDialog(
      title: Text(title),
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(24, 4, 24, 16),
          child: Text(hint),
        ),
        for (final option in options)
          SimpleDialogOption(
            onPressed: () => Navigator.pop(c, option),
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 8),
              child: Text(
                label(option),
                style: Theme.of(c).textTheme.titleMedium,
              ),
            ),
          ),
        SimpleDialogOption(
          onPressed: () => Navigator.pop(c),
          child: const Text('Cancel'),
        ),
      ],
    ),
  );

  Future<void> connect() async {
    if (locked) return;
    setState(() {
      working = true;
      issue = null;
      denied = false;
    });
    try {
      if (m.phase != CapturePhase.ready || m.error != null) {
        await m.prepareEquipment();
      } else {
        await m.refreshSources();
      }
      if (!mounted) return;
      if (m.error != null || m.phase != CapturePhase.ready) {
        denied = m.error == AppleRecordingEngine.capturePermissionPrompt;
        issue = denied
            ? 'Open Settings → Apps → Studio. Turn on Camera and Microphone, then come back and try again.'
            : m.error ??
                  'Check that the card is connected to your iPad, then try again.';
        return;
      }
      final cards = m.sources
          .where((s) => s.kind == SourceKind.captureCard)
          .toList();
      if (cards.isEmpty) {
        issue =
            'Your iPad can’t see a capture card yet. Plug its USB cable directly into the iPad, then try again.';
        return;
      }
      final source = cards.length == 1
          ? cards.single
          : await pick(
              'Choose your capture card',
              'Pick the card connected to your console.',
              cards,
              (s) => s.name,
            );
      if (source == null || !mounted) return;
      _scan++;
      _detectedCard = cards.length == 1 ? source.name : null;
      if (m.recorder?.source?.id != source.id) {
        final preferred = preferredIpadCaptureFormat(source);
        if (preferred == null) {
          issue =
              'This card isn’t offering a recording format Studio can use. Try 1080p on your console.';
          return;
        }
        final routes = (await m.audioInputs())
            .where((a) => a.external)
            .toList();
        if (!mounted) return;
        if (routes.isEmpty) {
          issue =
              'We found the card, but its sound input is missing. Unplug the USB cable, plug it back in and try again.';
          return;
        }
        // Never silently select an unrelated external microphone.
        final audio =
            routes.length == 1 &&
                routes.single.name.trim().isNotEmpty &&
                routes.single.name.trim().toLowerCase() ==
                    source.name.trim().toLowerCase()
            ? routes.single
            : await pick(
                'Choose game sound',
                'Select the USB input on your capture card. Leave headsets and microphones unselected.',
                routes,
                (a) => a.name,
              );
        if (!mounted || audio == null) return;
        await m.selectAudioInput(audio);
        if (!mounted) return;
        await m.selectSource(
          source,
          selectedFormat: preferred.$1,
          rate: preferred.$2,
        );
      }
      if (mounted && page != _Page.preview) go(_Page.preview);
    } catch (e) {
      if (mounted) {
        issue = WorkspaceController.messageFor(e);
        denied = issue == AppleRecordingEngine.capturePermissionPrompt;
      }
    } finally {
      if (mounted) setState(() => working = false);
    }
  }

  Widget choice(
    String text,
    IconData? icon,
    VoidCallback tap, {
    bool primary = false,
  }) {
    final row = Row(
      children: [
        if (icon != null) ...[Icon(icon, size: 26), const SizedBox(width: 16)],
        Expanded(
          child: Text(
            text,
            style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w600),
          ),
        ),
        const Icon(Icons.chevron_right_rounded),
      ],
    );
    final callback = working ? null : tap;
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: primary
          ? FilledButton(
              onPressed: callback,
              style: FilledButton.styleFrom(
                padding: const EdgeInsets.all(19),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(21),
                ),
              ),
              child: row,
            )
          : FilledButton.tonal(
              onPressed: callback,
              style: FilledButton.styleFrom(
                padding: const EdgeInsets.all(19),
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(21),
                ),
              ),
              child: row,
            ),
    );
  }

  Widget heading(String title, String subtitle) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        title,
        style: Theme.of(context).textTheme.headlineLarge?.copyWith(
          fontWeight: FontWeight.w700,
          letterSpacing: -.9,
        ),
      ),
      const SizedBox(height: 10),
      Text(
        subtitle,
        style: Theme.of(context).textTheme.titleMedium?.copyWith(
          fontSize: 18,
          height: 1.4,
          fontWeight: FontWeight.w400,
        ),
      ),
      const SizedBox(height: 16),
    ],
  );

  void chooseFamily(String id) => go(
    _generations.containsKey(id) ? _Page.console : _Page.kit,
    selectedFamily: id,
    selectedDevice: _families[id]!.keys.first,
  );

  Widget consoleCards(
    String film,
    List<String> ids,
    String Function(String) name,
    ValueChanged<String> select,
  ) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final still = MediaQuery.disableAnimationsOf(context);
    return LayoutBuilder(
      builder: (context, box) {
        const gap = 14.0;
        final minWidth = MediaQuery.textScalerOf(context).scale(18) * 9.6;
        final columns =
            box.maxWidth >= minWidth * ids.length + gap * (ids.length - 1)
            ? ids.length
            : 1;
        final width = (box.maxWidth - gap * (columns - 1)) / columns;
        return Wrap(
          spacing: gap,
          runSpacing: gap,
          children: [
            for (var i = 0; i < ids.length; i++)
              SizedBox(
                width: width,
                child: FilledButton(
                  key: ValueKey('console-card-${ids[i]}'),
                  onPressed: working ? null : () => select(ids[i]),
                  style: FilledButton.styleFrom(
                    backgroundColor: colors.surfaceContainerHigh,
                    foregroundColor: colors.onSurface,
                    padding: const EdgeInsets.fromLTRB(10, 14, 10, 20),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(26),
                    ),
                    side: BorderSide(
                      color: colors.outlineVariant.withValues(alpha: .42),
                    ),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      SizedBox(
                        width: double.infinity,
                        height: (width * .79).clamp(130.0, 200.0),
                        child: ExcludeSemantics(
                          child: RepaintBoundary(
                            child: ConsoleFilm(
                              key: ValueKey((film, i, still)),
                              film: film,
                              still: still,
                              slot: i,
                              slots: ids.length,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        name(ids[i]),
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontSize: 18,
                          fontWeight: FontWeight.w600,
                          letterSpacing: -.35,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  List<Widget> get content {
    final steps = [
      _Page.kit,
      _Page.usb,
      _Page.source,
      _Page.input,
      _Page.output,
      _Page.access,
    ];
    final index = steps.indexOf(page);
    final power = device == 'switch2'
        ? 'Use the Switch 2 dock, power supply and Ultra High Speed HDMI cable.'
        : 'Connect the dock’s power adapter to a wall socket.';
    switch (page) {
      case _Page.intro:
        return [
          heading(
            'Connect your capture card',
            'Use your iPad to record the picture and sound from your console.',
          ),
          const _Diagram(film: 'intro'),
          choice(
            'Show me how',
            Icons.cable_rounded,
            () => go(_Page.family),
            primary: true,
          ),
          choice(
            'Already plugged in',
            Icons.usb_rounded,
            () => go(_Page.access),
          ),
          TextButton(
            onPressed: () => showConsoleCredits(context),
            child: const Text('Model credits'),
          ),
        ];
      case _Page.family:
        return [
          heading(
            'What are you playing on?',
            'Choose the device sending the picture.',
          ),
          consoleCards(
            'family',
            _generations.keys.toList(),
            (id) => id,
            chooseFamily,
          ),
          choice('PC', Icons.computer_rounded, () => chooseFamily('PC')),
          choice(
            'Other',
            Icons.devices_other_rounded,
            () => chooseFamily('Other'),
          ),
        ];
      case _Page.console:
        return [
          heading('Which $family?', 'Choose your console.'),
          consoleCards(
            family,
            _generations[family]!,
            (id) => _families[family]![id]!,
            (id) {
              if (_variants.containsKey(id)) {
                go(_Page.variant, selectedGeneration: id);
              } else {
                go(_Page.kit, selectedDevice: id);
              }
            },
          ),
        ];
      case _Page.variant:
        return [
          heading(
            'Which ${_families[family]![generation]}?',
            'Choose your model.',
          ),
          _Diagram(
            film: switch (generation) {
              'ps5' => 'heroPS5',
              'ps4' => 'heroPS4',
              'switch' => 'heroSwitch',
              _ => 'heroOne',
            },
          ),
          for (final entry in _variants[generation]!.entries)
            choice(entry.value, null, () {
              go(
                entry.key == 'lite' ? _Page.unsupported : _Page.kit,
                selectedDevice: entry.key,
              );
            }),
        ];
      case _Page.unsupported:
        return [
          heading(
            'Switch Lite has no TV output',
            'A Switch Lite can’t send video to an HDMI capture card. Use a dockable Switch or another console.',
          ),
          const _Diagram(film: 'heroSwitch'),
          choice('Choose another model', Icons.swap_horiz_rounded, back),
        ];
      case _Page.kit:
      case _Page.source:
      case _Page.input:
      case _Page.output:
      case _Page.usb:
        final (title, body) = switch (page) {
          _Page.kit => (
            'What you’ll need',
            'Your $name${dock ? ' with its powered dock' : ''}, a capture card and two HDMI cables. If you’re playing without a TV or monitor, you only need one cable.',
          ),
          _Page.source when device == 'switch2' => (
            'Open the dock',
            '$power Remove the back cover. The sockets face sideways. Slide one end of the HDMI cable into the middle socket, between power and LAN. Place your Switch 2 in the dock.',
          ),
          _Page.source when device == 'oled' => (
            'Open the dock',
            '$power Remove the back cover. Slide one end of the HDMI cable into the middle socket marked HDMI OUT. Place your Switch OLED in the dock.',
          ),
          _Page.source when dock => (
            'Open the dock',
            '$power Flip down the back cover. Plug one end of the HDMI cable into the bottom socket marked HDMI OUT. Place your $name in the dock.',
          ),
          _Page.source => (
            'Find HDMI OUT',
            switch (device) {
              'pc' =>
                'Connect HDMI to a spare output on your graphics card. In Windows, press Windows + P and choose Duplicate to share your screen.',
              'xboxOne' || 'xboxOneX' || 'xboxOneS' =>
                'Use HDMI OUT TO TV on the back of your $name. Leave HDMI IN empty.',
              'ps4' || 'ps4Pro' || 'ps4Slim' =>
                'Plug HDMI into the back of your $name. For gameplay, go to Settings → System and turn off Enable HDCP. Turn it back on for protected media.',
              'ps5' || 'ps5Pro' || 'ps5Slim' =>
                'Plug HDMI into the back of your $name. For gameplay, go to Settings → System → HDMI and turn off Enable HDCP. Turn it back on for protected media.',
              _ =>
                'Plug one end of the HDMI cable into the HDMI output on your $name.',
            },
          ),
          _Page.input => (
            'Plug into HDMI IN',
            'Plug the other end of that same cable into HDMI IN on the capture card.${ugreen ? ' With the logo facing you and USB lead at the top, use the right socket.' : ''}',
          ),
          _Page.output => (
            'Playing on a TV or monitor?',
            'Plug a second cable into HDMI OUT on the card. Plug the other end into HDMI IN on your screen and select that input. Skip this step if you don’t use a screen or your card has no output.',
          ),
          _ => (
            _detectedCard != null
                ? 'We found your capture card'
                : 'Connect your iPad',
            (_detectedCard != null
                ? 'Leave it plugged in while you connect the HDMI cable.'
                : 'Plug the card’s USB cable into your iPad. If the plug has a removable USB-A adapter, slide it off to reveal the smaller USB-C tip.'),
          ),
        };
        return [
          heading(title, body),
          if (page == _Page.source &&
              consoleFilms[device] != null &&
              consoleFilms[device] != device)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Text(
                'Original ${_families[family]![consoleFilms[device]]} shown. The port may be in a different place on your $name.',
              ),
            ),
          if (page == _Page.kit)
            _Equipment(device: device, ugreen: ugreen)
          else
            _Diagram(
              film: switch (page) {
                _Page.source => consoleFilms[device] ?? 'other',
                _Page.usb => _detectedCard == null ? 'usb' : 'connected',
                _ => ugreen ? '${page.name}U' : page.name,
              },
            ),
          choice(
            index == 0 ? 'I have everything' : 'Done',
            Icons.check_rounded,
            () => go(steps[index + 1]),
            primary: true,
          ),
          if (page == _Page.output)
            TextButton(
              onPressed: () => go(_Page.access),
              child: const Text('Skip this step'),
            ),
        ];
      case _Page.access:
        return [
          heading(
            'Allow picture and sound',
            'Turn on your console and open a game. Camera lets Studio see the picture. Microphone lets it hear game sound over USB. Tap Allow for both when asked.',
          ),
          const _Diagram(film: 'access'),
          if (denied && Platform.isIOS)
            choice('Open Settings', Icons.settings_rounded, () async {
              try {
                if (await launchUrl(
                  Uri.parse('app-settings:'),
                  mode: LaunchMode.externalApplication,
                )) {
                  return;
                }
              } catch (_) {}
              if (mounted) {
                setState(
                  () => issue =
                      'Open the iPad Settings app, choose Studio and allow Camera and Microphone.',
                );
              }
            }),
          action(issue == null ? 'Allow camera and microphone' : 'Try again'),
          TextButton(
            onPressed: working ? null : () => go(_Page.family),
            child: const Text('Check the cables'),
          ),
        ];
      case _Page.preview:
        final ready = m.canRecord;
        final video = m.ipadVideoSignalReady == true || ready;
        return [
          heading(
            ready
                ? 'Can you see your game?'
                : video
                ? 'Waiting for game sound'
                : 'Waiting for a picture',
            ready
                ? 'Check that the picture is moving and the text reads normally.'
                : video
                ? 'Check your card’s USB sound input.'
                : 'Wake the console and check the cable going to HDMI IN.',
          ),
          if (m.recorder?.source != null)
            ClipRRect(
              borderRadius: BorderRadius.circular(22),
              child: AspectRatio(
                aspectRatio: 16 / 9,
                child: ColoredBox(
                  color: const Color(0xff111827),
                  child: CapturePreview(model: m),
                ),
              ),
            ),
          if (m.recorder?.source case final source?) Text(source.name),
          if ((m.format, m.fps) case (final f?, final rate?))
            Text(
              '${f.label} · ${rate.toStringAsFixed(rate % 1 == 0 ? 0 : 2)} FPS',
            ),
          if (m.audioMeters.where((a) => a['slot'] == 'game').firstOrNull
              case final audio?)
            LinearProgressIndicator(
              value: (audio['peak'] as num).toDouble().clamp(0, 1),
              semanticsLabel: 'Game sound',
            ),
          if (ready)
            choice(
              widget.onSkip == null ? 'Looks good' : 'Continue',
              Icons.check_rounded,
              widget.onFinish,
              primary: true,
            ),
          if (!ready) action('Check again'),
          TextButton(
            onPressed: working ? null : () => go(_Page.family),
            child: const Text('Help with the picture'),
          ),
        ];
    }
  }

  Widget action(String label) => FilledButton.icon(
    onPressed: locked ? null : connect,
    icon: Icon(working ? Icons.hourglass_top_rounded : Icons.usb_rounded),
    label: Text(working ? 'Checking your card…' : label),
    style: FilledButton.styleFrom(minimumSize: const Size(0, 64)),
  );
  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: m,
    builder: (context, _) => PopScope(
      canPop: history.isEmpty && !working,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) back();
      },
      child: Scaffold(
        body: SafeArea(
          child: Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 690),
              child: SingleChildScrollView(
                key: ValueKey(page),
                padding: const EdgeInsets.all(24),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Row(
                      children: [
                        IconButton(
                          onPressed: working ? null : back,
                          tooltip: 'Back',
                          icon: const Icon(Icons.arrow_back_ios_new_rounded),
                        ),
                        if (widget.onSkip != null)
                          Expanded(
                            child: Align(
                              alignment: Alignment.centerRight,
                              child: TextButton(
                                onPressed: working ? null : widget.onSkip,
                                child: const Text('Connect equipment later'),
                              ),
                            ),
                          ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    if (page.index >= _Page.kit.index &&
                        page.index <= _Page.access.index &&
                        history.any((entry) => entry.$1 == _Page.family)) ...[
                      LinearProgressIndicator(
                        value: (page.index - _Page.kit.index + 1) / 6,
                        borderRadius: BorderRadius.circular(5),
                      ),
                      const SizedBox(height: 20),
                    ],
                    ...content,
                    if (issue != null)
                      Padding(
                        padding: const EdgeInsets.all(12),
                        child: Text(
                          issue!,
                          semanticsLabel: issue,
                          style: TextStyle(
                            color: Theme.of(context).colorScheme.error,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}

class _Equipment extends StatelessWidget {
  const _Equipment({required this.device, required this.ugreen});
  final String device;
  final bool ugreen;
  @override
  Widget build(BuildContext context) {
    final still = MediaQuery.disableAnimationsOf(context);
    final kit = ugreen ? 'kitU' : 'kit';
    final model = consoleFilms[device];
    final (String film, int slot, int slots) = switch (model) {
      'switch2' => ('Nintendo', 0, 2),
      'oled' || 'switch' => ('Nintendo', 1, 2),
      'ps5' => ('PlayStation', 0, 2),
      'ps4' => ('PlayStation', 1, 2),
      'seriesX' => ('Xbox', 0, 3),
      'seriesS' => ('Xbox', 1, 3),
      'xboxOne' => ('Xbox', 2, 3),
      _ => ('', 0, 1),
    };
    // The accessories share a continuous 16:9 scene. Its upper left is
    // reserved for the selected device so every model uses the same kit.
    return _Diagram(
      film: kit,
      deviceLayer: film.isEmpty
          ? Icon(
              device == 'pc'
                  ? Icons.computer_rounded
                  : Icons.devices_other_rounded,
              size: 52,
            )
          : ConsoleFilm(
              key: ValueKey((film, slot, still)),
              film: film,
              slot: slot,
              slots: slots,
              still: still,
            ),
    );
  }
}

class _Diagram extends StatelessWidget {
  const _Diagram({required this.film, this.deviceLayer});
  final Widget? deviceLayer;
  final String film;
  @override
  Widget build(BuildContext context) {
    final still = MediaQuery.disableAnimationsOf(context);
    final picker = pickerFilms.contains(film);
    final colors = Theme.of(context).colorScheme;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(26),
        child: DecoratedBox(
          decoration: BoxDecoration(
            gradient: RadialGradient(
              radius: .8,
              colors: [
                colors.surfaceContainerHigh,
                colors.surfaceContainerLowest,
              ],
            ),
          ),
          child: AspectRatio(
            aspectRatio: picker ? 2.9 : 16 / 9,
            child: ExcludeSemantics(
              child: Stack(
                fit: StackFit.expand,
                children: [
                  RepaintBoundary(
                    child: ConsoleFilm(
                      key: ValueKey((film, still)),
                      film: film,
                      still: still,
                    ),
                  ),
                  if (deviceLayer != null)
                    Align(
                      alignment: const Alignment(-.87, -.87),
                      child: FractionallySizedBox(
                        widthFactor: .435,
                        heightFactor: .43,
                        child: RepaintBoundary(child: deviceLayer),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
