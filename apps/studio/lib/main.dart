import 'package:studio_media/studio_media.dart' show Mp4ContainerProbe;
import 'dart:async';
import 'dart:convert' show utf8, jsonEncode;
import 'package:crypto/crypto.dart' show sha256;
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;
import 'package:flutter/services.dart';
import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path/path.dart' as p;
import 'package:studio_core/studio_core.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_design_system/studio_design_system.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';
import 'package:studio_storage/studio_storage.dart';
import 'package:timezone/timezone.dart' as tz;
import 'package:uuid/uuid.dart';
import 'playback.dart';
import 'windows_source_picker.dart';
import 'discord_voice.dart';
import 'gallery_thumbnail.dart';
import 'gallery_date.dart';
import 'gift_tag.dart';
import 'present_code.dart';
import 'moments.dart';
import 'nearby_send.dart';
import 'local_transfer.dart';
import 'local_identity.dart';
import 'stream_import.dart';
import 'storage_policy.dart';
import 'package:studio_telegram/studio_telegram.dart'
    show telegramVideoThumbnail;
import 'capture_format_choice.dart';
import 'capture_preview.dart';
import 'capture_guide.dart';
import 'connections_page.dart';
import 'controller_navigation.dart';
import 'highlight_shortcuts.dart';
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

part 'desktop_shell.dart';
part 'ipad_studio.dart';

part 'library_gallery.dart';
part 'gift_settings.dart';
part 'moments_ui.dart';
part 'local_transfer_dialog.dart';
part 'storage_settings.dart';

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

ThemeMode studioAppearance(Object? value) =>
    ThemeMode.values.where((mode) => mode.name == value).firstOrNull ??
    ThemeMode.dark;

class StudioApp extends StatefulWidget {
  const StudioApp({super.key});
  @override
  State<StudioApp> createState() => _StudioAppState();
}

class _StudioAppState extends State<StudioApp> with WidgetsBindingObserver {
  final model = WorkspaceController();
  ThemeMode appearance = studioAppearance(null);
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    model.initialize().then((_) {
      final value = model.database?.readSetting('appearance');
      if (mounted) {
        setState(() => appearance = studioAppearance(value));
      }
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    model.setForeground(state == AppLifecycleState.resumed);
    if (voiceTrial && state == AppLifecycleState.paused) {
      unawaited(model.discordVoice.end("Studio left the foreground."));
    }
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

enum _SettingsPage {
  discord('Discord voices'),
  stream('Streaming'),
  sharing('Uploads and sharing'),
  recording('Recording'),
  storage('Storage'),
  appearance('Appearance'),
  workspace('Workspace'),
  sync('Sync and timing'),
  support('Help and diagnostics');

  const _SettingsPage(this.title);
  final String title;
}

class _WorkspaceShellState extends State<WorkspaceShell>
    with WidgetsBindingObserver {
  bool _showMoments = false;
  final _chosenMoments = <String>{};
  void _clipState(VoidCallback action) => setState(action);
  void _refreshPresent() => setState(() {});
  Timer? _wake;
  DateTime? _wakeAt;
  String? _offeredGift;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    if (Platform.isWindows) m.attachHighlightShortcuts();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    // Allow another offer after an interrupted launch, never in a rebuild loop.
    // Completed presents remain suppressed by the durable watched flag.
    if (state == AppLifecycleState.paused) _offeredGift = null;
    if (state == AppLifecycleState.resumed &&
        mounted &&
        !m.loading &&
        !m.onboardingRequired) {
      if (Platform.isIOS && m.presentAccess.enabled) setState(() {});
      _schedulePresent();
    }
  }

  @override
  void dispose() {
    _wake?.cancel();
    m.detachHighlightShortcuts();
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  int page = 0;
  String query = '';
  String? creatorFilter;
  bool exporting = false;
  final _creatorPalette = GalleryCreatorPalette();
  Color _galleryColor(String creator) => _creatorPalette.color(
    creator,
    database: m.database,
    workspace: m.workspace?.id,
    destination: m.workspace?.storageDestinationId,
  );

  final _playedCovers = <(String?, String?, String?), String>{};
  (String?, String?, String?) _coverKey(String? hash) =>
      (m.workspace?.id, m.workspace?.storageDestinationId, hash);
  bool _galleryDetailsOpen = false, _galleryPlayerOpen = false;
  final selected = <String>{};
  final selectedClips = <String, RemoteFile>{};
  int get _selectedVideoCount =>
      selected.length + groupGalleryFiles(selectedClips.values.toList()).length;
  void _clearSelection() {
    selected.clear();
    selectedClips.clear();
  }

  WorkspaceController get m => widget.model;
  static const labels = ['Record', 'Gallery', 'Transfers', 'Settings'];
  bool get _usesIpadLayout => Theme.of(context).platform == TargetPlatform.iOS;
  StudioDatabase? _decemberSettingsDatabase;
  bool _decemberAccents = true;
  bool get _showsDecemberAccents =>
      _decemberAccents && DateTime.now().month == DateTime.december;

  void _navigateTo(int destination) {
    final shouldRefresh = destination == 1 && (!_usesIpadLayout || page != 2);
    setState(() {
      page = destination;
      _section = null;
    });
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

  Future<String?> _chooseRecordingName(RecordingRecord recording) {
    if (!mounted) return Future.value();
    var title = recording.displayTitle;
    return showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Name recording'),
        content: TextFormField(
          initialValue: title,
          maxLength: 512,
          textInputAction: TextInputAction.done,
          onChanged: (value) => title = value,
          onFieldSubmitted: (value) =>
              Navigator.pop(dialogContext, value.trim()),
          decoration: const InputDecoration(
            labelText: 'Recording name',
            counterText: '',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, title.trim()),
            child: const Text('Save'),
          ),
        ],
      ),
    );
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
      if (Platform.isIOS && m.presentAccess.enabled) {
        final now = DateTime.now();
        if (!m.loading && m.awaitingPresentProfile(now)) {
          return Scaffold(
            body: Center(
              child: TweenAnimationBuilder<double>(
                duration: const Duration(seconds: 9),
                tween: Tween(begin: 0, end: 1),
                builder: (_, value, child) => value < 1
                    ? const CircularProgressIndicator.adaptive()
                    : FilledButton(
                        onPressed: m.retryPresentProfile,
                        child: const Text('Check connection and try again'),
                      ),
              ),
            ),
          );
        }
        if (m.loading) {
          return const Scaffold(
            body: Center(child: CircularProgressIndicator.adaptive()),
          );
        }
        if (m.needsPresentCode(now)) {
          return PresentCode(
            accept: (value) => m.unlockPresent(value, DateTime.now()),
          );
        }
        final gift = m.preparedGift;
        if (gift != null &&
            m.presentAccess.matches(gift) &&
            gift.due(now) &&
            !m.giftOpened) {
          _schedulePresent();
          return Scaffold(
            body: Center(
              child: m.giftWorking || _offeredGift == null
                  ? const CircularProgressIndicator.adaptive()
                  : FilledButton(
                      onPressed: () => setState(() => _offeredGift = null),
                      child: const Text('Continue'),
                    ),
            ),
          );
        }
      }
      if (!m.loading && m.onboardingRequired) {
        return OnboardingPage(model: m);
      }
      if (!m.loading) _schedulePresent();
      final ipad = _usesIpadLayout;
      final wide =
          !ipad &&
          MediaQuery.sizeOf(context).width >= 850 &&
          MediaQuery.textScalerOf(context).scale(1) <= 1.3;
      return ControllerNavigation(
        onTab: (delta) {
          final pages = ipad ? const [0, 1, 3] : const [0, 1, 2, 3];
          final current = ipad && page == 2 ? 1 : pages.indexOf(page);
          _navigateTo(pages[(current + delta) % pages.length]);
        },
        onBack: () {
          if (page == 1 && (selected.isNotEmpty || selectedClips.isNotEmpty)) {
            setState(_clearSelection);
          } else if (page == 3 && _section != null) {
            setState(() => _section = null);
          } else if (page != 0) {
            _navigateTo(page == 2 && ipad ? 1 : 0);
          }
        },
        child: Scaffold(
          extendBody: !wide,
          body: StudioBackdrop(
            safeBottom: !(ipad && page == 1 && !_showMoments),
            child: Row(
              children: [
                if (wide)
                  _DesktopNavigation(
                    labels: labels,
                    selectedIndex: page,
                    onSelected: _navigateTo,
                  ),
                Expanded(
                  child: m.loading
                      ? const Center(child: CircularProgressIndicator())
                      : Column(
                          children: [
                            _header(wide),
                            if (m.editingProgress case final progress?)
                              Padding(
                                padding: const EdgeInsets.fromLTRB(
                                  24,
                                  0,
                                  24,
                                  12,
                                ),
                                child: Column(
                                  crossAxisAlignment:
                                      CrossAxisAlignment.stretch,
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
                                          m.recording ||
                                              m.broadcastHealth.active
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
                                  start: () => run(_startWithStorage),
                                  stop: () => run(
                                    () => m.stopAndNameRecording(
                                      _chooseRecordingName,
                                    ),
                                  ),
                                  chooseSource: () => run(_chooseSource),
                                  reconnect: () => run(m.prepareEquipment),
                                  chooseQuality: () => run(_chooseQuality),
                                  chooseSharing: () => setState(() {
                                    page = 3;
                                    _section = _SettingsPage.sharing;
                                  }),
                                  openTransfers: () => _navigateTo(2),
                                  toggleStreaming: () => run(_streamAction),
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
              : _DesktopNavigation(
                  labels: labels,
                  selectedIndex: page,
                  onSelected: _navigateTo,
                  compact: true,
                ),
        ),
      );
    },
  );

  bool get _ipadGalleryHeader =>
      _usesIpadLayout &&
      MediaQuery.sizeOf(context).width >= 760 &&
      MediaQuery.textScalerOf(context).scale(14) <= 17;

  Widget _header(bool wide) {
    final ipad = _usesIpadLayout;
    final theme = Theme.of(context);
    final title = labels[page];
    final season = _showsDecemberAccents && !(ipad && page == 0)
        ? Icon(
            Icons.ac_unit_rounded,
            key: const ValueKey('december-accent'),
            size: 20,
            color: theme.colorScheme.tertiary,
          )
        : null;
    if (!ipad) {
      return _DesktopHeader(
        title: title,
        wide: wide,
        season: season,
        workspaceMenu: page == 1 || m.workspace == null
            ? null
            : (compact) => _workspacePicker(ipad: false, compact: compact),
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 16),
      child: Row(
        children: [
          Expanded(child: Text(title, style: theme.textTheme.headlineLarge)),
          if (season != null && page == 3) ...[
            season,
            const SizedBox(width: 12),
          ],
          if (page == 1 && _ipadGalleryHeader) ...[
            _galleryTabs(),
            const SizedBox(width: 8),
          ],
          if (page == 1)
            TextButton.icon(
              onPressed: () => _navigateTo(2),
              icon: const Icon(Icons.swap_vert_rounded),
              label: const Text('Transfers'),
            )
          else if (page == 2 &&
              m.jobs.any(
                (job) => !job.terminal || job.status == TransferStatus.failed,
              ))
            TextButton(
              onPressed: () => run(_shareFile),
              child: const Text('Share file'),
            )
          else if (page == 3 && m.workspace != null)
            _workspacePicker(ipad: true),
        ],
      ),
    );
  }

  Widget _workspacePicker({required bool ipad, bool compact = false}) {
    final workspace = m.workspace!;
    final enabled =
        !m.recording && !m.busy && !exporting && m.exportPhase == null;
    return PopupMenuButton<String>(
      tooltip: 'Switch workspace',
      enabled: enabled,
      initialValue: workspace.id,
      position: ipad ? null : PopupMenuPosition.under,
      borderRadius: ipad ? null : BorderRadius.circular(24),
      shape: ipad
          ? null
          : RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      onSelected: (id) => run(() async {
        await m.selectWorkspace(m.workspaces.firstWhere((w) => w.id == id));
        if (mounted) {
          setState(() {
            _clearSelection();
            creatorFilter = null;
          });
        }
      }),
      itemBuilder: (_) => [
        for (final candidate in m.workspaces)
          PopupMenuItem(
            value: candidate.id,
            child: ipad
                ? Text(candidate.name)
                : Row(
                    children: [
                      _WorkspaceAvatar(workspace: candidate),
                      const SizedBox(width: 10),
                      Expanded(child: Text(candidate.name)),
                      if (candidate.id == workspace.id)
                        const Icon(Icons.check_rounded, size: 18),
                    ],
                  ),
          ),
      ],
      child: ipad
          ? Row(
              children: [
                Icon(
                  Icons.people_outline,
                  size: 20,
                  color: Theme.of(context).colorScheme.primary,
                ),
                const SizedBox(width: 8),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 180),
                  child: Text(workspace.name, overflow: TextOverflow.ellipsis),
                ),
                const SizedBox(width: 6),
                const Icon(Icons.expand_more, size: 18),
              ],
            )
          : _DesktopWorkspaceChip(
              workspace: workspace,
              compact: compact,
              enabled: enabled,
            ),
    );
  }

  List<Widget> _workspaceFeedback({bool embedded = false}) => [
    if (m.showStorageTargetWarning) _storageWarning(),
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
        m.captureHoldLabel ?? 'Transfers paused',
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
        constraints: BoxConstraints(
          maxWidth: ((MediaQuery.sizeOf(context).height - 326) * 16 / 9).clamp(
            560.0,
            1100.0,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (Platform.isWindows &&
                (m.recording ||
                    m.broadcastHealth.active ||
                    m.recorder?.source == null))
              QuietPanel(
                padding: const EdgeInsets.symmetric(
                  horizontal: 24,
                  vertical: 48,
                ),
                child: Column(
                  children: [
                    if (m.recording || m.broadcastHealth.active) ...[
                      Icon(
                        m.recording ? Icons.fiber_manual_record : Icons.sensors,
                        size: 38,
                        color: const Color(0xffff505e),
                      ),
                      const SizedBox(height: 12),
                      Text(
                        m.recording ? 'Recording' : 'Live',
                        style: Theme.of(context).textTheme.titleLarge,
                      ),
                      if (m.recording)
                        Text(
                          _duration(m.duration),
                          style: Theme.of(context).textTheme.displayMedium
                              ?.copyWith(
                                fontFeatures: const [
                                  ui.FontFeature.tabularFigures(),
                                ],
                              ),
                        ),
                      if (m.recorder?.source case final source?)
                        Text(
                          windowsSourceLabel(source),
                          textAlign: TextAlign.center,
                        ),
                    ] else ...[
                      Icon(
                        Icons.desktop_windows_rounded,
                        color: Theme.of(context).colorScheme.primary,
                        size: 56,
                      ),
                      const SizedBox(height: 22),
                      Text(
                        'What do you want to record?',
                        textAlign: TextAlign.center,
                        style: Theme.of(context).textTheme.headlineSmall,
                      ),
                      const SizedBox(height: 24),
                      FilledButton.icon(
                        style: FilledButton.styleFrom(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 26,
                            vertical: 20,
                          ),
                        ),
                        onPressed: m.busy ? null : () => run(_chooseSource),
                        icon: const Icon(Icons.add_rounded),
                        label: Text(
                          m.busy ? 'Please wait…' : 'Choose screen or game',
                        ),
                      ),
                    ],
                  ],
                ),
              )
            else
              LayoutBuilder(
                builder: (context, constraints) => SizedBox(
                  height: math.max(
                    constraints.maxWidth * 9 / 16,
                    300 * MediaQuery.textScalerOf(context).scale(1),
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(24),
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
                          if (!Platform.isIOS &&
                              !m.recording &&
                              !m.broadcastHealth.active &&
                              m.recorder?.source != null)
                            Positioned(
                              right: 20,
                              bottom: 18,
                              child: Text(
                                'Source preview',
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
            if (m.recording) _highlightButton(context, m),
            if (m.recording && m.highlightShortcuts != null)
              HighlightHint(m.highlightShortcuts!),
            if (voiceTrial && Platform.isWindows) VoicePanel(m.discordVoice),
            const SizedBox(height: 16),
            if (!Platform.isWindows ||
                m.recorder?.source != null ||
                m.recording ||
                m.broadcastHealth.active)
              QuietPanel(
                padding: const EdgeInsets.all(12),
                child: Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  alignment: WrapAlignment.center,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    FilledButton.icon(
                      onPressed: m.busy
                          ? null
                          : m.recording
                          ? () => run(
                              () =>
                                  m.stopAndNameRecording(_chooseRecordingName),
                            )
                          : m.canRecord
                          ? () => run(_startWithStorage)
                          : null,
                      style: FilledButton.styleFrom(
                        backgroundColor: const Color(0xffcf2439),
                        foregroundColor: Colors.white,
                      ),
                      icon: Icon(
                        m.recording
                            ? Icons.stop_rounded
                            : Icons.radio_button_checked_rounded,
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
                          : () => run(_streamAction),
                      icon: const Icon(Icons.sensors),
                      label: Text(
                        m.streamingBusy
                            ? 'Connecting…'
                            : m.broadcastHealth.active
                            ? 'Stop streaming'
                            : m.broadcastDestinationName == null
                            ? 'Set up streaming'
                            : 'Go live',
                      ),
                    ),
                    if (!m.recording && !m.broadcastHealth.active)
                      OutlinedButton.icon(
                        onPressed:
                            m.recording || m.busy || m.broadcastHealth.active
                            ? null
                            : () => run(_chooseSource),
                        icon: Icon(
                          Platform.isWindows
                              ? Icons.desktop_windows_outlined
                              : Icons.videocam_outlined,
                        ),
                        label: Text(
                          Platform.isWindows
                              ? switch (m.recorder?.source) {
                                  null => 'Choose screen or game',
                                  final source => windowsSourceLabel(source),
                                }
                              : m.recorder?.source?.name ??
                                    'Select video source',
                        ),
                      ),
                    if (!Platform.isWindows &&
                        m.phase == CapturePhase.disconnected)
                      OutlinedButton.icon(
                        onPressed: m.busy
                            ? null
                            : () => run(m.prepareEquipment),
                        icon: const Icon(Icons.refresh),
                        label: const Text('Connect equipment'),
                      ),
                    if (!m.recording && !m.broadcastHealth.active)
                      OutlinedButton.icon(
                        onPressed: m.recording || m.broadcastHealth.active
                            ? null
                            : () => run(_chooseQuality),
                        icon: const Icon(Icons.high_quality_outlined),
                        label: Text('Quality · ${m.recordingQuality}'),
                      ),
                  ],
                ),
              ),
            const SizedBox(height: 18),
            Wrap(
              alignment: WrapAlignment.center,
              spacing: 16,
              runSpacing: 12,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (m.format != null)
                  Text(
                    '${m.format!.label} · ${m.fps == null ? '—' : _frameRate(m.fps!)} FPS',
                  ),
                if (m.availableBytes != null)
                  Text(
                    '${_bytes(m.availableBytes!)} free${m.estimatedCapacitySeconds == null ? '' : ' · about ${(m.estimatedCapacitySeconds! / 60).floor()} minutes'}',
                  ),
                if (m.broadcastDestinationName != null)
                  Text(
                    '${m.broadcastDestinationName} · ${m.broadcastHealth.phase}',
                  ),
                if (m.transfers?.holdReason ==
                    TransferHoldReason.networkCongestion)
                  const Text(
                    'Stream connection is unstable. Sharing is paused.',
                  ),
              ],
            ),
            const SizedBox(height: 16),
            if (m.workspace?.autoShare == true)
              Text(
                'Sharing destination: ${m.sharingDestination}',
                textAlign: TextAlign.center,
              ),
            Text(
              m.sharingStatus,
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyMedium,
            ),
            if (Platform.isWindows && m.recorder?.source != null) ...[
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
            if (Platform.isIOS || m.recorder?.source != null) ...[
              const SizedBox(height: 18),
              const Text(
                'Let everyone in the conversation know when audio is being recorded or shared.',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 12),
              ),
            ],
          ],
        ),
      ),
    ),
  );
  Future<void> _chooseSource({bool manualFormat = false}) async {
    final automaticFormat = _usesIpadLayout && !manualFormat;
    if (m.phase != CapturePhase.ready) {
      await m.reconnect();
      if (Platform.isWindows &&
          mounted &&
          m.phase == CapturePhase.disconnected) {
        final prepare = await showDialog<bool>(
          context: context,
          builder: (dialog) => AlertDialog(
            title: const Text('Set up recording on this PC?'),
            content: const Text(
              'Studio needs OBS to capture your screen or game. Setup downloads OBS and Windows will ask for administrator approval to secure the connection.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialog, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialog, true),
                child: const Text('Set up recording'),
              ),
            ],
          ),
        );
        if (prepare != true || !mounted) return;
        await m.prepareEquipment();
      }
      if (m.phase != CapturePhase.ready ||
          m.recorder?.state.streaming == true ||
          m.error != null) {
        return;
      }
    } else {
      await m.refreshSources();
    }
    if (!mounted) return;
    var refresh = false;
    final selectedSource = await showDialog<CaptureSource>(
      context: context,
      builder: (c) => Platform.isWindows && !_usesIpadLayout
          ? WindowsSourcePicker(
              sources: m.sources,
              onRefresh: () {
                refresh = true;
                Navigator.pop(c);
              },
            )
          : SimpleDialog(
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
    if (refresh && mounted) return _chooseSource(manualFormat: manualFormat);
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
    if (automaticFormat) {
      final preferred = preferredIpadCaptureFormat(source);
      if (preferred == null) {
        throw StateError(
          'This video source has no supported recording mode. Check its connection or choose another source.',
        );
      }
      (format, rate) = preferred;
    } else if (source.formats.isNotEmpty) {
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
    if (Platform.isWindows &&
        !_usesIpadLayout &&
        source.kind == SourceKind.captureCard) {
      await _chooseAudio('game');
    }
  }

  Widget _library() {
    if (_showMoments) return _clipsPage();
    final days = m.galleryDayLabels;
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
              '${r.displayTitle} ${r.sourceName} ${r.creatorName}'
                  .toLowerCase()
                  .contains(query.toLowerCase()),
        )
        .where(
          (r) =>
              creatorFilter == null ||
              (r.creatorId ?? r.creatorName) == creatorFilter,
        )
        .toList();
    // Tagged presents stay in Settings. A Gallery preview would spoil the reveal.
    final sharedDocs = m.sharedFiles
        .where(
          (f) =>
              GiftTag.tryParse(f.metadata['studioGift']) == null &&
              !f.metadata.containsKey('studioClips'),
        )
        .where(
          (f) =>
              query.isEmpty ||
              '${f.metadata['displayName'] ?? p.basename(f.key)} ${f.metadata['originalDisplayName'] ?? ''}'
                  .toLowerCase()
                  .contains(query.toLowerCase()),
        )
        .toList();
    final clipsByDay = <String, List<RemoteFile>>{};
    {
      sharedDocs.removeWhere((file) {
        if (!_usesIpadLayout && importedStart(file) == null) return false;
        if ((file.metadata['mediaCollection'] != null &&
                importedStart(file) == null) ||
            !const {
              '.mp4',
              '.mov',
              '.m4v',
            }.contains(p.extension(file.key).toLowerCase())) {
          return false;
        }
        (clipsByDay[m.dateLabel(importedStart(file) ?? file.createdUtc)] ??= [])
            .add(file);
        return true;
      });
    }
    final localsByDay = <String, List<RecordingRecord>>{};
    final sharedByDay = <String, List<RemoteRecording>>{};
    for (final recording in recordings) {
      (localsByDay[days[recording.id] ?? m.dateLabel(recording.startUtc)] ??=
              [])
          .add(recording);
    }
    for (final recording in shared) {
      (sharedByDay[days[recording.id] ?? m.dateLabel(recording.startUtc)] ??=
              [])
          .add(recording);
    }
    final localIds = {for (final recording in recordings) recording.id};
    final sharedIds = {for (final recording in shared) recording.id};
    final dates = {
      ...localsByDay.keys,
      ...sharedByDay.keys,
      ...clipsByDay.keys,
    }.toList()..sort((a, b) => b.compareTo(a));
    final empty = dates.isEmpty && sharedDocs.isEmpty;
    final selecting = selected.isNotEmpty || selectedClips.isNotEmpty;
    final selectionActions = Wrap(
      alignment: WrapAlignment.center,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 12,
      runSpacing: 4,
      children: [
        FilledButton.icon(
          onPressed: exporting ? null : () => run(_exportSelection),
          icon: Icon(
            _usesIpadLayout
                ? Icons.download_rounded
                : Icons.movie_creation_outlined,
          ),
          label: Text(
            exporting
                ? 'Preparing…'
                : _usesIpadLayout
                ? 'Download ($_selectedVideoCount)'
                : 'Prepare $_selectedVideoCount for editing',
          ),
        ),
        TextButton(
          onPressed: exporting ? null : () => setState(_clearSelection),
          child: const Text('Clear selection'),
        ),
      ],
    );
    return Column(
      children: [
        if (!_ipadGalleryHeader) _galleryTabs(),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
          child: LayoutBuilder(
            builder: (context, constraints) {
              final search = TextField(
                decoration: const InputDecoration(
                  hintText: 'Search your recordings',
                  prefixIcon: Icon(Icons.search),
                ),
                onChanged: (v) => setState(() => query = v),
              );
              final actions = Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (!_usesIpadLayout)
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
                          PopupMenuItem(
                            value: entry.key,
                            child: Text(entry.value),
                          ),
                      ],
                      icon: const Icon(Icons.person_outline),
                    ),
                  IconButton(
                    style: Theme.of(context).brightness == Brightness.dark
                        ? IconButton.styleFrom(
                            minimumSize: const Size.square(48),
                            backgroundColor: Theme.of(
                              context,
                            ).colorScheme.surfaceContainerHigh,
                            foregroundColor: Theme.of(
                              context,
                            ).colorScheme.primary,
                          )
                        : null,
                    tooltip: 'Refresh shared library',
                    onPressed: m.indexing
                        ? null
                        : () => run(m.synchronizeLibrary),
                    icon: const Icon(Icons.refresh_rounded),
                  ),
                  if (!_usesIpadLayout)
                    IconButton(
                      tooltip: 'Share file',
                      onPressed: () => run(_shareFile),
                      icon: const Icon(Icons.upload_file_outlined),
                    ),
                ],
              );
              if (!_usesIpadLayout &&
                  (constraints.maxWidth < 460 ||
                      MediaQuery.textScalerOf(context).scale(14) > 19)) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    search,
                    Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: actions,
                    ),
                  ],
                );
              }
              final inline = _usesIpadLayout && selecting;
              final compact =
                  constraints.maxWidth < 660 ||
                  MediaQuery.textScalerOf(context).scale(14) > 18;
              return ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 56),
                child: Row(
                  children: [
                    Expanded(
                      child: Stack(
                        alignment: Alignment.centerLeft,
                        children: [
                          Visibility(
                            visible: !(inline && compact),
                            maintainState: true,
                            child: search,
                          ),
                          if (inline && compact) selectionActions,
                        ],
                      ),
                    ),
                    if (inline && !compact) ...[
                      const SizedBox(width: 16),
                      selectionActions,
                    ],
                    const SizedBox(width: 12),
                    actions,
                  ],
                ),
              );
            },
          ),
        ),
        if (m.sharedIndexOffline)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 8),
            child: Text(m.sharedLibraryStatus),
          ),
        if (m.indexing && !empty) const _GalleryLoading(refreshing: true),
        if (!_usesIpadLayout && selecting)
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 4, 24, 8),
            child: selectionActions,
          ),
        Expanded(
          child: empty && m.indexing
              ? SafeArea(
                  top: false,
                  child: _scrollableEmpty(
                    const _GalleryLoading(refreshing: false),
                  ),
                )
              : empty
              ? SafeArea(
                  top: false,
                  child: _scrollableEmpty(
                    const EmptyState(
                      icon: Icons.video_library_outlined,
                      title: 'A home for your footage',
                      detail:
                          'Record a session and your saved footage will appear here. Original recordings stay on your device until you choose to delete them.',
                    ),
                  ),
                )
              : GalleryViewport(
                  underNavigation: _usesIpadLayout,
                  slivers: [
                    SliverPadding(
                      padding: const EdgeInsets.fromLTRB(24, 8, 24, 24),
                      sliver: SliverMainAxisGroup(
                        slivers: [
                          if (m.workspace?.storageProviderId == 'telegram' &&
                              m.connections?.telegram?.ready == true &&
                              !m.recording &&
                              !m.broadcastHealth.active)
                            SliverToBoxAdapter(
                              child: TelegramSponsoredSection(
                                account: m.connections!.telegram!,
                                chatId: int.parse(
                                  m.workspace!.storageDestinationId!,
                                ),
                              ),
                            ),
                          for (final date in dates)
                            _galleryDay(
                              date,
                              localsByDay[date] ?? const [],
                              sharedByDay[date] ?? const [],
                              clips: clipsByDay[date] ?? const [],
                              localIds: localIds,
                              sharedIds: sharedIds,
                            ),
                          if (sharedDocs.isNotEmpty)
                            SliverList.list(
                              children: [
                                Padding(
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 20,
                                  ),
                                  child: Semantics(
                                    header: true,
                                    child: Text(
                                      'Shared files',
                                      style: Theme.of(
                                        context,
                                      ).textTheme.headlineSmall,
                                    ),
                                  ),
                                ),
                                for (final file in sharedDocs)
                                  ListTile(
                                    leading: const Icon(
                                      Icons.insert_drive_file_outlined,
                                    ),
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
                            ),
                        ],
                      ),
                    ),
                  ],
                ),
        ),
      ],
    );
  }

  Widget _galleryDay(
    String date,
    List<RecordingRecord> local,
    List<RemoteRecording> shared, {
    required List<RemoteFile> clips,
    required Set<String> localIds,
    required Set<String> sharedIds,
  }) {
    final groups = groupGalleryFiles(clips);
    final dayIds = {for (final r in local) r.id, for (final r in shared) r.id};
    final wholeDay =
        selected.containsAll(dayIds) &&
        clips.every((clip) => selectedClips.containsKey(clip.key));
    final compactDate =
        MediaQuery.sizeOf(context).width < 550 ||
        MediaQuery.textScalerOf(context).scale(1) > 1.3;

    final remote = shared
        .where(
          (r) =>
              !localIds.contains(r.id) ||
              m.database!.segments(r.id).length < r.segments.length,
        )
        .toList();
    return SliverMainAxisGroup(
      slivers: [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.only(top: 16, bottom: 10),
            child: Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 12,
              children: [
                Semantics(
                  header: true,
                  child: Text(
                    switch (DateTime.tryParse(date)) {
                      final day? => galleryDate(day, compact: compactDate),
                      null => date,
                    },
                    style: compactDate
                        ? Theme.of(context).textTheme.titleMedium
                        : Theme.of(context).textTheme.headlineSmall,
                  ),
                ),
                TextButton(
                  onPressed: () => setState(() {
                    if (wholeDay) {
                      selected.removeAll(dayIds);
                      for (final clip in clips) {
                        selectedClips.remove(clip.key);
                      }
                    } else {
                      selected.addAll(dayIds);
                      for (final clip in clips) {
                        selectedClips[clip.key] = clip;
                      }
                    }
                  }),
                  child: Text(wholeDay ? 'Unselect day' : 'Select day'),
                ),
              ],
            ),
          ),
        ),
        _GalleryGrid(
          itemCount: local.length + remote.length + groups.length,
          itemBuilder: (index) {
            if (index < local.length) {
              final recording = local[index];
              return _localRecordingCard(
                recording,
                sharedIds.contains(recording.id),
              );
            }
            if (index < local.length + remote.length) {
              return _remoteRecordingCard(remote[index - local.length]);
            }
            final group = groups[index - local.length - remote.length];
            final clip = group.first;
            final isReplay = importedStart(clip) != null;
            final creator =
                clip.metadata['creatorName'] as String? ?? 'Shared video';
            return _GalleryCard(
              key: ValueKey('clip-${clip.key}'),
              title: isReplay
                  ? '$creator’s replay'
                  : p.basenameWithoutExtension(
                      clip.metadata['displayName'] as String? ?? clip.key,
                    ),
              creatorName: creator,
              creatorTint: _galleryColor(
                clip.metadata['creatorId'] as String? ?? creator,
              ),
              time: _galleryTime(importedStart(clip) ?? clip.createdUtc),
              fileDescription: _bytes(
                group.fold<int>(0, (total, f) => total + f.bytes),
              ),
              status: isReplay
                  ? (replayMatched(clip) ? 'Audio synced' : 'Estimated time')
                  : 'Shared footage',
              remote: true,
              loadLocalThumbnail: () => m.sharedThumbnail(clip),
              localThumbnailKey: (
                clip,
                m.sharedPreviewRevision(clip),
                m.recording || m.broadcastHealth.active,
              ),
              previewFile: clip,
              selected: selectedClips.containsKey(clip.key),
              onSelected: (value) => setState(() {
                for (final part in group) {
                  if (value) {
                    selectedClips[part.key] = part;
                  } else {
                    selectedClips.remove(part.key);
                  }
                }
              }),
              actionLabel: isReplay ? 'Play replay' : 'Download video',
              actionIcon: isReplay
                  ? Icons.play_circle_outline
                  : Icons.download_outlined,
              onActivate: () => run(
                () => isReplay ? _playReplay(group) : _downloadSharedFile(clip),
              ),
            );
          },
        ),
      ],
    );
  }

  String _galleryTime(DateTime value) {
    final location =
        tz.timeZoneDatabase.locations[m.workspace?.timeZone] ?? tz.UTC;
    final local = tz.TZDateTime.from(value, location);
    return TimeOfDay.fromDateTime(local).format(context);
  }

  void _selectGalleryRecording(String id, bool value) => setState(() {
    if (value) {
      selected.add(id);
    } else {
      selected.remove(id);
    }
  });

  Widget _localRecordingCard(RecordingRecord recording, bool shared) {
    final segments = m.database!.segments(recording.id);
    final bytes = segments.fold<int>(
      0,
      (sum, segment) => sum + segment.sizeBytes,
    );
    final parts = _inspectGalleryParts(
      segments,
      expectedCount:
          recording.expectedSegmentCount ??
          (shared
              ? _sharedRecording(recording.id)?.expectedSegmentCount
              : null),
    );
    final status = m.localCopyRemoved(recording.id)
        ? 'Not on this device'
        : parts.problem ?? recording.status;
    return _GalleryCard(
      key: ValueKey('library-local-${recording.id}'),
      title: recording.displayTitle,
      creatorName: recording.creatorName,
      creatorTint: _galleryColor(recording.creatorId ?? recording.creatorName),
      time: _galleryTime(recording.startUtc),
      duration: segments.isEmpty
          ? null
          : _duration(Duration(microseconds: segments.last.endOffsetUs)),
      fileDescription:
          '${recording.width} × ${recording.height} · ${_frameRate(recording.fps)} FPS'
          '${segments.isEmpty ? '' : ' · ${_bytes(bytes)}'}',
      status: status,
      ready:
          parts.problem == null &&
          recording.captureComplete &&
          recording.status == 'completed',
      shared: shared,
      previewFile: shared
          ? _sharedRecording(recording.id)?.segments.firstOrNull?.remoteFile
          : null,
      loadLocalThumbnail: () async {
        final local = await m.thumbnailFor(recording);
        final first = _sharedRecording(
          recording.id,
        )?.segments.firstOrNull?.remoteFile;
        if (local != null || first == null) return local;
        return m.remoteThumbnail(first);
      },
      localThumbnailKey: (
        recording.id,
        segments.firstOrNull?.sha256,
        segments.length,
        parts.saved,
        m.recording || m.broadcastHealth.active,
      ),
      selected: selected.contains(recording.id),
      onSelected: (value) => _selectGalleryRecording(recording.id, value),
      actionLabel: 'Recording details',
      actionIcon: Icons.more_horiz,
      onActivate: () => _details(recording),
      onPlay: parts.problem == null
          ? () => run(() => _play(recording))
          : switch (_sharedRecording(recording.id)) {
              final remote? when _canWatch(remote) => () => run(
                () => _watchRecording(remote),
              ),
              _ => null,
            },
    );
  }

  Widget _remoteRecordingCard(RemoteRecording recording) => _GalleryCard(
    key: ValueKey('library-shared-${recording.id}'),
    title: recording.displayTitle,
    previewFile: recording.segments.firstOrNull?.remoteFile,
    localThumbnailKey: (
      m.sharedIndexObservedUtc,
      m.recording || m.broadcastHealth.active,
      _playedCovers[_coverKey(
        recording.segments.firstOrNull?.remoteFile.sha256,
      )],
    ),
    loadLocalThumbnail: recording.segments.isEmpty
        ? null
        : () async =>
              _playedCovers[_coverKey(
                recording.segments.first.remoteFile.sha256,
              )] ??
              await m.remoteThumbnail(recording.segments.first.remoteFile),
    creatorName: recording.creatorName,
    creatorTint: _galleryColor(recording.creatorId ?? recording.creatorName),
    time: _galleryTime(recording.startUtc),
    duration: recording.duration > Duration.zero
        ? _duration(recording.duration)
        : null,
    fileDescription: _bytes(recording.sizeBytes),
    status: recording.hasGaps
        ? recording.missingSegmentSequences.isEmpty
              ? 'Shared footage has a gap'
              : _missingGalleryParts([
                  for (final sequence in recording.missingSegmentSequences.take(
                    3,
                  ))
                    sequence + 1,
                ], count: recording.missingSegmentSequences.length)
        : recording.isComplete
        ? 'Shared footage'
        : 'Sharing incomplete',
    remote: true,
    selected: selected.contains(recording.id),
    onSelected: (value) => _selectGalleryRecording(recording.id, value),
    actionLabel: recording.hasGaps
        ? 'Waiting for missing parts'
        : _canWatch(recording)
        ? 'Watch now'
        : 'Download missing footage',
    actionIcon: _canWatch(recording)
        ? Icons.play_arrow
        : Icons.download_outlined,
    onActivate: recording.hasGaps
        ? null
        : _canWatch(recording)
        ? () => run(() => _watchRecording(recording))
        : () => run(() => m.downloadRecording(recording)),
  );

  bool _canWatch(RemoteRecording recording) =>
      m.workspace?.storageProviderId == 'telegram' &&
      recording.isComplete &&
      !recording.hasGaps;

  Future<List<Map<String, Object?>>> Function(bool)? _voiceLoader(
    DateTime? start,
    Duration duration, {
    Span? clip,
  }) {
    final workspace = m.workspace?.id;
    if (start == null || workspace == null || duration <= Duration.zero) {
      return null;
    }
    final begin = start.microsecondsSinceEpoch;
    final whole = Span(begin, begin + duration.inMicroseconds);
    final range = clip == null ? whole : whole.intersect(clip);
    if (range == null) return null;
    Map<String, Object?> gap(int length) => {
      'path': null,
      'offsetUs': 0,
      'durationUs': length,
    };
    return (preview) async {
      if (m.workspace?.id != workspace) return [];
      final rows = await m.voicesForMoments(
        [range],
        previewOnly: preview,
        includeRemote: true,
        playback: true,
      );
      if (rows.isEmpty || m.workspace?.id != workspace) return [];
      return [
        if (range.start > begin) gap(range.start - begin),
        ...rows,
        if (range.end < whole.end) gap(whole.end - range.end),
      ];
    };
  }

  Widget _voiceProgress() {
    final queue = m.transfers;
    return StreamBuilder<List<TransferJob>>(
      stream: queue?.changes,
      builder: (context, snapshot) {
        final id = queue?.playbackDownload;
        final job = id == null ? null : queue?.database.get(id);
        final total = job?.totalBytes ?? 0;
        final eta = job?.estimatedRemaining;
        final remaining = eta == null
            ? ''
            : ' · About ${(eta.inMilliseconds / 1000).ceil()}s left';
        final label = switch (job?.status) {
          TransferStatus.waiting => 'Voices queued…',
          TransferStatus.paused => 'Voices paused in Transfers',
          TransferStatus.waitingForNetwork => 'Waiting for network…',
          TransferStatus.waitingForProvider => 'Waiting for Telegram…',
          TransferStatus.verifying => 'Checking voices…',
          TransferStatus.downloading when total > 0 =>
            'Loading voices · ${(job!.transferredBytes * 100 ~/ total).clamp(0, 100)}%$remaining',
          _ => 'Loading voices…',
        };
        return Text(label, style: Theme.of(context).textTheme.bodySmall);
      },
    );
  }

  Future<void> _watchRecording(RemoteRecording recording, {Span? clip}) =>
      _watch(
        recording.displayTitle,
        [for (final segment in recording.segments) segment.remoteFile],
        [
          for (final segment in recording.segments)
            Duration(microseconds: segment.endOffsetUs - segment.startOffsetUs),
        ],
        start: recording.startUtc,
        clip: clip,
      );

  Future<void> _watch(
    String title,
    List<RemoteFile> files,
    List<Duration> times, {
    DateTime? start,
    Span? clip,
  }) async {
    if (_galleryPlayerOpen) return;
    if (m.recording || m.broadcastHealth.active) {
      throw StateError('Finish recording or streaming first.');
    }
    _galleryPlayerOpen = true;
    try {
      final frames = m.previewFrames;
      final server = await m.openPlayback(files);
      try {
        if (!mounted) return;
        Widget? preview(int index) {
          final bytes = telegramVideoThumbnail(files[index]);
          return bytes == null
              ? null
              : Image.memory(
                  bytes,
                  fit: BoxFit.contain,
                  errorBuilder: (_, _, _) => const SizedBox.shrink(),
                );
        }

        await Navigator.push<void>(
          context,
          MaterialPageRoute<void>(
            builder: (_) => PlaybackPage(
              title: title,
              voiceProgress: _voiceProgress(),
              voices: _voiceLoader(
                start,
                times.fold(Duration.zero, (a, b) => a + b),
                clip: clip,
              ),
              from: clip?.utc.difference(start!),
              until: clip == null
                  ? null
                  : Duration(
                      microseconds: clip.end - start!.microsecondsSinceEpoch,
                    ),
              autoPlay: true,
              saveCover:
                  telegramVideoThumbnail(files.first) != null ||
                      _playedCovers.containsKey(_coverKey(files.first.sha256))
                  ? null
                  : (png) async {
                      final path = await m.remoteThumbnail(
                        files.first,
                        playedFrame: png,
                      );
                      if (mounted && path != null) {
                        setState(() {
                          if (_playedCovers.length >= 64) {
                            _playedCovers.remove(_playedCovers.keys.first);
                          }
                          _playedCovers[_coverKey(files.first.sha256)] = path;
                        });
                      }
                    },
              cover: preview(0),
              previewForPart: preview,
              requestScrubImage: m.scrubPlayer?.request,
              prefetchScrubImages: m.scrubPlayer?.prefetch,
              cachedScrubImage: (i, at) => frames.lookup(files[i].sha256, at),
              rememberScrubImage: Platform.isIOS
                  ? (i, at, bytes) =>
                        frames.remember(files[i].sha256, at, bytes)
                  : null,
              onSeekTarget: server.seek,
              parts: [
                for (var i = 0; i < files.length; i++)
                  PlaybackPart(server.url(i), times[i]),
              ],
            ),
          ),
        );
      } finally {
        await server.close();
      }
    } finally {
      m.closeScrubPlayer();
      _galleryPlayerOpen = false;
    }
  }

  RemoteRecording? _sharedRecording(String id) =>
      m.remoteRecordings.where((recording) => recording.id == id).firstOrNull;

  Future<void> _details(RecordingRecord r) async {
    if (_galleryDetailsOpen || _galleryPlayerOpen) return;
    final segments = m.database!.segments(r.id);
    final shared = _sharedRecording(r.id);
    final local = _inspectGalleryParts(
      segments,
      expectedCount: r.expectedSegmentCount ?? shared?.expectedSegmentCount,
    );
    _galleryDetailsOpen = true;
    await showModalBottomSheet<void>(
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
                  r.displayTitle,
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
                  '${local.saved} of ${local.expected} parts saved on this device',
                ),
                if (local.problem case final problem?) Text(problem),
                if (voiceTrial &&
                    r.deviceId == m.identity?.deviceId &&
                    m.workspace != null &&
                    m.sharingConfigured(m.workspace!))
                  TextButton.icon(
                    icon: const Icon(Icons.spatial_audio_off),
                    label: const Text('Share Discord voices'),
                    onPressed: () => run(() async {
                      await m.shareRecordingVoice(
                        r.id,
                        confirm: (warning) async {
                          if (!c.mounted) return false;
                          return await showDialog<bool>(
                                context: c,
                                builder: (dialog) => AlertDialog(
                                  title: const Text('Share Discord voices?'),
                                  content: Text(warning),
                                  actions: [
                                    TextButton(
                                      onPressed: () =>
                                          Navigator.pop(dialog, false),
                                      child: const Text('Cancel'),
                                    ),
                                    FilledButton(
                                      onPressed: () =>
                                          Navigator.pop(dialog, true),
                                      child: const Text('Share voices'),
                                    ),
                                  ],
                                ),
                              ) ??
                              false;
                        },
                      );
                    }),
                  ),
                if (local.problem == null && !r.captureComplete)
                  const Text(
                    'Only the saved portion of this recording is available.',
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
                if (local.problem == null)
                  FilledButton.icon(
                    onPressed: m.recording || m.broadcastHealth.active
                        ? null
                        : () => run(() => _play(r)),
                    icon: const Icon(Icons.play_arrow),
                    label: Text(
                      r.captureComplete
                          ? 'Play recording'
                          : 'Play saved footage',
                    ),
                  ),
                if (local.problem != null &&
                    shared != null &&
                    _canWatch(shared))
                  FilledButton.icon(
                    icon: const Icon(Icons.play_arrow),
                    label: const Text('Watch now'),
                    onPressed: () {
                      Navigator.pop(c);
                      run(() => _watchRecording(shared));
                    },
                  ),
                if (local.problem != null && shared?.isComplete == true)
                  FilledButton.icon(
                    icon: const Icon(Icons.download),
                    label: const Text('Download footage'),
                    onPressed: () => run(() async {
                      await m.downloadRecording(shared!);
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
                      await _exportVideos({r.id}, const []);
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
    ).whenComplete(() => _galleryDetailsOpen = false);
  }

  Future<void> _play(RecordingRecord recording, {Span? clip}) async {
    if (_galleryPlayerOpen) return;
    if (m.recording || m.broadcastHealth.active) {
      throw StateError(
        'Finish recording and streaming before playing saved footage.',
      );
    }
    final current = m.database!.recording(recording.id);
    if (current == null) {
      throw StateError('This recording is no longer in the Gallery.');
    }
    final frames = m.previewFrames;
    final segments = m.database!.segments(current.id);
    final local = _inspectGalleryParts(
      segments,
      expectedCount:
          current.expectedSegmentCount ??
          _sharedRecording(current.id)?.expectedSegmentCount,
    );
    if (local.problem case final problem?) throw StateError(problem);
    _galleryPlayerOpen = true;
    try {
      await Navigator.push<void>(
        context,
        MaterialPageRoute<void>(
          builder: (_) => PlaybackPage(
            title: current.displayTitle,
            voiceProgress: _voiceProgress(),
            voices: _voiceLoader(
              current.startUtc,
              Duration(microseconds: segments.last.endOffsetUs),
              clip: clip,
            ),
            from: clip?.utc.difference(current.startUtc),
            until: clip == null
                ? null
                : Duration(
                    microseconds:
                        clip.end - current.startUtc.microsecondsSinceEpoch,
                  ),
            autoPlay: true,
            cover: GalleryThumbnail(
              fallback: const SizedBox.shrink(),
              load: () => m.thumbnailFor(current),
            ),
            cachedScrubImage: (i, at) => frames.lookup(segments[i].sha256, at),
            rememberScrubImage: Platform.isIOS
                ? (i, at, bytes) =>
                      frames.remember(segments[i].sha256, at, bytes)
                : null,
            requestScrubImage: Platform.isIOS || Platform.isWindows
                ? (i, at) async {
                    final segment = segments[i];
                    if (frames.lookup(segment.sha256, at) != null ||
                        m.recording ||
                        m.broadcastHealth.active) {
                      return;
                    }
                    if (Platform.isWindows) {
                      final bytes = await m.windowsFrame(
                        segment,
                        at,
                        () =>
                            mounted &&
                            !m.recording &&
                            identical(m.previewFrames, frames),
                      );
                      if (bytes != null) {
                        frames.remember(segment.sha256, at, bytes);
                      }
                      return;
                    }
                    final path = await AppleRecordingEngine.thumbnail(
                      segment.path,
                      position: Duration(seconds: at.inSeconds),
                      maxWidth: 192,
                      maxTimeErrorSeconds: 2,
                    );
                    if (path == null ||
                        !mounted ||
                        !identical(m.previewFrames, frames)) {
                      return;
                    }
                    final image = File(path);
                    if (await image.length() <= 256 * 1024) {
                      frames.remember(
                        segment.sha256,
                        at,
                        await image.readAsBytes(),
                      );
                    }
                  }
                : null,
            scrubImage: Platform.isIOS
                ? (index, position) => AppleRecordingEngine.thumbnail(
                    segments[index].path,
                    position: position,
                  )
                : null,
            prepare: (isCurrent) => _verifyGalleryPlayback(segments, isCurrent),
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
    } finally {
      m.closeVoiceStreams();
      _galleryPlayerOpen = false;
    }
  }

  Future<void> _offerEditingFiles(
    String folder, {
    _VideoExport mode = _VideoExport.advanced,
  }) async {
    if (!mounted) return;
    final choice = await showDialog<String>(
      context: context,
      builder: (dialog) => SimpleDialog(
        title: const Text('Ready to edit'),
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(24, 8, 24, 12),
            child: Text(switch (mode) {
              _VideoExport.capCut =>
                'In CapCut, start each layer together and check the timing. Black fills gaps in a player’s footage. Share the folder to get Voices if available.',
              _VideoExport.advanced =>
                'Start videos from the same session together. Black at the start means someone joined later.',
              _ =>
                'Each video plays on its own with game audio. Save to Photos or share the folder.',
            }),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(dialog, 'photos'),
            child: const ListTile(
              leading: Icon(Icons.photo_library_outlined),
              title: Text('Save videos to Photos'),
              subtitle: Text(
                'Videos only. Separate audio stays in the folder.',
              ),
            ),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(dialog, 'folder'),
            child: ListTile(
              leading: const Icon(Icons.ios_share),
              title: const Text('Share editing folder'),
              subtitle: mode == _VideoExport.separate
                  ? null
                  : const Text(
                      'Includes separate audio tracks when available.',
                    ),
            ),
          ),
          SimpleDialogOption(
            onPressed: () => Navigator.pop(dialog),
            child: const Text('Done'),
          ),
        ],
      ),
    );
    if (!mounted || choice == null) return;
    if (choice == 'folder') return m.shareSavedPart(folder);
    final messenger = ScaffoldMessenger.of(context);
    messenger.showSnackBar(const SnackBar(content: Text('Saving to Photos…')));
    final int count;
    try {
      count = await AppleRecordingEngine.saveEditingVideos(folder);
    } on PlatformException catch (error) {
      if (mounted) {
        messenger.clearSnackBars();
        messenger.showSnackBar(
          SnackBar(content: Text(error.message ?? 'Couldn’t save to Photos.')),
        );
      }
      return;
    }
    if (mounted) {
      messenger.clearSnackBars();
      messenger.showSnackBar(
        SnackBar(
          content: Text(
            count == 1
                ? 'Video saved to Photos.'
                : '$count videos saved to Photos.',
          ),
        ),
      );
    }
  }

  Future<void> _exportSelection() =>
      _exportVideos({...selected}, selectedClips.values.toList());

  Future<void> _exportVideos(
    Set<String> recordingIds,
    List<RemoteFile> clips,
  ) async {
    if (exporting) return;
    final workspace = m.workspace?.id;
    final replays = {
      for (final file in clips)
        if (importedStart(file) != null) file.key,
    };
    final hasTimedVideo = recordingIds.isNotEmpty || replays.isNotEmpty;
    final mode = hasTimedVideo
        ? await _chooseVideoExport(
            hasReplays: replays.isNotEmpty,
            hasOtherFiles: replays.length < clips.length,
            advanced: recordingIds.isNotEmpty && replays.isEmpty,
          )
        : _VideoExport.originals;
    if (!mounted || workspace != m.workspace?.id || mode == null || exporting) {
      return;
    }

    // Files without capture times cannot be placed on a shared timeline.
    // Preserve their original download, including in mixed day selections.
    final originals = clips
        .where(
          (file) =>
              mode == _VideoExport.originals || !replays.contains(file.key),
        )
        .toList();
    if (originals.isNotEmpty) {
      setState(() => exporting = true);
      try {
        for (final file in originals) {
          await m.downloadSharedFile(file);
          if (!mounted || workspace != m.workspace?.id) return;
          setState(() => selectedClips.remove(file.key));
        }
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              originals.length == 1
                  ? 'Original saved locally.'
                  : '${originals.length} originals saved locally.',
            ),
          ),
        );
      } finally {
        if (mounted) setState(() => exporting = false);
      }
    }
    if (mode != _VideoExport.advanced) {
      if (mode == _VideoExport.originals && recordingIds.isEmpty) return;
      await _prepareMoments(
        [],
        recordingIds: recordingIds,
        replayKeys: mode == _VideoExport.originals ? <String>{} : replays,
        separate: mode != _VideoExport.capCut,
      );
      return;
    }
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
        final label = m.editingFolderLabel(recordingIds);
        destination = p.join(parent!, label);
        var suffix = 2;
        while (await FileSystemEntity.type(destination, followLinks: false) !=
            FileSystemEntityType.notFound) {
          destination = p.join(parent, '$label ($suffix)');
          suffix++;
        }
      }
      final folder = await m.prepareSelectionForEditing(
        recordingIds,
        destination,
      );
      if (Platform.isIOS) {
        await _offerEditingFiles(folder);
        return;
      }
      if (mounted) await _desktopHandoff(folder);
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
    if (Platform.isIOS) return _offerEditingFiles(output);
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

  bool _queueExpanded = false;
  Widget _transfers() {
    final destinations = {for (final w in m.workspaces) w.id: w};
    final active = <TransferJob>[],
        queued = <TransferJob>[],
        attention = <TransferJob>[];
    // TransferDatabase.list uses the worker's creation-time and ID order.
    for (final job in m.jobs) {
      switch (job.status) {
        case TransferStatus.cancelled:
          continue;
        case TransferStatus.completed:
          if (job.direction == TransferDirection.download &&
              m.database?.readSetting(m.importErrorMarker(job.id)) != null) {
            attention.add(job);
          }
        case TransferStatus.failed:
        case TransferStatus.paused:
          attention.add(job);
        case TransferStatus.uploading:
        case TransferStatus.downloading:
        case TransferStatus.preparing:
        case TransferStatus.verifying:
          active.add(job);
        default:
          queued.add(job);
      }
    }
    final now = DateTime.now().toUtc();
    final ready = queued
        .where(
          (j) =>
              j.nextAttemptUtc?.isAfter(now) != true &&
              (j.status != TransferStatus.waitingForProvider ||
                  j.nextAttemptUtc != null),
        )
        .toList();
    final eligible = ready.toSet();
    final deferred = queued.where((j) => !eligible.contains(j)).toList();
    final telegram = destinations.values.any(
      (d) => d.storageProviderId == 'telegram',
    );
    final collapsed = telegram && !_queueExpanded && ready.length > 1;
    final visible = [
      ...active,
      ...ready.take(collapsed ? 1 : ready.length),
      ...deferred,
      ...attention,
    ];
    final hold = switch (m.transfers?.holdReason) {
      TransferHoldReason.userPaused => m.captureHoldLabel ?? 'Transfers paused',
      TransferHoldReason.noNetwork => 'Waiting for internet',
      TransferHoldReason.streamPriority ||
      TransferHoldReason.networkCongestion => 'Waiting for a better connection',
      TransferHoldReason.appInactive => 'Keep Studio open to continue',
      null => null,
    };
    return visible.isEmpty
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
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 112),
            itemCount: visible.length + 1,
            separatorBuilder: (_, index) => const Divider(),
            itemBuilder: (context, index) {
              if (index == 0) {
                if (telegram) {
                  return Wrap(
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        hold ??
                            '${active.length} active · ${queued.length} waiting${attention.isEmpty ? '' : ' · ${attention.length} need attention'}',
                      ),
                      if (ready.length > 1)
                        TextButton.icon(
                          onPressed: () =>
                              setState(() => _queueExpanded = !_queueExpanded),
                          icon: Icon(
                            collapsed ? Icons.expand_more : Icons.expand_less,
                          ),
                          label: Text(
                            collapsed
                                ? 'Show queue (${ready.length})'
                                : 'Collapse queue',
                          ),
                        ),
                    ],
                  );
                }
                return const Text(
                  'Completed means your workspace folder accepted the file. If you use cloud sync, check Files or your cloud app for any remaining sync.',
                );
              }
              final j = visible[index - 1];
              final destination = destinations[j.providerId];
              final metadata = j.remoteFile?.metadata ?? j.metadata;
              final recording = metadata['recording'];
              final segment = metadata['segment'];
              final name = recording is Map
                  ? recording['creatorName']
                  : metadata['creatorName'];
              final label = recording is Map
                  ? recording['title']
                  : metadata['displayName'];
              final part = segment is Map ? segment['sequence'] : null;
              final kind = metadata['kind'] == 'recordingManifest'
                  ? 'Recording details'
                  : metadata['studioClips'] != null && segment == null
                  ? 'Highlights'
                  : label is String && label.trim().isNotEmpty
                  ? label
                  : recording is Map
                  ? 'Video'
                  : p.basename(j.localPath);
              final title = [
                if (name is String && name.isNotEmpty) name,
                kind,
                if (part is int) 'Part ${part + 1}',
              ].join(' · ');
              final rank = index - active.length;
              final status = j.status == TransferStatus.waiting && rank > 0
                  ? (rank == 1 ? 'Up next' : 'Queue $rank')
                  : _transferLabel(j.status);
              return Padding(
                key: ValueKey(j.id),
                padding: const EdgeInsets.symmetric(vertical: 3),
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
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                title,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              if (telegram)
                                Text(
                                  '${destination?.name ?? 'Studio'} · $status',
                                  style: Theme.of(context).textTheme.bodySmall,
                                )
                              else ...[
                                Text(status),
                                Text(
                                  '${destination?.name ?? 'Workspace'} · ${j.direction == TransferDirection.upload ? 'Sharing' : 'Downloading'}',
                                ),
                              ],
                            ],
                          ),
                        ),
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
                    if (index <= active.length)
                      StreamBuilder<List<TransferJob>>(
                        stream: m.transfers?.changes,
                        builder: (_, snapshot) => TransferProgressDetails(
                          compact: telegram,
                          job:
                              snapshot.data
                                  ?.where((item) => item.id == j.id)
                                  .firstOrNull ??
                              j,
                          progressAge: () =>
                              m.transfers?.timeSinceLastMeasuredProgress(j.id),
                        ),
                      )
                    else if (!telegram || j.nextAttemptUtc != null)
                      TransferProgressDetails(
                        job: j,
                        compact: telegram,
                        progressAge: () => null,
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
  }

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

  _SettingsPage? _section;

  Widget _settings() {
    final section = _section;
    final theme = Theme.of(context);
    final motion = !MediaQuery.disableAnimationsOf(context);
    final showGiftRow =
        Platform.isIOS &&
        m.workspace?.storageProviderId == 'telegram' &&
        m.connections?.telegram?.ready == true;
    final ready = showGiftRow ? m.preparedGift : null;
    final available = showGiftRow ? m.availableGift : null;
    final canOpen = m.giftIdle && !m.giftWorking;
    Widget group(List<Widget> entries) => Material(
      color: theme.colorScheme.surfaceContainerLow,
      borderRadius: BorderRadius.circular(22),
      clipBehavior: Clip.antiAlias,
      child: Column(
        children: [
          for (final (i, entry) in entries.indexed) ...[
            if (i > 0)
              Divider(
                height: 1,
                indent: 72,
                color: theme.dividerColor.withValues(alpha: .13),
              ),
            entry,
          ],
        ],
      ),
    );
    Widget item(
      IconData icon,
      Color color,
      _SettingsPage? target, {
      String? value,
      String? name,
      VoidCallback? action,
      bool enabled = true,
    }) => ListTile(
      enabled: enabled,
      contentPadding: const EdgeInsets.symmetric(horizontal: 18, vertical: 7),
      leading: DecoratedBox(
        decoration: BoxDecoration(
          color: color,
          borderRadius: BorderRadius.circular(11),
        ),
        child: Padding(
          padding: const EdgeInsets.all(8),
          child: Icon(icon, size: 21, color: Colors.white),
        ),
      ),
      title: Text(name ?? target!.title, style: theme.textTheme.titleMedium),
      subtitle: value == null
          ? null
          : Text(value, maxLines: 2, overflow: TextOverflow.ellipsis),
      trailing: const Icon(Icons.chevron_right_rounded),
      onTap: action ?? () => setState(() => _section = target),
    );
    final linked = m.connections?.telegram?.ready == true;
    final children = section == null
        ? <Widget>[
            group([
              item(
                Icons.send_rounded,
                const Color(0xff2089d4),
                null,
                name: 'Telegram',
                value: linked ? 'Connected' : 'Sign in to share recordings',
                action: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) =>
                        ConnectionsPage(model: m, sharingOnly: true),
                  ),
                ),
              ),
              if (voiceTrial)
                item(
                  Icons.headset_mic_rounded,
                  const Color(0xff5965de),
                  _SettingsPage.discord,
                  value: m.discordVoice.connected
                      ? 'Connected'
                      : 'Optional call audio',
                ),
              item(
                Icons.sensors_rounded,
                const Color(0xffd54360),
                _SettingsPage.stream,
              ),
            ]),
            group([
              item(
                Icons.auto_stories_rounded,
                const Color(0xff086edc),
                null,
                name: 'Preview onboarding',
                action: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    fullscreenDialog: true,
                    builder: (_) => OnboardingPage(model: m, preview: true),
                  ),
                ),
              ),
              if (available != null &&
                  available.file.sha256 != ready?.file.sha256)
                item(
                  Icons.download_rounded,
                  const Color(0xff23876a),
                  null,
                  name: m.giftWorking
                      ? 'Preparing present…'
                      : 'Prepare Christmas present',
                  value:
                      'Download ${_bytes(available.file.bytes)} for 6 am on 25 December ${available.tag.year}.',
                  action: () => run(() => m.prepareGift(available)),
                  enabled: canOpen,
                ),
              if (ready != null)
                item(
                  Icons.card_giftcard_rounded,
                  const Color(0xffdb3456),
                  null,
                  name: m.giftWorking
                      ? 'Opening present…'
                      : m.giftOpened
                      ? 'Relive Christmas morning'
                      : 'Preview Christmas morning',
                  value: m.giftOpened
                      ? null
                      : 'Previewing keeps your present wrapped.',
                  action: () =>
                      run(() => m.showGift(preview: true, present: _present)),
                  enabled: canOpen,
                ),
            ]),
            group([
              item(
                Icons.videocam_rounded,
                const Color(0xff268663),
                _SettingsPage.recording,
              ),
              item(
                Icons.cloud_upload_rounded,
                const Color(0xff357bd8),
                _SettingsPage.sharing,
              ),
              item(
                Icons.storage_rounded,
                const Color(0xff697585),
                _SettingsPage.storage,
                value: m.availableBytes == null
                    ? null
                    : '${_bytes(m.availableBytes!)} free',
              ),
            ]),
            group([
              item(
                Icons.palette_rounded,
                const Color(0xff9461ce),
                _SettingsPage.appearance,
              ),
              item(
                Icons.people_alt_rounded,
                const Color(0xff347ead),
                _SettingsPage.workspace,
                value: m.workspace?.name,
              ),
            ]),
            group([
              item(
                Icons.schedule_rounded,
                const Color(0xff627390),
                _SettingsPage.sync,
              ),
              item(
                Icons.help_outline_rounded,
                const Color(0xff737983),
                _SettingsPage.support,
              ),
            ]),
          ]
        : <Widget>[
            Row(
              children: [
                IconButton(
                  tooltip: 'Back to settings',
                  icon: const Icon(Icons.arrow_back_ios_new_rounded),
                  onPressed: () => setState(() => _section = null),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    section.title,
                    style: theme.textTheme.headlineSmall,
                  ),
                ),
              ],
            ),
            Material(
              color: theme.colorScheme.surfaceContainerLow,
              borderRadius: BorderRadius.circular(22),
              child: Padding(
                padding: const EdgeInsets.all(20),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: _settingsControls(section),
                ),
              ),
            ),
          ];
    return Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720),
        child: AnimatedSwitcher(
          duration: Duration(milliseconds: motion ? 220 : 0),
          switchInCurve: Curves.easeOutCubic,
          transitionBuilder: (child, animation) => FadeTransition(
            opacity: animation,
            child: SlideTransition(
              position: Tween<Offset>(
                begin: const Offset(.035, 0),
                end: Offset.zero,
              ).animate(animation),
              child: child,
            ),
          ),
          child: KeyedSubtree(
            key: ValueKey(section),
            child: ListView.separated(
              key: const ValueKey('workspace-settings'),
              padding: const EdgeInsets.fromLTRB(18, 14, 18, 120),
              itemCount: children.length,
              separatorBuilder: (_, _) => const SizedBox(height: 22),
              itemBuilder: (_, i) => children[i],
            ),
          ),
        ),
      ),
    );
  }

  List<Widget> _settingsControls(_SettingsPage section) => switch (section) {
    _SettingsPage.discord => [
      VoicePanel(m.discordVoice, settings: true, standalone: true),
    ],
    _SettingsPage.storage => [_storageSettings()],
    _SettingsPage.appearance => <Widget>[
      DropdownButtonFormField<ThemeMode>(
        isExpanded: true,
        initialValue: widget.appearance,
        decoration: const InputDecoration(labelText: 'Appearance'),
        items: [
          for (final v in ThemeMode.values)
            DropdownMenuItem(
              value: v,
              child: Text(switch (v) {
                ThemeMode.system => 'System',
                ThemeMode.light => 'Light',
                ThemeMode.dark => 'Dark',
              }),
            ),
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
    ],
    _SettingsPage.workspace => <Widget>[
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
      Align(
        alignment: Alignment.centerLeft,
        child: TextButton.icon(
          onPressed: m.recording ? null : () => run(_newWorkspace),
          icon: const Icon(Icons.add),
          label: const Text('Create workspace'),
        ),
      ),
    ],
    _SettingsPage.sharing => <Widget>[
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
      SwitchListTile(
        contentPadding: EdgeInsets.zero,
        title: const Text('Automatically share completed footage'),
        subtitle: const Text('Keep the original on this device.'),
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
      SwitchListTile.adaptive(
        contentPadding: EdgeInsets.zero,
        title: const Text('Wait until I stop recording'),
        subtitle: const Text(
          'Pause transfers while you play. Keep Studio open afterwards to finish sharing.',
        ),
        value: m.waitUntilStopped,
        onChanged: m.setWaitUntilStopped,
      ),
      DropdownButtonFormField<int>(
        isExpanded: true,
        initialValue:
            m.database?.readSetting('uploadBytesPerSecond') as int? ?? 0,
        decoration: const InputDecoration(
          labelText: 'Transfer speed',
          helperText: 'Applies to new uploads. Retries may be faster.',
          helperMaxLines: 2,
        ),
        items: const [
          DropdownMenuItem(
            value: 0,
            child: Text(
              'Automatic · up to 4 Mbps for uploads',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          DropdownMenuItem(value: 250000, child: Text('Gaming · 2 Mbps')),
          DropdownMenuItem(value: 500000, child: Text('4 Mbps')),
          DropdownMenuItem(value: 750000, child: Text('Shared Wi-Fi · 6 Mbps')),
          DropdownMenuItem(value: 1250000, child: Text('10 Mbps')),
          DropdownMenuItem(value: 2000000, child: Text('Fast · 16 Mbps')),
          DropdownMenuItem(value: 5000000, child: Text('Very fast · 40 Mbps')),
        ],
        onChanged: (v) {
          if (v != null) m.setBandwidthLimit(v == 0 ? null : v);
        },
      ),
      const SizedBox(height: 16),
    ],
    _SettingsPage.stream => <Widget>[
      ListTile(
        title: const Text('Streaming destination'),
        subtitle: Text(
          m.broadcastDestinationName ??
              'YouTube, Twitch or a custom RTMP destination',
        ),
        leading: const Icon(Icons.sensors),
        onTap: () => run(_configureStream),
      ),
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
      ListTile(
        leading: const Icon(Icons.link),
        title: const Text('Streaming accounts'),
        subtitle: const Text('YouTube and Twitch'),
        onTap: () => Navigator.of(context).push(
          MaterialPageRoute<void>(
            builder: (_) => ConnectionsPage(model: m, streamsOnly: true),
          ),
        ),
      ),
    ],
    _SettingsPage.recording => <Widget>[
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
      DropdownButtonFormField<int>(
        isExpanded: true,
        initialValue: m.segmentSeconds,
        decoration: const InputDecoration(labelText: 'Split recordings every'),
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
          'You’ll see one video in Gallery, even when Studio uploads it in parts.',
        ),
      ),
      if (_usesIpadLayout)
        ListTile(
          leading: const Icon(Icons.tune_rounded),
          title: const Text('Manual capture format'),
          subtitle: const Text('Choose the source, resolution and frame rate.'),
          onTap: m.busy || m.recording || m.broadcastHealth.active
              ? null
              : () => run(() => _chooseSource(manualFormat: true)),
        ),
      if (Platform.isWindows)
        SwitchListTile(
          title: const Text('Lower game audio during speech'),
          value:
              (m.database?.readSetting('audioProcessing') is Map) &&
              ((m.database!.readSetting('audioProcessing') as Map)['duck'] ==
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
    ],
    _SettingsPage.sync => <Widget>[
      SwitchListTile(
        title: const Text('Align common audio automatically'),
        subtitle: const Text(
          'Use a reliable waveform match when available. Keep clock/manual timing when audio is uncertain.',
        ),
        value: m.database?.readSetting('waveformAlignment') != false,
        onChanged: (v) =>
            setState(() => m.database?.writeSetting('waveformAlignment', v)),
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
    ],
    _SettingsPage.support => <Widget>[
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
  };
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

  Future<void> _streamAction() async {
    if (!m.broadcastHealth.active && m.broadcastDestinationName == null) {
      await _configureStream();
      return;
    }
    await m.toggleBroadcast();
  }

  Future<void> _configureStream() async {
    final destination =
        await showDialog<({String platform, String endpoint, String key})>(
          context: context,
          builder: (_) => const _StreamSetup(),
        );
    if (destination == null || !mounted) return;
    final name = switch (destination.platform) {
      'youtube' => 'YouTube',
      'twitch' => 'Twitch',
      _ => 'Custom stream',
    };
    await m.configureBroadcast(
      name: name,
      platform: destination.platform,
      endpoint: destination.endpoint,
      key: destination.key,
    );
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '$name saved. Tap Go live on Record when you’re ready.',
          ),
        ),
      );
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

class _StreamSetup extends StatefulWidget {
  const _StreamSetup();
  @override
  State<_StreamSetup> createState() => _StreamSetupState();
}

class _StreamSetupState extends State<_StreamSetup> {
  String platform = 'youtube';
  final endpoint = TextEditingController();
  final secret = TextEditingController();
  @override
  void dispose() {
    endpoint.dispose();
    secret.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final custom = platform == 'custom';
    final server = switch (platform) {
      'youtube' => 'rtmps://a.rtmps.youtube.com/live2',
      'twitch' => 'rtmps://ingest.global-contribute.live-video.net/app',
      _ => endpoint.text.trim(),
    };
    final uri = Uri.tryParse(server);
    final valid =
        uri != null &&
        {'rtmp', 'rtmps'}.contains(uri.scheme) &&
        uri.host.isNotEmpty &&
        uri.userInfo.isEmpty &&
        !uri.hasFragment;
    return AlertDialog(
      title: const Text('Set up streaming'),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            DropdownButtonFormField<String>(
              initialValue: platform,
              decoration: const InputDecoration(
                labelText: 'Where do you want to stream?',
              ),
              items: const [
                DropdownMenuItem(value: 'youtube', child: Text('YouTube')),
                DropdownMenuItem(value: 'twitch', child: Text('Twitch')),
                DropdownMenuItem(value: 'custom', child: Text('Custom RTMP')),
              ],
              onChanged: (value) {
                if (value == null || value == platform) return;
                setState(() {
                  platform = value;
                  secret.clear();
                  endpoint.clear();
                });
              },
            ),
            const SizedBox(height: 16),
            if (custom)
              TextField(
                controller: endpoint,
                autocorrect: false,
                enableSuggestions: false,
                decoration: InputDecoration(
                  labelText: 'Server URL',
                  errorText: endpoint.text.isNotEmpty && !valid
                      ? 'Enter an RTMP or RTMPS server URL'
                      : null,
                ),
                onChanged: (_) => setState(() {}),
              ),
            Text(switch (platform) {
              'youtube' =>
                'Copy your stream key from YouTube Studio → Go live → Stream settings.',
              'twitch' =>
                'Copy your primary stream key from Twitch Creator Dashboard → Settings → Stream.',
              _ => 'Paste your server URL and stream key separately.',
            }),
            const SizedBox(height: 12),
            TextField(
              controller: secret,
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              enableIMEPersonalizedLearning: false,
              decoration: const InputDecoration(labelText: 'Stream key'),
              onChanged: (_) => setState(() {}),
            ),
            const SizedBox(height: 12),
            const Text(
              'Saving won’t start a broadcast. Keep your key private.',
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: !valid || secret.text.trim().isEmpty
              ? null
              : () => Navigator.pop(context, (
                  platform: platform,
                  endpoint: server,
                  key: secret.text.trim(),
                )),
          child: const Text('Save'),
        ),
      ],
    );
  }
}
