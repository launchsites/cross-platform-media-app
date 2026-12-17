import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:studio_core/studio_core.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_design_system/studio_design_system.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';
import 'package:studio_storage/studio_storage.dart';
import 'package:uuid/uuid.dart';
import 'playback.dart';
import 'capture_preview.dart';
import 'connections_page.dart';
import 'overlay_page.dart';
import 'telegram_sponsored.dart';
import 'transfer_progress.dart';
import 'desktop_close.dart';
import 'desktop_close_adapter.dart';
import 'native_licenses.dart';
import 'onboarding.dart';
import 'branding.dart';
import 'application_version.dart';
import 'workspace_controller.dart';
import 'package:url_launcher/url_launcher.dart';

part 'ipad_studio.dart';

String _frameRate(double value) => (value - value.round()).abs() > .01
    ? value.toStringAsFixed(2)
    : value.toStringAsFixed(0);
String _duration(Duration d) =>
    '${d.inHours.toString().padLeft(2, '0')}:${(d.inMinutes % 60).toString().padLeft(2, '0')}:${(d.inSeconds % 60).toString().padLeft(2, '0')}';
String _bytes(int bytes) => bytes >= 1000000000
    ? '${(bytes / 1000000000).toStringAsFixed(2)} GB'
    : bytes >= 1000000
    ? '${(bytes / 1000000).toStringAsFixed(1)} MB'
    : bytes >= 1000
    ? '${(bytes / 1000).toStringAsFixed(1)} KB'
    : '$bytes B';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  registerNativeLicenses();
  runApp(const StudioApp());
}

class StudioApp extends StatefulWidget {
  const StudioApp({super.key});
  @override
  State<StudioApp> createState() => _StudioAppState();
}

class _StudioAppState extends State<StudioApp> with WidgetsBindingObserver {
  final model = WorkspaceController();
  ThemeMode appearance = ThemeMode.system;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    model.initialize().then((_) {
      final value = model.database?.readSetting('appearance');
      if (mounted) {
        setState(
          () => appearance =
              ThemeMode.values.where((v) => v.name == value).firstOrNull ??
              ThemeMode.system,
        );
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    model.setForeground(state == AppLifecycleState.resumed);
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    model.shutdown();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: Brand.name,
    debugShowCheckedModeBanner: false,
    theme: StudioTokens.theme(
      Brightness.light,
      accent: Brand.accent,
      fontFamily: Brand.fontFamily == 'system' ? null : Brand.fontFamily,
    ),
    darkTheme: StudioTokens.theme(
      Brightness.dark,
      accent: Brand.accent,
      fontFamily: Brand.fontFamily == 'system' ? null : Brand.fontFamily,
    ),
    themeMode: appearance,
    home: DesktopCloseGuard(
      callbacks: desktopCloseCallbacks(model),
      child: WorkspaceShell(
        model: model,
        appearance: appearance,
        onAppearance: (v) {
          model.database?.writeSetting('appearance', v.name);
          setState(() => appearance = v);
        },
      ),
    ),
  );
}

class WorkspaceShell extends StatefulWidget {
  final WorkspaceController model;
  final ThemeMode appearance;
  final ValueChanged<ThemeMode> onAppearance;
  const WorkspaceShell({
    super.key,
    required this.model,
    required this.appearance,
    required this.onAppearance,
  });
  @override
  State<WorkspaceShell> createState() => _WorkspaceShellState();
}

class _WorkspaceShellState extends State<WorkspaceShell> {
  int page = 0;
  String query = '';
  String? creatorFilter;
  bool exporting = false;
  final selected = <String>{};
  WorkspaceController get m => widget.model;
  static const labels = ['Studio', 'Library', 'Transfers', 'Settings'];
  static const icons = [
    Icons.radio_button_checked_rounded,
    Icons.video_library_outlined,
    Icons.swap_vert_rounded,
    Icons.tune_rounded,
  ];
  bool get _usesIpadLayout => Theme.of(context).platform == TargetPlatform.iOS;
  StudioDatabase? _decemberSettingsDatabase;
  bool _decemberAccents = true;
  bool get _showsDecemberAccents =>
      _decemberAccents && DateTime.now().month == DateTime.december;

  void _navigateTo(int destination) {
    final shouldRefresh = destination == 1 && (!_usesIpadLayout || page != 2);
    setState(() => page = destination);
    if (shouldRefresh) run(m.synchronizeLibrary);
  }

  Future<void> run(Future<void> Function() action) async {
    try {
      await action();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(WorkspaceController.messageFor(e))),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: m,
    builder: (context, _) {
      if (!identical(_decemberSettingsDatabase, m.database)) {
        _decemberSettingsDatabase = m.database;
        _decemberAccents = m.database?.readSetting('decemberAccents') != false;
      }
      if (!m.loading && m.initializationFailed) {
        return Scaffold(
          body: SafeArea(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 600),
                child: SingleChildScrollView(
                  padding: const EdgeInsets.all(24),
                  child: EmptyState(
                    icon: Icons.folder_off_outlined,
                    title: 'Your library could not be opened',
                    detail:
                        '${m.error ?? 'Check available storage and access to the app’s data folder.'}\nYour original footage has not been deleted.',
                    action: FilledButton.icon(
                      onPressed: () => run(m.initialize),
                      icon: const Icon(Icons.refresh),
                      label: const Text('Try again'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      }
      if (!m.loading && m.onboardingRequired) {
        return OnboardingPage(
          model: m,
          chooseSource: _chooseSource,
          chooseSharing: _chooseWorkspaceFolder,
          audioControls: Platform.isWindows ? _audioControls() : null,
        );
      }
      final ipad = _usesIpadLayout;
      final wide =
          !ipad &&
          MediaQuery.sizeOf(context).width >= 850 &&
          MediaQuery.textScalerOf(context).scale(1) <= 1.3;
      return Scaffold(
        body: SafeArea(
          child: Row(
            children: [
              if (wide) ...[
                SizedBox(
                  width: 180,
                  child: Column(
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(24, 28, 24, 36),
                        child: Row(
                          children: [
                            Image.asset(
                              Brand.logoAsset,
                              width: 24,
                              height: 24,
                              excludeFromSemantics: true,
                            ),
                            const SizedBox(width: 10),
                            Flexible(
                              child: Text(
                                Brand.name,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: 22,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                      Expanded(
                        child: NavigationRail(
                          extended: true,
                          minExtendedWidth: 180,
                          selectedIndex: page,
                          onDestinationSelected: _navigateTo,
                          destinations: [
                            for (var i = 0; i < labels.length; i++)
                              NavigationRailDestination(
                                icon: Icon(icons[i]),
                                label: Text(labels[i]),
                              ),
                          ],
                        ),
                      ),
                      const Padding(
                        padding: EdgeInsets.all(24),
                        child: Text(
                          'Your footage.\nYour workspace.',
                          style: TextStyle(fontSize: 12, height: 1.6),
                        ),
                      ),
                    ],
                  ),
                ),
                const VerticalDivider(width: 1),
              ],
              Expanded(
                child: m.loading
                    ? const Center(child: CircularProgressIndicator())
                    : Column(
                        children: [
                          _header(wide),
                          if (m.editingProgress case final progress?)
                            Padding(
                              padding: const EdgeInsets.fromLTRB(24, 0, 24, 12),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  Flex(
                                    direction: wide
                                        ? Axis.horizontal
                                        : Axis.vertical,
                                    mainAxisSize: MainAxisSize.min,
                                    crossAxisAlignment: wide
                                        ? CrossAxisAlignment.center
                                        : CrossAxisAlignment.start,
                                    children: [
                                      if (wide)
                                        Expanded(child: Text(progress.status))
                                      else
                                        Text(progress.status),
                                      TextButton(
                                        onPressed: () => run(m.cancelExport),
                                        child: const Text('Cancel export'),
                                      ),
                                    ],
                                  ),
                                  if (progress.fraction
                                      case final fraction?) ...[
                                    ExcludeSemantics(
                                      child: LinearProgressIndicator(
                                        value: fraction,
                                      ),
                                    ),
                                    const SizedBox(height: 8),
                                  ],
                                  Text(
                                    m.editingCanContinueOffline
                                        ? 'You can go offline now. Keep Studio open until your editing files are ready.'
                                        : 'Keep Studio open until your editing files are ready.',
                                    style: Theme.of(
                                      context,
                                    ).textTheme.bodySmall,
                                  ),
                                ],
                              ),
                            ),
                          if (m.exportPhase == null &&
                              m.recoverableEditingRequests.isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 24,
                              ),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Text('Editing export paused'),
                                  ),
                                  TextButton(
                                    onPressed:
                                        m.recording || m.broadcastHealth.active
                                        ? null
                                        : () => run(_resumeEditingExport),
                                    child: const Text('Review'),
                                  ),
                                ],
                              ),
                            ),
                          if (m.recoverableSharedVideos.isNotEmpty)
                            Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 24,
                              ),
                              child: Row(
                                children: [
                                  const Expanded(
                                    child: Text('Video sharing paused'),
                                  ),
                                  TextButton(
                                    onPressed:
                                        m.recording ||
                                            m.broadcastHealth.active ||
                                            m.preparingSharedVideo
                                        ? null
                                        : () => run(_resumeSharedVideo),
                                    child: const Text('Finish sharing'),
                                  ),
                                ],
                              ),
                            ),
                          if (!ipad || page != 0) ..._workspaceFeedback(),
                          Expanded(
                            child: switch (page) {
                              0 when ipad => _IpadRecordPage(
                                model: m,
                                showDecemberAccent: _showsDecemberAccents,
                                feedback: _workspaceFeedback(embedded: true),
                                start: () => run(m.start),
                                stop: () => run(m.stop),
                                chooseSource: () => run(_chooseSource),
                                reconnect: () => run(m.prepareEquipment),
                                chooseQuality: () => run(_chooseQuality),
                                chooseSharing: () => _navigateTo(3),
                                openTransfers: () => _navigateTo(2),
                                toggleStreaming: () => run(m.toggleBroadcast),
                                setAutoShare: (value) => run(() async {
                                  final workspace = m.workspace;
                                  if (workspace != null) {
                                    await m.saveWorkspace(
                                      workspace.copyWith(autoShare: value),
                                    );
                                  }
                                }),
                              ),
                              0 => _studio(),
                              1 => _library(),
                              2 => _transfers(),
                              _ => _settings(),
                            },
                          ),
                        ],
                      ),
              ),
            ],
          ),
        ),
        bottomNavigationBar: ipad
            ? _IpadStudioNavigation(
                selectedIndex: switch (page) {
                  0 => 0,
                  3 => 2,
                  _ => 1,
                },
                onSelected: (index) => _navigateTo([0, 1, 3][index]),
              )
            : wide
            ? null
            : NavigationBar(
                selectedIndex: page,
                onDestinationSelected: _navigateTo,
                destinations: [
                  for (var i = 0; i < labels.length; i++)
                    NavigationDestination(
                      icon: Icon(icons[i]),
                      label: labels[i],
                    ),
                ],
              ),
      );
    },
  );
  Widget _header(bool wide) => Padding(
    padding: EdgeInsets.symmetric(
      horizontal: wide ? 36 : 20,
      vertical: _usesIpadLayout ? 16 : 24,
    ),
    child: Row(
      children: [
        Expanded(
          child: Text(switch (page) {
            0 when _usesIpadLayout => 'Record',
            1 when _usesIpadLayout => 'Gallery',
            _ => labels[page],
          }, style: Theme.of(context).textTheme.headlineLarge),
        ),
        if (_showsDecemberAccents && !(_usesIpadLayout && page == 0)) ...[
          Icon(
            Icons.ac_unit_rounded,
            key: const ValueKey('december-accent'),
            size: 20,
            color: Theme.of(context).colorScheme.tertiary,
          ),
          const SizedBox(width: 12),
        ],
        if (m.workspace != null)
          PopupMenuButton<String>(
            tooltip: 'Switch workspace',
            enabled: !m.recording && !m.busy && m.exportPhase == null,
            initialValue: m.workspace!.id,
            onSelected: (id) => run(() async {
              await m.selectWorkspace(
                m.workspaces.firstWhere((w) => w.id == id),
              );
              if (mounted) {
                setState(() {
                  selected.clear();
                  creatorFilter = null;
                });
              }
            }),
            itemBuilder: (_) => [
              for (final w in m.workspaces)
                PopupMenuItem(value: w.id, child: Text(w.name)),
            ],
            child: Row(
              children: [
                Icon(
                  Icons.people_outline,
                  size: 20,
                  color: Theme.of(context).colorScheme.primary,
                ),
                const SizedBox(width: 8),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 180),
                  child: Text(
                    m.workspace!.name,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 6),
                const Icon(Icons.expand_more, size: 18),
              ],
            ),
          ),
      ],
    ),
  );
  List<Widget> _workspaceFeedback({bool embedded = false}) => [
    if (m.error case final error?
        when !_usesIpadLayout ||
            page == 0 ||
            error != AppleRecordingEngine.capturePermissionPrompt)
      _banner(error, true, embedded: embedded),
    if (m.notice != null &&
        m.exportPhase == null &&
        (!embedded || !m.noticeIsRecordingStart))
      _banner(m.notice!, false, embedded: embedded),
    if (m.sharingPausedForCapture)
      _banner(
        'Sharing is paused to protect recording performance and storage.',
        false,
        embedded: embedded,
      ),
  ];

  Widget _banner(String text, bool error, {bool embedded = false}) => Padding(
    padding: embedded
        ? const EdgeInsets.only(bottom: 12)
        : const EdgeInsets.fromLTRB(20, 0, 20, 12),
    child: Material(
      color: error
          ? Theme.of(context).colorScheme.errorContainer
          : Theme.of(context).colorScheme.secondaryContainer,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
        child: Row(
          children: [
            Icon(
              error ? Icons.info_outline : Icons.check_circle_outline,
              size: 20,
            ),
            const SizedBox(width: 12),
            Expanded(child: Text(text)),
            IconButton(
              tooltip: 'Dismiss',
              onPressed: () => setState(() {
                if (error) {
                  m.error = null;
                } else {
                  m.notice = null;
                }
              }),
              icon: const Icon(Icons.close, size: 18),
            ),
          ],
        ),
      ),
    ),
  );
  Widget _studio() => SingleChildScrollView(
    padding: const EdgeInsets.fromLTRB(24, 8, 24, 32),
    child: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 1100),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            LayoutBuilder(
              builder: (context, constraints) => SizedBox(
                height: math.max(
                  constraints.maxWidth * 9 / 16,
                  300 * MediaQuery.textScalerOf(context).scale(1),
                ),
                child: ClipRRect(
                  borderRadius: BorderRadius.circular(18),
                  child: ColoredBox(
                    color: const Color(0xff101116),
                    child: Stack(
                      children: [
                        Positioned.fill(child: CapturePreview(model: m)),
                        Positioned(
                          left: 20,
                          right: 20,
                          top: 20,
                          child: Align(
                            alignment: Alignment.topLeft,
                            child: Semantics(
                              liveRegion: true,
                              child: DecoratedBox(
                                decoration: BoxDecoration(
                                  color: Colors.black54,
                                  borderRadius: BorderRadius.circular(30),
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 14,
                                    vertical: 8,
                                  ),
                                  child: Row(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Icon(
                                        Icons.circle,
                                        size: 8,
                                        color: m.recording
                                            ? Colors.redAccent
                                            : Colors.white54,
                                      ),
                                      const SizedBox(width: 8),
                                      Flexible(
                                        child: Text(
                                          m.recording
                                              ? 'Recording  ${_duration(m.duration)}'
                                              : m.captureStatus,
                                          style: const TextStyle(
                                            color: Colors.white,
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
                        if (!Platform.isIOS && m.recorder?.source != null)
                          Positioned(
                            right: 20,
                            bottom: 18,
                            child: Text(
                              m.recording || m.broadcastHealth.active
                                  ? 'Live source preview · recording takes priority'
                                  : 'Source preview',
                              style: TextStyle(
                                color: Colors.white60,
                                fontSize: 12,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            const SizedBox(height: 24),
            Wrap(
              spacing: 16,
              runSpacing: 16,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                OutlinedButton.icon(
                  onPressed: m.recording || m.busy || m.broadcastHealth.active
                      ? null
                      : () => run(_chooseSource),
                  icon: const Icon(Icons.videocam_outlined),
                  label: Text(
                    m.recorder?.source?.name ?? 'Select video source',
                  ),
                ),
                if (m.format != null)
                  Text(
                    '${m.format!.label} · ${m.fps == null ? '—' : _frameRate(m.fps!)} FPS',
                  ),
                if (m.phase == CapturePhase.disconnected)
                  OutlinedButton.icon(
                    onPressed: m.busy ? null : () => run(m.prepareEquipment),
                    icon: const Icon(Icons.refresh),
                    label: Text(
                      Platform.isWindows
                          ? 'Prepare equipment'
                          : 'Connect equipment',
                    ),
                  ),
              ],
            ),
            const SizedBox(height: 24),
            QuietPanel(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Save every moment.',
                    style: Theme.of(context).textTheme.headlineSmall,
                  ),
                  const SizedBox(height: 8),
                  Text(
                    m.workspace?.autoShare == true
                        ? 'Completed footage will share to ${m.workspace!.name}.'
                        : 'Your recording stays on this device. Sharing is off.',
                  ),
                  const SizedBox(height: 20),
                  Wrap(
                    spacing: 16,
                    runSpacing: 12,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      FilledButton.icon(
                        onPressed: m.busy
                            ? null
                            : m.recording
                            ? () => run(m.stop)
                            : m.canRecord
                            ? () => run(m.start)
                            : null,
                        style: m.recording
                            ? FilledButton.styleFrom(
                                backgroundColor: Theme.of(
                                  context,
                                ).colorScheme.error,
                              )
                            : null,
                        icon: Icon(
                          m.recording
                              ? Icons.stop_rounded
                              : Icons.fiber_manual_record,
                          size: 18,
                        ),
                        label: Text(
                          m.busy
                              ? 'Please wait…'
                              : m.recording
                              ? 'Stop recording'
                              : 'Record',
                        ),
                      ),
                      OutlinedButton.icon(
                        onPressed:
                            m.streamingBusy ||
                                (m.busy && !m.broadcastHealth.active)
                            ? null
                            : () => run(m.toggleBroadcast),
                        icon: const Icon(Icons.sensors),
                        label: Text(
                          m.streamingBusy
                              ? 'Connecting…'
                              : m.broadcastHealth.active
                              ? 'Stop streaming'
                              : 'Go live',
                        ),
                      ),
                    ],
                  ),
                ],
              ),
            ),
            const SizedBox(height: 20),
            Wrap(
              spacing: 16,
              runSpacing: 12,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                OutlinedButton.icon(
                  onPressed: m.recording || m.broadcastHealth.active
                      ? null
                      : () => run(_chooseQuality),
                  icon: const Icon(Icons.high_quality_outlined),
                  label: Text('Quality · ${m.recordingQuality}'),
                ),
                if (m.availableBytes != null)
                  Text(
                    '${_bytes(m.availableBytes!)} free${m.estimatedCapacitySeconds == null ? '' : ' · about ${(m.estimatedCapacitySeconds! / 60).floor()} minutes'}',
                  ),
                if (m.broadcastDestinationName != null)
                  Text(
                    '${m.broadcastDestinationName} · ${m.broadcastHealth.phase}',
                  ),
                if (m.broadcastHealth.congestion != null &&
                    m.broadcastHealth.congestion! >= .2)
                  const Text(
                    'Stream connection is unstable. Sharing is paused.',
                  ),
              ],
            ),
            const SizedBox(height: 16),
            Text(
              m.workspace?.autoShare == true
                  ? 'Sharing destination: ${m.sharingDestination}'
                  : 'Automatic sharing is off · footage stays on this device.',
            ),
            const SizedBox(height: 8),
            Text(m.sharingStatus, style: Theme.of(context).textTheme.bodySmall),
            if (Platform.isWindows) ...[
              const SizedBox(height: 24),
              _audioControls(),
            ],
            if (Platform.isIOS && m.audioNames['game'] != null) ...[
              const SizedBox(height: 20),
              Text('Audio input · ${m.audioNames['game']}'),
              if (m.audioMeters.any((a) => a['slot'] == 'game'))
                LinearProgressIndicator(
                  value:
                      ((m.audioMeters.firstWhere(
                                    (a) => a['slot'] == 'game',
                                  )['peak']
                                  as num)
                              .toDouble())
                          .clamp(0, 1),
                  semanticsLabel: 'Capture audio activity',
                ),
            ],
            const SizedBox(height: 20),
            Text(
              Platform.isIOS
                  ? 'HDMI audio depends on your capture card and the active audio route. Test a short recording before a long session.'
                  : 'Speech uses gentle compression and limiting. Game audio stays separate for editing.',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            const Text(
              'Let everyone in the conversation know when audio is being recorded or shared.',
              style: TextStyle(fontSize: 12),
            ),
          ],
        ),
      ),
    ),
  );
  Future<void> _chooseSource() async {
    if (m.phase != CapturePhase.ready) {
      await m.reconnect();
      if (m.phase != CapturePhase.ready) return;
    }
    await m.refreshSources();
    if (!mounted) return;
    final selectedSource = await showDialog<CaptureSource>(
      context: context,
      builder: (c) => SimpleDialog(
        title: const Text('Choose video source'),
        children: [
          if (m.sources.isEmpty)
            const Padding(
              padding: EdgeInsets.all(24),
              child: Text(
                'No compatible sources found. Connect your equipment, then try again.',
              ),
            ),
          for (final s in m.sources)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(c, s),
              child: ListTile(
                leading: Icon(
                  s.kind == SourceKind.testCamera
                      ? Icons.science_outlined
                      : Icons.videocam_outlined,
                ),
                title: Text(s.name),
                subtitle: Text(
                  s.kind == SourceKind.testCamera
                      ? 'Development camera · explicitly selected'
                      : switch (s.kind) {
                          SourceKind.game => 'Game',
                          SourceKind.window => 'App window',
                          SourceKind.display => 'Screen',
                          SourceKind.captureCard => 'Capture device',
                          SourceKind.testCamera => 'Development camera',
                        },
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
    if (selectedSource == null) return;
    final source = await m.sourceDetails(selectedSource);
    if (Platform.isIOS && source.kind == SourceKind.captureCard) {
      final routes = (await m.audioInputs())
          .where((route) => route.external)
          .toList();
      if (!mounted) return;
      if (routes.isEmpty) {
        throw StateError(
          'No USB audio input is available. Check your capture card and connection.',
        );
      }
      final route = await showDialog<CaptureAudioInput>(
        context: context,
        builder: (c) => SimpleDialog(
          title: const Text('Choose HDMI audio'),
          children: [
            const Padding(
              padding: EdgeInsets.all(24),
              child: Text(
                'Choose your capture card’s USB audio input. External video alone does not guarantee HDMI audio.',
              ),
            ),
            for (final route in routes)
              SimpleDialogOption(
                onPressed: () => Navigator.pop(c, route),
                child: Text(route.name),
              ),
            SimpleDialogOption(
              onPressed: () => Navigator.pop(c),
              child: const Text('Cancel'),
            ),
          ],
        ),
      );
      if (route == null) return;
      await m.selectAudioInput(route);
    }
    CaptureFormat? format;
    double? rate;
    if (source.formats.isNotEmpty) {
      if (!mounted) return;
      final choice = await showDialog<(CaptureFormat, double)>(
        context: context,
        builder: (c) => SimpleDialog(
          title: const Text('Choose capture format'),
          children: [
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 24, vertical: 12),
              child: Text(
                'Device-supported formats still need a short recording test. USB bandwidth can limit reliability.',
              ),
            ),
            for (final f in source.formats)
              for (final r in f.frameRates.where((r) => r <= 60))
                SimpleDialogOption(
                  onPressed: () => Navigator.pop(c, (f, r)),
                  child: Text('${f.label} · ${_frameRate(r)} FPS'),
                ),
          ],
        ),
      );
      if (choice == null) return;
      format = choice.$1;
      rate = choice.$2;
    }
    await m.selectSource(source, selectedFormat: format, rate: rate);
    if (Platform.isWindows && source.kind == SourceKind.captureCard) {
      await _chooseAudio('game');
    }
  }

  Widget _library() {
    final allRecordings = m.library(query: query);
    final recordings = allRecordings
        .where(
          (r) =>
              creatorFilter == null ||
              (r.creatorId ?? r.creatorName) == creatorFilter,
        )
        .toList();
    final shared = m.remoteRecordings
        .where(
          (r) =>
              query.isEmpty ||
              '${r.sourceName} ${r.creatorName}'.toLowerCase().contains(
                query.toLowerCase(),
              ),
        )
        .where(
          (r) =>
              creatorFilter == null ||
              (r.creatorId ?? r.creatorName) == creatorFilter,
        )
        .toList();
    final sharedDocs = m.sharedFiles
        .where(
          (f) =>
              query.isEmpty ||
              '${f.metadata['displayName'] ?? p.basename(f.key)} ${f.metadata['originalDisplayName'] ?? ''}'
                  .toLowerCase()
                  .contains(query.toLowerCase()),
        )
        .toList();
    final dates = {
      ...recordings.map((r) => m.dateLabel(r.startUtc)),
      ...shared.map((r) => m.dateLabel(r.startUtc)),
    }.toList()..sort((a, b) => b.compareTo(a));
    return Column(
      children: [
        if (_usesIpadLayout)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: Align(
              alignment: AlignmentDirectional.centerEnd,
              child: TextButton.icon(
                onPressed: () => _navigateTo(2),
                icon: const Icon(Icons.swap_vert_rounded),
                label: const Text('Transfers'),
              ),
            ),
          ),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
          child: Row(
            children: [
              Expanded(
                child: TextField(
                  decoration: const InputDecoration(
                    hintText: 'Search your recordings',
                    prefixIcon: Icon(Icons.search),
                  ),
                  onChanged: (v) => setState(() => query = v),
                ),
              ),
              PopupMenuButton<String>(
                tooltip: 'Filter by creator',
                onSelected: (v) =>
                    setState(() => creatorFilter = v.isEmpty ? null : v),
                itemBuilder: (c) => [
                  const PopupMenuItem(value: '', child: Text('Everyone')),
                  for (final entry in {
                    for (final r in m.library())
                      (r.creatorId ?? r.creatorName): r.creatorName,
                    for (final r in m.remoteRecordings)
                      (r.creatorId ?? r.creatorName): r.creatorName,
                  }.entries)
                    PopupMenuItem(value: entry.key, child: Text(entry.value)),
                ],
                icon: const Icon(Icons.person_outline),
              ),
              IconButton(
                tooltip: 'Refresh shared library',
                onPressed: m.indexing ? null : () => run(m.synchronizeLibrary),
                icon: m.indexing
                    ? const SizedBox(
                        width: 20,
                        height: 20,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.sync),
              ),
              IconButton(
                tooltip: 'Share file',
                onPressed: () => run(_shareFile),
                icon: const Icon(Icons.upload_file_outlined),
              ),
            ],
          ),
        ),
        if (m.sharedIndexOffline)
          const Padding(
            padding: EdgeInsets.symmetric(horizontal: 24, vertical: 8),
            child: Text(
              'Showing the last known shared library. Refresh to check current availability.',
            ),
          ),
        if (selected.isNotEmpty)
          Padding(
            padding: const EdgeInsets.all(16),
            child: FilledButton.icon(
              onPressed: exporting ? null : () => run(_exportSelection),
              icon: const Icon(Icons.movie_creation_outlined),
              label: Text(
                exporting
                    ? 'Preparing…'
                    : 'Prepare ${selected.length} for editing',
              ),
            ),
          ),
        Expanded(
          child: dates.isEmpty && sharedDocs.isEmpty
              ? _scrollableEmpty(
                  const EmptyState(
                    icon: Icons.video_library_outlined,
                    title: 'A home for your footage',
                    detail:
                        'Record a session and your saved footage will appear here. Original recordings stay on your device until you choose to delete them.',
                  ),
                )
              : ListView(
                  padding: const EdgeInsets.all(24),
                  children: [
                    if (m.workspace?.storageProviderId == 'telegram' &&
                        m.connections?.telegram?.ready == true &&
                        !m.recording &&
                        !m.broadcastHealth.active)
                      TelegramSponsoredSection(
                        account: m.connections!.telegram!,
                        chatId: int.parse(m.workspace!.storageDestinationId!),
                      ),
                    for (final date in dates) ...[
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 16),
                        child: Row(
                          children: [
                            Expanded(
                              child: Text(
                                date,
                                style: Theme.of(
                                  context,
                                ).textTheme.headlineSmall,
                              ),
                            ),
                            if (recordings.any(
                                  (r) => m.dateLabel(r.startUtc) == date,
                                ) ||
                                shared.any(
                                  (r) => m.dateLabel(r.startUtc) == date,
                                ))
                              TextButton(
                                onPressed: () => setState(
                                  () => selected.addAll({
                                    ...recordings
                                        .where(
                                          (r) =>
                                              m.dateLabel(r.startUtc) == date,
                                        )
                                        .map((r) => r.id),
                                    ...shared
                                        .where(
                                          (r) =>
                                              m.dateLabel(r.startUtc) == date,
                                        )
                                        .map((r) => r.id),
                                  }),
                                ),
                                child: const Text('Select day'),
                              ),
                          ],
                        ),
                      ),
                      for (final r in recordings.where(
                        (r) => m.dateLabel(r.startUtc) == date,
                      ))
                        _localRecordingTile(r, shared.any((s) => s.id == r.id)),
                      for (final r in shared.where(
                        (r) =>
                            m.dateLabel(r.startUtc) == date &&
                            (!recordings.any((local) => local.id == r.id) ||
                                m.database!.segments(r.id).length <
                                    r.segments.length),
                      ))
                        ListTile(
                          contentPadding: const EdgeInsets.symmetric(
                            vertical: 12,
                          ),
                          leading: Checkbox(
                            value: selected.contains(r.id),
                            onChanged: (v) => setState(() {
                              v == true
                                  ? selected.add(r.id)
                                  : selected.remove(r.id);
                            }),
                          ),
                          title: Text(r.sourceName),
                          subtitle: Text(
                            '${r.creatorName} · ${_bytes(r.sizeBytes)} · ${r.isComplete ? 'Shared footage' : 'Sharing incomplete'}',
                          ),
                          trailing: IconButton(
                            tooltip: 'Download missing footage',
                            onPressed: () => run(() => m.downloadRecording(r)),
                            icon: const Icon(Icons.download),
                          ),
                        ),
                      const Divider(),
                    ],
                    if (sharedDocs.isNotEmpty) ...[
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 20),
                        child: Text(
                          'Shared files',
                          style: TextStyle(
                            fontSize: 22,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                      for (final file in sharedDocs)
                        ListTile(
                          leading: const Icon(Icons.insert_drive_file_outlined),
                          title: Text(
                            file.metadata['displayName'] as String? ??
                                p.basename(file.key),
                          ),
                          subtitle: Text(
                            '${_bytes(file.bytes)} · ${file.metadata['creatorName'] as String? ?? 'Shared file'}',
                          ),
                          trailing: IconButton(
                            tooltip: 'Download shared file',
                            icon: const Icon(Icons.download),
                            onPressed: () =>
                                run(() => _downloadSharedFile(file)),
                          ),
                        ),
                    ],
                  ],
                ),
        ),
      ],
    );
  }

  Widget _localRecordingTile(RecordingRecord r, bool shared) {
    final segments = m.database!.segments(r.id);
    final bytes = segments.fold<int>(0, (a, s) => a + s.sizeBytes);
    return ListTile(
      contentPadding: const EdgeInsets.symmetric(vertical: 12),
      leading: Checkbox(
        value: selected.contains(r.id),
        onChanged: (v) => setState(() {
          v == true ? selected.add(r.id) : selected.remove(r.id);
        }),
      ),
      title: Row(
        children: [
          FutureBuilder<String?>(
            future: m.thumbnailFor(r),
            builder: (context, snapshot) => snapshot.data == null
                ? const SizedBox.shrink()
                : Padding(
                    padding: const EdgeInsets.only(right: 12),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(8),
                      child: Image.file(
                        File(snapshot.data!),
                        width: 96,
                        height: 54,
                        fit: BoxFit.cover,
                      ),
                    ),
                  ),
          ),
          Expanded(
            child: Text(
              r.sourceName,
              style: const TextStyle(fontWeight: FontWeight.w600),
            ),
          ),
        ],
      ),
      subtitle: Text(
        '${r.creatorName} · ${r.width} × ${r.height} · ${_frameRate(r.fps)} FPS\n${segments.isEmpty ? 'Finalising or needs recovery' : '${_duration(Duration(microseconds: segments.last.endOffsetUs))} · ${_bytes(bytes)}'} · ${segments.any((s) => !File(s.path).existsSync()) ? (m.localCopyRemoved(r.id) ? 'Not on this device' : 'Local files missing') : r.status}${shared ? ' · shared' : ''}',
      ),
      isThreeLine: true,
      trailing: IconButton(
        tooltip: 'Recording details',
        icon: const Icon(Icons.chevron_right),
        onPressed: () => _details(r),
      ),
    );
  }

  void _details(RecordingRecord r) {
    final segments = m.database!.segments(r.id);
    final localAvailable =
        segments.isNotEmpty && segments.every((s) => File(s.path).existsSync());
    final shared = m.remoteRecordings
        .where((s) => s.id == r.id && s.isComplete)
        .firstOrNull;
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (c) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  r.sourceName,
                  style: Theme.of(context).textTheme.headlineSmall,
                ),
                const SizedBox(height: 8),
                Text(
                  '${r.creatorName} · ${r.width} × ${r.height} · ${_frameRate(r.fps)} FPS',
                ),
                if (r.audioTracks.isNotEmpty) ...[
                  const SizedBox(height: 20),
                  Text(
                    'Recorded audio',
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  for (final track in r.audioTracks)
                    Padding(
                      padding: const EdgeInsets.only(top: 8),
                      child: Row(
                        children: [
                          const Icon(Icons.audiotrack_outlined, size: 18),
                          const SizedBox(width: 8),
                          Expanded(child: Text(track.name)),
                        ],
                      ),
                    ),
                ],
                const SizedBox(height: 16),
                const Text(
                  'Timing is estimated. Audio alignment and a simple manual adjustment are available when needed.',
                ),
                const SizedBox(height: 16),
                Text(
                  '${segments.length} indexed parts · ${localAvailable ? 'saved on this device' : 'not on this device'}',
                ),
                const SizedBox(height: 20),
                TextFormField(
                  initialValue: (m.timingAdjustmentMilliseconds(r.id) / 1000)
                      .toStringAsFixed(3),
                  keyboardType: const TextInputType.numberWithOptions(
                    signed: true,
                    decimal: true,
                  ),
                  decoration: const InputDecoration(
                    labelText: 'Timing adjustment in seconds',
                    helperText:
                        'Use a negative value to move this recording earlier.',
                  ),
                  onFieldSubmitted: (value) => run(() async {
                    final seconds = double.tryParse(value);
                    if (seconds == null) {
                      throw ArgumentError('Enter a number of seconds.');
                    }
                    m.setTimingAdjustment(r.id, seconds);
                  }),
                ),
                const SizedBox(height: 20),
                if (localAvailable)
                  FilledButton.icon(
                    onPressed: m.recording ? null : () => run(() => _play(r)),
                    icon: const Icon(Icons.play_arrow),
                    label: const Text('Play recording'),
                  ),
                if (!localAvailable && shared != null)
                  FilledButton.icon(
                    icon: const Icon(Icons.download),
                    label: const Text('Download footage'),
                    onPressed: () => run(() async {
                      await m.downloadRecording(shared);
                      if (c.mounted) Navigator.pop(c);
                      if (mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(
                            content: Text(
                              'Footage is queued for download. Follow its progress in Transfers.',
                            ),
                          ),
                        );
                      }
                    }),
                  ),
                if (Platform.isIOS && segments.isNotEmpty)
                  TextButton.icon(
                    onPressed: () => run(() async {
                      if (c.mounted) Navigator.pop(c);
                      final folder = await m.prepareSelectionForEditing({
                        r.id,
                      }, '');
                      await m.shareSavedPart(folder);
                    }),
                    icon: const Icon(Icons.ios_share),
                    label: const Text('Share recording for editing'),
                  ),
                if (r.captureComplete && !m.localCopyRemoved(r.id))
                  TextButton.icon(
                    icon: const Icon(Icons.delete_outline),
                    label: const Text('Delete local copy'),
                    onPressed: m.recording || m.busy
                        ? null
                        : () => run(() async {
                            final confirmed = await showDialog<bool>(
                              context: c,
                              builder: (confirmContext) => AlertDialog(
                                title: const Text('Delete local footage?'),
                                content: const Text(
                                  'This permanently removes this recording’s local video files. This may be your only copy. Shared files remain in the workspace, but availability depends on its storage provider.',
                                ),
                                actions: [
                                  TextButton(
                                    onPressed: () =>
                                        Navigator.pop(confirmContext, false),
                                    child: const Text('Keep footage'),
                                  ),
                                  TextButton(
                                    onPressed: () =>
                                        Navigator.pop(confirmContext, true),
                                    child: const Text('Delete local copy'),
                                  ),
                                ],
                              ),
                            );
                            if (confirmed == true) {
                              await m.deleteLocalRecording(r.id);
                              if (c.mounted) Navigator.pop(c);
                            }
                          }),
                  ),
                TextButton(
                  onPressed: () => Navigator.pop(c),
                  child: const Text('Done'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _play(RecordingRecord recording) async {
    if (m.recording || m.broadcastHealth.active) {
      throw StateError(
        'Finish recording and streaming before playing saved footage.',
      );
    }
    final segments = m.database!.segments(recording.id);
    if (segments.isEmpty) throw StateError('This recording is still saving.');
    for (final segment in segments) {
      if (!await File(segment.path).exists() ||
          await sha256File(File(segment.path)) != segment.sha256) {
        throw StateError(
          'Some footage is missing. Download it again from the library.',
        );
      }
      if (Platform.isIOS) await AppleRecordingEngine.validateFile(segment.path);
    }
    if (!mounted) return;
    await Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => PlaybackPage(
          title: recording.sourceName,
          parts: [
            for (final segment in segments)
              PlaybackPart(
                segment.path,
                Duration(
                  microseconds: segment.endOffsetUs - segment.startOffsetUs,
                ),
              ),
          ],
        ),
      ),
    );
  }

  Future<void> _exportSelection() async {
    if (selected.isEmpty) return;
    String? parent = m.database?.readSetting('exportDirectory') as String?;
    if (!Platform.isIOS &&
        (parent == null || !await Directory(parent).exists())) {
      parent = await getDirectoryPath(
        confirmButtonText: 'Choose export folder',
      );
      if (parent == null) return;
      m.database!.writeSetting('exportDirectory', parent);
    }
    setState(() => exporting = true);
    try {
      var destination = '';
      if (!Platform.isIOS) {
        final label = m.editingFolderLabel(selected);
        destination = p.join(parent!, label);
        var suffix = 2;
        while (await FileSystemEntity.type(destination, followLinks: false) !=
            FileSystemEntityType.notFound) {
          destination = p.join(parent, '$label ($suffix)');
          suffix++;
        }
      }
      final folder = await m.prepareSelectionForEditing({
        ...selected,
      }, destination);
      if (Platform.isIOS) await m.shareSavedPart(folder);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('Editing files saved to $folder')),
        );
      }
    } finally {
      if (mounted) setState(() => exporting = false);
    }
  }

  Future<void> _resumeSharedVideo() async {
    final requests = m.recoverableSharedVideos;
    final id = await showDialog<String>(
      context: context,
      builder: (c) => SimpleDialog(
        title: const Text('Finish sharing a video'),
        children: [
          for (final request in requests)
            ListTile(
              title: Text(p.basename(request['path'] as String)),
              onTap: () => Navigator.pop(c, request['id'] as String),
              trailing: TextButton(
                onPressed: () {
                  m.dismissSharedVideo(request['id'] as String);
                  Navigator.pop(c);
                },
                child: const Text('Dismiss'),
              ),
            ),
        ],
      ),
    );
    if (id == null) return;
    await m.resumeSharedVideo(id);
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Video parts are ready in Transfers.')),
      );
    }
  }

  Future<void> _resumeEditingExport() async {
    final requests = m.recoverableEditingRequests;
    final id = await showDialog<String>(
      context: context,
      builder: (c) => SimpleDialog(
        title: const Text('Unfinished editing exports'),
        children: [
          for (final request in requests)
            ListTile(
              title: Text(
                '${(request['recordingIds'] as List).length} recordings',
              ),
              subtitle: Text(
                request['destination'] == ''
                    ? 'Files export'
                    : p.basename(request['destination'] as String),
              ),
              onTap: () => Navigator.pop(c, request['id'] as String),
              trailing: TextButton(
                onPressed: () {
                  m.dismissEditingRequest(request['id'] as String);
                  Navigator.pop(c);
                },
                child: const Text('Dismiss'),
              ),
            ),
        ],
      ),
    );
    if (id == null) return;
    final output = await m.resumeEditingRequest(id);
    if (Platform.isIOS) await m.shareSavedPart(output);
    if (mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('Editing files saved to $output')));
    }
  }

  Widget _scrollableEmpty(Widget child) => LayoutBuilder(
    builder: (context, constraints) => SingleChildScrollView(
      child: ConstrainedBox(
        constraints: BoxConstraints(minHeight: constraints.maxHeight),
        child: child,
      ),
    ),
  );

  Widget _transfers() => m.jobs.isEmpty
      ? _scrollableEmpty(
          EmptyState(
            icon: Icons.cloud_upload_outlined,
            title: 'Nothing waiting to share',
            detail:
                'Completed recording segments and files you choose to share appear here. Sharing never removes your originals.',
            action: OutlinedButton.icon(
              onPressed: () => run(_shareFile),
              icon: const Icon(Icons.upload_file),
              label: const Text('Share file'),
            ),
          ),
        )
      : ListView.separated(
          padding: const EdgeInsets.all(24),
          itemCount: m.jobs.length + 1,
          separatorBuilder: (_, index) => const Divider(),
          itemBuilder: (context, index) {
            if (index == 0) {
              final telegram = m.jobs.any(
                (j) => m.workspaces.any(
                  (w) =>
                      w.id == j.providerId && w.storageProviderId == 'telegram',
                ),
              );
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Text(
                  telegram
                      ? 'Uploads finish when Telegram confirms receipt. Studio checks downloads before marking them complete. Cancelling cannot recall an upload Telegram has already accepted.'
                      : 'Completed means your workspace folder accepted the file. If you use cloud sync, check Files or your cloud app for any remaining sync.',
                ),
              );
            }
            final j = m.jobs[index - 1];
            final destination = m.workspaces
                .where((w) => w.id == j.providerId)
                .firstOrNull;
            final metadata = j.remoteFile?.metadata ?? j.metadata;
            final recording = metadata['recording'];
            final title = recording is Map && recording['sourceName'] is String
                ? '${recording['sourceName']} · ${recording['creatorName'] ?? 'Player'}'
                : metadata['displayName'] as String? ?? p.basename(j.localPath);
            return Padding(
              key: ValueKey(j.id),
              padding: const EdgeInsets.symmetric(vertical: 16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Icon(
                        j.direction == TransferDirection.upload
                            ? Icons.north_east
                            : Icons.south_west,
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Text(
                          title,
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                      ),
                      Flexible(child: Text(_transferLabel(j.status))),
                      if (!j.terminal)
                        IconButton(
                          tooltip: j.status == TransferStatus.paused
                              ? 'Resume'
                              : 'Pause',
                          onPressed: () => setState(
                            () => j.status == TransferStatus.paused
                                ? m.transfers!.resume(j.id)
                                : m.transfers!.pause(j.id),
                          ),
                          icon: Icon(
                            j.status == TransferStatus.paused
                                ? Icons.play_arrow
                                : Icons.pause,
                          ),
                        ),
                      if (j.status == TransferStatus.failed)
                        IconButton(
                          tooltip: 'Retry',
                          onPressed: () => m.transfers!.resume(j.id),
                          icon: const Icon(Icons.refresh),
                        ),
                      if (!j.terminal)
                        IconButton(
                          tooltip: 'Cancel transfer',
                          onPressed: () => m.transfers!.cancel(j.id),
                          icon: const Icon(Icons.close),
                        ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '${destination?.name ?? 'Workspace'} · ${j.direction == TransferDirection.upload ? 'Sharing' : 'Downloading'}',
                  ),
                  const SizedBox(height: 12),
                  TransferProgressDetails(
                    job: j,
                    progressAge: () =>
                        m.transfers?.timeSinceLastMeasuredProgress(j.id),
                  ),
                  if (m.database?.readSetting(m.importErrorMarker(j.id)) !=
                      null)
                    TextButton.icon(
                      onPressed: () => run(() => m.retryMediaImport(j.id)),
                      icon: const Icon(Icons.warning_amber),
                      label: const Text(
                        'Saved download needs recovery · retry validation',
                      ),
                    ),
                  if (j.error != null)
                    Text(
                      j.error!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                ],
              ),
            );
          },
        );
  Future<void> _downloadSharedFile(RemoteFile file) async {
    final path = await m.downloadSharedFile(file);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('${p.basename(path)} saved locally.'),
        action: SnackBarAction(
          label: Platform.isIOS ? 'Share' : 'Show folder',
          onPressed: () => run(() async {
            if (Platform.isIOS) {
              await m.shareSavedPart(path);
            } else if (!await launchUrl(Uri.directory(p.dirname(path)))) {
              throw StateError('The downloaded folder could not be opened.');
            }
          }),
        ),
      ),
    );
  }

  Future<void> _shareFile() async {
    final file = await openFile();
    if (file != null) await m.shareFile(file.path);
  }

  Widget _settings() => ListView(
    key: const ValueKey('workspace-settings'),
    padding: const EdgeInsets.all(24),
    children: [
      Text('Make it yours', style: Theme.of(context).textTheme.headlineSmall),
      const SizedBox(height: 20),
      DropdownButtonFormField<ThemeMode>(
        initialValue: widget.appearance,
        decoration: const InputDecoration(labelText: 'Appearance'),
        items: [
          for (final v in ThemeMode.values)
            DropdownMenuItem(value: v, child: Text(v.name)),
        ],
        onChanged: (v) {
          if (v != null) widget.onAppearance(v);
        },
      ),
      SwitchListTile.adaptive(
        contentPadding: EdgeInsets.zero,
        secondary: const Icon(Icons.ac_unit_rounded),
        title: const Text('December accents'),
        subtitle: const Text('Show seasonal details during December.'),
        value: _decemberAccents,
        onChanged: m.database == null
            ? null
            : (value) {
                m.database!.writeSetting('decemberAccents', value);
                setState(() => _decemberAccents = value);
              },
      ),
      const SizedBox(height: 16),
      TextFormField(
        initialValue: m.creatorName,
        decoration: const InputDecoration(labelText: 'Your display name'),
        onFieldSubmitted: (v) => run(() async => m.setCreator(v)),
      ),
      const SizedBox(height: 24),
      TextFormField(
        key: ValueKey('workspaceName-${m.workspace?.id}'),
        initialValue: m.workspace?.name ?? '',
        decoration: const InputDecoration(labelText: 'Workspace name'),
        onFieldSubmitted: (value) => run(
          () => m.saveWorkspace(m.workspace!.copyWith(name: value.trim())),
        ),
      ),
      const SizedBox(height: 12),
      Wrap(
        spacing: 12,
        children: [
          for (final color in [
            0xff5865e8,
            0xff16866b,
            0xff9954b8,
            0xffbc6337,
            0xff3b79a4,
          ])
            IconButton(
              tooltip: 'Workspace colour',
              onPressed: () => run(
                () => m.saveWorkspace(
                  m.workspace!.copyWith(
                    appearance: WorkspaceAppearance(
                      accentArgb: color,
                      icon: m.workspace!.appearance.icon,
                    ),
                  ),
                ),
              ),
              icon: Icon(
                m.workspace?.appearance.accentArgb == color
                    ? Icons.check_circle
                    : Icons.circle,
                color: Color(color),
              ),
            ),
        ],
      ),
      const SizedBox(height: 32),
      Text(
        'Workspace sharing',
        style: Theme.of(context).textTheme.headlineSmall,
      ),
      const SizedBox(height: 12),
      Text(
        m.workspace == null || !m.sharingConfigured(m.workspace!)
            ? 'No sharing destination selected. Recordings are local.'
            : m.sharingDestination,
      ),
      const SizedBox(height: 8),
      Align(
        alignment: Alignment.centerLeft,
        child: OutlinedButton.icon(
          onPressed: m.recording ? null : () => run(_chooseWorkspaceFolder),
          icon: const Icon(Icons.folder_open),
          label: Text(
            Platform.isIOS
                ? 'Choose Files sharing folder'
                : 'Choose local or network folder',
          ),
        ),
      ),
      ListTile(
        contentPadding: EdgeInsets.zero,
        title: const Text('Connect a sharing or streaming account'),
        subtitle: const Text('Telegram, YouTube and Twitch'),
        leading: const Icon(Icons.link),
        onTap: () => Navigator.of(context).push(
          MaterialPageRoute<void>(builder: (_) => ConnectionsPage(model: m)),
        ),
      ),
      const SizedBox(height: 16),
      ListTile(
        contentPadding: EdgeInsets.zero,
        title: const Text('Workspace timezone'),
        subtitle: Text(
          (m.workspace?.timeZone ?? 'UTC')
              .replaceAll('_', ' ')
              .replaceAll('/', ' · '),
        ),
        trailing: const Icon(Icons.chevron_right),
        onTap: () => run(_chooseTimezone),
      ),
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: const Text('Automatically share completed footage'),
        subtitle: const Text(
          'Only to the workspace shown before recording. No originals are deleted.',
        ),
        value: m.workspace?.autoShare ?? false,
        onChanged:
            m.workspace == null ||
                !m.sharingConfigured(m.workspace!) ||
                m.recording
            ? null
            : (value) => run(() async {
                final w = m.workspace!;
                await m.saveWorkspace(w.copyWith(autoShare: value));
              }),
      ),
      Align(
        alignment: Alignment.centerLeft,
        child: TextButton.icon(
          onPressed: m.recording ? null : () => run(_newWorkspace),
          icon: const Icon(Icons.add),
          label: const Text('Create workspace'),
        ),
      ),
      const SizedBox(height: 24),
      if (Platform.isWindows)
        ListTile(
          title: const Text('Microphone'),
          subtitle: const Text(
            'Choose an input explicitly. A disconnected microphone is never replaced silently.',
          ),
          leading: const Icon(Icons.mic_none),
          onTap: m.recording
              ? null
              : () => run(() async {
                  final inputs = await m.audioInputs();
                  if (!mounted) return;
                  final choice = await showDialog<CaptureAudioInput>(
                    context: context,
                    builder: (c) => SimpleDialog(
                      title: const Text('Choose microphone'),
                      children: [
                        for (final input in inputs)
                          SimpleDialogOption(
                            onPressed: () => Navigator.pop(c, input),
                            child: Text(input.name),
                          ),
                        SimpleDialogOption(
                          onPressed: () => Navigator.pop(c),
                          child: const Text('Cancel'),
                        ),
                      ],
                    ),
                  );
                  if (choice != null) await m.selectAudioInput(choice);
                }),
        ),
      if (Platform.isWindows)
        ListTile(
          leading: const Icon(Icons.folder_open_outlined),
          title: const Text('Recording folder'),
          subtitle: Text(m.recordingRoot.path),
          onTap: m.recording || m.busy || m.broadcastHealth.active
              ? null
              : () => run(() async {
                  final folder = await getDirectoryPath(
                    confirmButtonText: 'Save new recordings here',
                  );
                  if (folder != null) await m.chooseRecordingDirectory(folder);
                }),
        ),
      ListTile(
        title: const Text('Streaming destination'),
        subtitle: Text(
          m.broadcastDestinationName ??
              'YouTube, Twitch or a custom RTMP destination',
        ),
        leading: const Icon(Icons.sensors),
        onTap: () => run(_configureStream),
      ),
      DropdownButtonFormField<int>(
        isExpanded: true,
        initialValue:
            m.database?.readSetting('uploadBytesPerSecond') as int? ?? 0,
        decoration: const InputDecoration(labelText: 'Sharing bandwidth'),
        items: const [
          DropdownMenuItem(
            value: 0,
            child: Text(
              'Automatic · pause during livestreams',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          DropdownMenuItem(value: 500000, child: Text('500 KB/s')),
          DropdownMenuItem(value: 2000000, child: Text('2 MB/s')),
          DropdownMenuItem(value: 5000000, child: Text('5 MB/s')),
        ],
        onChanged: (v) {
          if (v != null) m.setBandwidthLimit(v == 0 ? null : v);
        },
      ),
      const SizedBox(height: 16),
      ExpansionTile(
        tilePadding: EdgeInsets.zero,
        title: const Text('Advanced'),
        children: [
          DropdownButtonFormField<int>(
            isExpanded: true,
            initialValue: m.segmentSeconds,
            decoration: const InputDecoration(
              labelText: 'Completed part duration',
            ),
            items: const [
              DropdownMenuItem(value: 60, child: Text('About one minute')),
              DropdownMenuItem(value: 120, child: Text('About two minutes')),
              DropdownMenuItem(
                value: 300,
                child: Text('About five minutes · recommended'),
              ),
            ],
            onChanged: m.recording || m.broadcastHealth.active
                ? null
                : (v) {
                    if (v != null) run(() => m.setSegmentDuration(v));
                  },
          ),
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 12),
            child: Text(
              'Footage stays continuous. Parts also close before reaching the safe sharing size.',
            ),
          ),
          if (Platform.isIOS)
            SwitchListTile(
              title: const Text('Development camera source'),
              subtitle: const Text(
                'List internal cameras for testing. Never selected automatically.',
              ),
              value: m.includeTestCamera,
              onChanged: m.recording
                  ? null
                  : (v) => run(() async {
                      m.includeTestCamera = v;
                      await m.refreshSources();
                    }),
            ),
          SwitchListTile(
            title: const Text('Align common audio automatically'),
            subtitle: const Text(
              'Use a reliable waveform match when available. Keep clock/manual timing when audio is uncertain.',
            ),
            value: m.database?.readSetting('waveformAlignment') != false,
            onChanged: (v) => setState(
              () => m.database?.writeSetting('waveformAlignment', v),
            ),
          ),
          SwitchListTile(
            title: const Text('Correct reliably measured clock drift'),
            subtitle: const Text(
              'Keep matching footage aligned during long sessions. Original files are preserved; uncertain measurements are ignored.',
            ),
            value: m.database?.readSetting('driftCorrection') != false,
            onChanged: (v) =>
                setState(() => m.database?.writeSetting('driftCorrection', v)),
          ),
          if (Platform.isWindows)
            SwitchListTile(
              title: const Text('Lower game audio during speech'),
              value:
                  (m.database?.readSetting('audioProcessing') is Map) &&
                  ((m.database!.readSetting('audioProcessing')
                          as Map)['duck'] ==
                      true),
              onChanged: (v) => run(
                () => m.setAudioProcessing(
                  duck: v,
                  noiseSuppression:
                      (m.database!.readSetting('audioProcessing')
                          as Map?)?['noiseSuppression'] ==
                      true,
                ),
              ),
            ),
          if (Platform.isWindows)
            SwitchListTile(
              title: const Text('Microphone noise suppression'),
              value:
                  (m.database?.readSetting('audioProcessing') is Map) &&
                  ((m.database!.readSetting('audioProcessing')
                          as Map)['noiseSuppression'] ==
                      true),
              onChanged: (v) => run(
                () => m.setAudioProcessing(
                  duck:
                      (m.database!.readSetting('audioProcessing')
                          as Map?)?['duck'] ==
                      true,
                  noiseSuppression: v,
                ),
              ),
            ),
          if (Platform.isWindows) ...[
            ExpansionTile(
              title: const Text('Audio levels and additional sources'),
              children: [
                const Padding(
                  padding: EdgeInsets.all(16),
                  child: Text(
                    'Conservative levels, compression and limiting preserve clear speech. Additional sources create tracks only when selected.',
                  ),
                ),
                for (final slot in ['game', 'microphone', 'voiceChat'])
                  _audioGainControl(slot),
                Padding(
                  padding: const EdgeInsets.all(16),
                  child: _audioControls(const ['additional1', 'additional2']),
                ),
              ],
            ),
          ],
          if (Platform.isWindows || Platform.isIOS)
            ListTile(
              title: const Text('Stream overlays'),
              subtitle: Text(
                Platform.isIOS
                    ? 'Layers, video, browser, live chat and counters. Saved gameplay stays clean.'
                    : 'Text, images, video and browser sources.',
              ),
              leading: const Icon(Icons.layers_outlined),
              onTap: () => run(_configureOverlay),
            ),
          if (Platform.isWindows)
            ListTile(
              title: const Text('Close recording engine'),
              subtitle: const Text(
                'Available only while recording and streaming are stopped.',
              ),
              leading: const Icon(Icons.power_settings_new),
              onTap: () => run(m.closeIdleEngine),
            ),
          ListTile(
            title: const Text('Check clock accuracy'),
            subtitle: const Text(
              'Optional one-time check with a time server you choose.',
            ),
            leading: const Icon(Icons.schedule),
            onTap: () => run(_measureClock),
          ),
          SwitchListTile(
            title: const Text('Apply a fresh network clock estimate'),
            subtitle: const Text(
              'Off by default. Stale or uncertain estimates are ignored. No background server checks.',
            ),
            value: m.database?.readSetting('useNetworkClock') == true,
            onChanged: (v) =>
                setState(() => m.database?.writeSetting('useNetworkClock', v)),
          ),
          ListTile(
            title: const Text('Export diagnostics'),
            subtitle: const Text(
              'Includes technical status, with credentials and private paths removed.',
            ),
            leading: const Icon(Icons.bug_report_outlined),
            onTap: () => run(_exportDiagnostics),
          ),
          ListTile(
            title: const Text('Recover recording library'),
            subtitle: const Text(
              'Restore metadata from saved recording manifests.',
            ),
            leading: const Icon(Icons.restore),
            onTap: () => run(m.recoverLibrary),
          ),
          ListTile(
            title: const Text('Connected accounts'),
            subtitle: const Text(
              'Private Telegram sharing, YouTube and Twitch.',
            ),
            leading: const Icon(Icons.link),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => ConnectionsPage(model: m),
              ),
            ),
          ),
          const ListTile(
            title: Text('Media engine qualification'),
            subtitle: Text(
              'This source build still requires native builds and physical capture-card verification.',
            ),
          ),
          ListTile(
            title: const Text('Reconnect recording engine'),
            leading: const Icon(Icons.refresh),
            onTap: () => run(m.reconnect),
          ),
          ListTile(
            title: const Text('About'),
            leading: const Icon(Icons.info_outline),
            onTap: () => showAboutDialog(
              context: context,
              applicationName: Brand.name,
              applicationVersion: applicationVersion,
              applicationLegalese:
                  'Open source · GPL-2.0-or-later\nNo analytics. No advertising.',
              children: [
                for (final entry in {
                  'Website': Brand.website,
                  'Source code': Brand.repository,
                }.entries)
                  if (entry.value.isNotEmpty)
                    TextButton(
                      onPressed: () => run(() async {
                        if (!await launchUrl(
                          Uri.parse(entry.value),
                          mode: LaunchMode.externalApplication,
                        )) {
                          throw StateError('This link could not be opened.');
                        }
                      }),
                      child: Text(entry.key),
                    ),
              ],
            ),
          ),
        ],
      ),
    ],
  );
  Future<void> _chooseWorkspaceFolder() async {
    final w = m.workspace!;
    if (Platform.isIOS) {
      final choice = await AppleRecordingEngine.pickSharedFolder();
      if (choice == null) return;
      await m.saveWorkspace(
        w.copyWith(
          storageProviderId: 'nativeFolder',
          storageDestinationId: choice['bookmarkId'] as String,
          clearDestinationPath: true,
          autoShare: false,
        ),
      );
      m.database!.writeSetting(
        m.workspaceSettingKey('folderName', w.id),
        choice['name'],
      );
    } else {
      final folder = await getDirectoryPath(
        confirmButtonText: 'Use sharing folder',
      );
      if (folder == null) return;
      await m.saveWorkspace(
        w.copyWith(
          destinationPath: folder,
          storageProviderId: 'localFolder',
          clearStorageDestination: true,
          autoShare: false,
        ),
      );
    }
  }

  Future<void> _chooseQuality() async {
    final choices = await m.qualityChoices();
    if (!mounted) return;
    final choice = await showDialog<String>(
      context: context,
      builder: (c) => SimpleDialog(
        title: const Text('Recording quality'),
        children: [
          for (final value in choices)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(c, value),
              child: Text(switch (value) {
                'standard' =>
                  _usesIpadLayout
                      ? 'Smaller files'
                      : 'Standard · smaller files',
                'best' => _usesIpadLayout ? 'Best' : 'Best available',
                _ =>
                  _usesIpadLayout ? 'Good · recommended' : 'High · recommended',
              }),
            ),
        ],
      ),
    );
    if (choice != null) await m.setQuality(choice);
  }

  Widget _audioControls([
    List<String> slots = const ['game', 'microphone', 'voiceChat'],
  ]) => Wrap(
    spacing: 16,
    runSpacing: 16,
    children: [
      for (final slot in slots)
        SizedBox(
          width: 225,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(switch (slot) {
                      'game' => 'Game audio',
                      'microphone' => 'Microphone',
                      'voiceChat' => 'Voice chat',
                      'additional1' => 'Additional audio 1',
                      _ => 'Additional audio 2',
                    }, style: const TextStyle(fontWeight: FontWeight.w600)),
                  ),
                  Switch(
                    value: m.audioEnabled[slot] == true,
                    onChanged: m.audioNames[slot] == null
                        ? null
                        : (v) => run(() => m.enableAudio(slot, v)),
                  ),
                ],
              ),
              TextButton.icon(
                onPressed: m.recording
                    ? null
                    : () => run(() => _chooseAudio(slot)),
                icon: Icon(
                  slot == 'microphone'
                      ? Icons.mic_none
                      : Icons.volume_up_outlined,
                  size: 18,
                ),
                label: Text(m.audioNames[slot] ?? 'Choose source'),
              ),
              if (m.audioMeters.any((a) => a['slot'] == slot))
                LinearProgressIndicator(
                  value:
                      ((m.audioMeters.firstWhere(
                                    (a) => a['slot'] == slot,
                                  )['peak']
                                  as num)
                              .toDouble())
                          .clamp(0, 1),
                  semanticsLabel: '$slot audio activity',
                ),
            ],
          ),
        ),
    ],
  );
  Widget _audioGainControl(String slot) {
    final settings =
        m.database?.readSetting('audioProcessing') as Map? ?? const {};
    final key = switch (slot) {
      'game' => 'gameGainDb',
      'microphone' => 'microphoneGainDb',
      _ => 'voiceGainDb',
    };
    var value =
        ((settings[key] as num?)?.toDouble() ?? (slot == 'game' ? -9 : -3))
            .clamp(-24.0, 6.0);
    return StatefulBuilder(
      builder: (context, update) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Text(
              '${switch (slot) {
                'game' => 'Game audio',
                'microphone' => 'Microphone',
                _ => 'Voice chat',
              }} · ${value.toStringAsFixed(0)} dB',
            ),
          ),
          Slider(
            value: value,
            min: -24,
            max: 6,
            divisions: 30,
            label: '${value.toStringAsFixed(0)} dB',
            onChanged: (v) => update(() => value = v),
            onChangeEnd: (v) => run(
              () => m.setAudioProcessing(
                duck: settings['duck'] == true,
                noiseSuppression: settings['noiseSuppression'] == true,
                gameGainDb: slot == 'game' ? v : null,
                microphoneGainDb: slot == 'microphone' ? v : null,
                voiceGainDb: slot == 'voiceChat' ? v : null,
              ),
            ),
          ),
        ],
      ),
    );
  }

  Future<void> _chooseAudio(String slot) async {
    final choices = await m.audioChoices(slot);
    if (!mounted) return;
    final choice = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (c) => SimpleDialog(
        title: Text(
          'Choose ${slot == 'voiceChat' ? 'voice chat' : slot} audio',
        ),
        children: [
          if (choices.isEmpty)
            const Padding(
              padding: EdgeInsets.all(24),
              child: Text(
                'No compatible sources found. Open the application or connect the input, then try again.',
              ),
            ),
          for (final item in choices)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(c, item),
              child: Text(item['name'] as String),
            ),
        ],
      ),
    );
    if (choice != null) await m.chooseAudio(slot, choice);
  }

  Future<void> _configureStream() async {
    final name = TextEditingController(
      text: m.broadcastDestinationName ?? 'My stream',
    );
    final endpoint = TextEditingController(
      text: 'rtmps://a.rtmps.youtube.com/live2',
    );
    final key = TextEditingController();
    String platform = 'youtube';
    try {
      final choice = await showDialog<bool>(
        context: context,
        builder: (c) => StatefulBuilder(
          builder: (c, update) => AlertDialog(
            title: const Text('Streaming destination'),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  DropdownButtonFormField<String>(
                    initialValue: platform,
                    items: const [
                      DropdownMenuItem(
                        value: 'youtube',
                        child: Text('YouTube'),
                      ),
                      DropdownMenuItem(value: 'twitch', child: Text('Twitch')),
                      DropdownMenuItem(
                        value: 'custom',
                        child: Text('Custom RTMP'),
                      ),
                    ],
                    onChanged: (value) {
                      if (value != null) {
                        update(() {
                          platform = value;
                          endpoint.text = value == 'youtube'
                              ? 'rtmps://a.rtmps.youtube.com/live2'
                              : value == 'twitch'
                              ? 'rtmps://ingest.global-contribute.live-video.net/app'
                              : '';
                        });
                      }
                    },
                  ),
                  const SizedBox(height: 16),
                  TextField(
                    controller: name,
                    decoration: const InputDecoration(
                      labelText: 'Display name',
                    ),
                  ),
                  const SizedBox(height: 16),
                  if (platform == 'custom')
                    TextField(
                      controller: endpoint,
                      autocorrect: false,
                      decoration: const InputDecoration(
                        labelText: 'RTMP/RTMPS endpoint',
                      ),
                    ),
                  const SizedBox(height: 16),
                  TextField(
                    controller: key,
                    obscureText: true,
                    autocorrect: false,
                    enableSuggestions: false,
                    decoration: const InputDecoration(labelText: 'Stream key'),
                  ),
                  const SizedBox(height: 16),
                  const Text(
                    'Use a stream key from your platform account, or connect it through Connected accounts for supported title and connection controls. Keys stay in secure storage.',
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(c, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(c, true),
                child: const Text('Save destination'),
              ),
            ],
          ),
        ),
      );
      if (choice == true) {
        await m.configureBroadcast(
          name: name.text.trim(),
          platform: platform,
          endpoint: endpoint.text,
          key: key.text,
        );
      }
    } finally {
      name.dispose();
      endpoint.dispose();
      key.clear();
      key.dispose();
    }
  }

  Future<void> _chooseTimezone() async {
    var search = '';
    final value = await showDialog<String>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (c, update) => AlertDialog(
          title: const Text('Workspace timezone'),
          content: SizedBox(
            width: 420,
            height: 400,
            child: Column(
              children: [
                TextField(
                  decoration: const InputDecoration(
                    hintText: 'Search city or region',
                    prefixIcon: Icon(Icons.search),
                  ),
                  onChanged: (v) => update(() => search = v.toLowerCase()),
                ),
                Expanded(
                  child: ListView(
                    children: [
                      for (final zone in m.availableTimezones.where(
                        (z) =>
                            search.isEmpty ||
                            z
                                .replaceAll('_', ' ')
                                .toLowerCase()
                                .contains(search),
                      ))
                        ListTile(
                          title: Text(
                            zone.replaceAll('_', ' ').replaceAll('/', ' · '),
                          ),
                          onTap: () => Navigator.pop(c, zone),
                        ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c),
              child: const Text('Cancel'),
            ),
          ],
        ),
      ),
    );
    if (value != null) {
      await m.saveWorkspace(m.workspace!.copyWith(timeZone: value));
    }
  }

  Future<void> _measureClock() async {
    final server = TextEditingController(
      text: m.database?.readSetting('clockHost') as String? ?? '',
    );
    try {
      final accepted = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('Check clock accuracy'),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Text(
                'This contacts the server once using SNTP. Results are unauthenticated estimates and cannot prove frame-perfect synchronisation.',
              ),
              const SizedBox(height: 16),
              TextField(
                controller: server,
                autocorrect: false,
                decoration: const InputDecoration(
                  labelText: 'Time server hostname',
                ),
              ),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('Check time'),
            ),
          ],
        ),
      );
      if (accepted == true) await m.measureClock(server.text);
    } finally {
      server.dispose();
    }
  }

  Future<void> _exportDiagnostics() async {
    final path = await m.diagnosticReport();
    if (Platform.isIOS) {
      await m.shareSavedPart(path);
      return;
    }
    final destination = await getSaveLocation(
      suggestedName: 'Diagnostics.json',
    );
    if (destination != null) await XFile(path).saveTo(destination.path);
  }

  Future<void> _configureOverlay() async {
    await Navigator.of(
      context,
    ).push(MaterialPageRoute<void>(builder: (_) => OverlayPage(model: m)));
  }

  Future<void> _newWorkspace() async {
    final input = TextEditingController();
    final name = await showDialog<String>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('New workspace'),
        content: TextField(
          controller: input,
          autofocus: true,
          decoration: const InputDecoration(labelText: 'Workspace name'),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, input.text.trim()),
            child: const Text('Create'),
          ),
        ],
      ),
    );
    input.dispose();
    if (name != null && name.isNotEmpty) {
      await m.saveWorkspace(WorkspaceRecord(id: const Uuid().v4(), name: name));
    }
  }

  static String _transferLabel(TransferStatus status) => switch (status) {
    TransferStatus.waitingForNetwork => 'Waiting for network',
    TransferStatus.waitingForProvider => 'Waiting for destination',
    _ => status.name[0].toUpperCase() + status.name.substring(1),
  };
}
