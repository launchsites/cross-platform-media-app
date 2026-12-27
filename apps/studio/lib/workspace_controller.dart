import 'cleanup_digest.dart';
import 'upload_cleanup.dart';
import 'playback_trace.dart';
import 'playback_server.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'editing_progress.dart';
import 'export_sessions.dart';
import 'gallery_thumbnail_queue.dart';
import 'preview_frames.dart';
import 'scrub_pack.dart';
import 'scrub_archive.dart';
import 'generate_scrub_pack.dart';
import 'scrub_session.dart';
import 'gallery_thumbnail_prefix.dart';
import 'gift_tag.dart';
import 'storage_policy.dart';
import 'moments.dart';
import 'highlight_shortcuts.dart';
import 'moment_render.dart';
import 'moment_voice.dart';
import 'replay_alignment.dart';
import 'stream_import_service.dart';
import 'managed_sandbox_paths.dart';
import 'account_connections.dart';
import 'application_secrets.dart';
import 'discord_voice.dart';
import 'application_version.dart';
import 'overlay_feeds.dart';
import 'telegram_video_presentation.dart';
import 'package:studio_stream_services/studio_stream_services.dart';
import 'package:studio_telegram/studio_telegram.dart';
import 'branding.dart';
import 'local_media_removal.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart'
    show MethodChannel, PlatformException, MissingPluginException;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:uuid/uuid.dart';
import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:timezone/timezone.dart' as tz;
import 'package:studio_core/studio_core.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_storage/studio_storage.dart';
import 'package:studio_media/studio_media.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';
import 'package:studio_windows/studio_windows.dart';

part 'overlay_controls.dart';
part 'editing_requests.dart';
part 'editing_recovery_app.dart';
part 'file_share_recovery.dart';
part 'gift_library.dart';
part 'scrub_delivery.dart';
part 'storage_cache.dart';
part 'replay_space.dart';
part 'moments_controller.dart';
part 'moment_voice_share.dart';

class WorkspaceController extends ChangeNotifier {
  final discordVoice = VoiceController();
  final _publishingMarks = <String>{};
  HighlightShortcuts? highlightShortcuts;
  bool _stoppingRecording = false;

  String? get _highlightRecordingId =>
      !_shuttingDown &&
          !_stoppingRecording &&
          phase == CapturePhase.recording &&
          recorder?.state.recording == true &&
          recorder?.source != null
      ? activeRecordingId
      : null;

  void attachHighlightShortcuts() {
    if (_shuttingDown || highlightShortcuts != null) return;
    final keys = highlightShortcuts = HighlightShortcuts(
      liveId: () => _highlightRecordingId,
      save: (length) async {
        await markLast(length);
      },
    );
    addListener(keys.sync);
  }

  void detachHighlightShortcuts() {
    final keys = highlightShortcuts;
    if (keys == null) return;
    removeListener(keys.sync);
    highlightShortcuts = null;
    keys.dispose();
  }

  void _updateMoments() => notifyListeners();
  Future<void> _publishAfterCapture() async {
    try {
      await publishMoments();
    } catch (_) {
      notice = 'Your clips are safe here. Retry sharing them from Clips.';
    }
  }

  static bool _timezoneInitialized = false;
  static const _externalWindowsMediaFolder = String.fromEnvironment(
    'STUDIO_WINDOWS_EXTERNAL_MEDIA_FOLDER',
  );
  final String? ffmpegExecutable, ffprobeExecutable;
  final Directory? applicationDirectory;
  final ManagedSandboxPaths Function(Directory)? managedSandboxPathsFactory;
  ManagedSandboxPaths? _managedSandboxPaths;
  String resolveLocalMediaPath(String path) =>
      _managedSandboxPaths?.resolve(path) ?? path;
  final ApplicationSecrets? accountSecrets;
  final StorageProvider Function(WorkspaceRecord)? storageProviderFactory;
  final AccountConnections Function(Directory, StudioDatabase)?
  accountConnectionsFactory;
  final TelegramVideoInspector Function(MediaToolchain)?
  telegramVideoInspectorFactory;
  final int maximumPendingTransfers;
  final RecordingEngine Function(Directory)? recordingEngineFactory;
  final PresentAccess presentAccess;
  WorkspaceController({
    this.presentAccess = const PresentAccess(),
    this.ffmpegExecutable,
    this.ffprobeExecutable,
    this.applicationDirectory,
    this.managedSandboxPathsFactory,
    this.accountSecrets,
    this.storageProviderFactory,
    this.accountConnectionsFactory,
    this.telegramVideoInspectorFactory,
    this.maximumPendingTransfers = 512,
    this.recordingEngineFactory,
  }) {
    discordVoice.addListener(_voiceActivityChanged);
    if (!_timezoneInitialized) {
      tzdata.initializeTimeZones();
      _timezoneInitialized = true;
    }
  }
  tz.Location _location(String name) =>
      {'UTC', 'Etc/UTC'}.contains(name) ? tz.UTC : tz.getLocation(name);

  NetworkClockMeasurement? clockMeasurement;
  ClockProbeCancellation? _clockCancellation;
  Future<void> measureClock(String host) async {
    if (host.trim().isEmpty) throw ArgumentError('Choose a time server first.');
    _clockCancellation?.cancel();
    _clockCancellation = ClockProbeCancellation();
    final result = await NetworkClockProbe().measure(
      host.trim(),
      cancellation: _clockCancellation,
    );
    if (_shuttingDown) return;
    clockMeasurement = result;
    database!.writeSetting('clockMeasurement', result.toJson());
    database!.writeSetting('clockHost', host.trim());
    notice = result.isUsable()
        ? 'Clock estimate measured. This is an unauthenticated time check, not frame-perfect synchronisation.'
        : 'The time check was too uncertain to apply. Your device clock will be used.';
    notifyListeners();
  }

  bool get _useFreshClock =>
      database!.readSetting('useNetworkClock') == true &&
      clockMeasurement?.isUsable() == true &&
      clockMeasurement!.estimatedOffset.abs() <= const Duration(minutes: 5);
  DateTime _captureUtc(DateTime deviceUtc) => _useFreshClock
      ? deviceUtc.add(clockMeasurement!.estimatedOffset)
      : deviceUtc;

  Future<String> diagnosticReport() async {
    final data = {
      'schemaVersion': 1,
      'applicationVersion': applicationVersion,
      'platform': Platform.operatingSystem,
      'system': Platform.operatingSystemVersion,
      'recording': {
        'phase': phase.name,
        'durationMilliseconds': duration.inMilliseconds,
        'availableBytes': availableBytes,
        'quality': recordingQuality,
      },
      'streaming': {
        'phase': broadcastHealth.phase,
        'congestion': broadcastHealth.congestion,
        'droppedFrames': broadcastHealth.droppedFrames,
      },
      'storage': {
        'recordings': database!.recordings().length,
        'transfers': jobs.length,
        'failedTransfers': jobs
            .where((j) => j.status == TransferStatus.failed)
            .length,
      },
      'dependencies': {
        'flutter': '3.50.1',
        'dart': '3.14.0',
        'obs': ManagedObs.version,
        'sqlite3': '3.9.2',
        'haishinKit': '2.3.3',
      },
      'lastError': error,
    };
    final clean = redactDiagnostics(
      data,
      privatePaths: [
        support.path,
        if (Platform.environment['USERPROFILE'] != null)
          Platform.environment['USERPROFILE']!,
        if (Platform.environment['HOME'] != null) Platform.environment['HOME']!,
      ],
    );
    final folder = Directory(p.join(support.path, 'diagnostics'));
    await folder.create(recursive: true);
    final file = File(
      p.join(folder.path, 'Diagnostics-${const Uuid().v4()}.json'),
    );
    await file.writeAsString(
      const JsonEncoder.withIndent('  ').convert(clean),
      flush: true,
    );
    return file.path;
  }

  bool get onboardingRequired =>
      database != null && database!.readSetting('onboardingComplete') != true;
  void completeOnboarding() {
    database!.writeSetting('onboardingComplete', true);
    notifyListeners();
  }

  AccountConnections? connections;
  OverlayFeeds? _overlayFeeds;
  final Map<String, String> _browserOverlayUrls = {};
  final Map<String, String> overlaySourceStates = {};
  String _overlayAccountSignature = '';
  bool _telegramAccountReady = false;
  int _profileGeneration = 0;
  PreviewFrames previewFrames = PreviewFrames();
  Timer? _scrubTimer;
  CancellationToken? _scrubUpload;
  ScrubSession? _scrubPlayer;
  ScrubSession? get scrubPlayer => _scrubPlayer;
  int _voiceGeneration = 0;
  final _voiceServers = <PlaybackServer>[];
  void closeVoiceStreams() {
    _voiceGeneration++;
    for (final server in _voiceServers) {
      unawaited(server.close());
    }
    _voiceServers.clear();
  }

  Future<String> _streamVoice(RemoteFile file, int generation) async {
    final w = workspace;
    final account = connections?.telegram;
    if (w == null ||
        w.id != file.providerId ||
        account == null ||
        !account.ready) {
      throw StateError('Reconnect Telegram to play voices.');
    }
    final cached = _viewProvider;
    final provider =
        cached != null &&
            identical(cached.account, account) &&
            cached.id == w.id &&
            cached.chatId.toString() == w.storageDestinationId
        ? cached
        : _galleryProvider(w);
    if (provider is! TelegramStorageProvider) {
      throw StateError('Refresh Gallery.');
    }
    void check() {
      if (generation != _voiceGeneration ||
          _shuttingDown ||
          !identical(connections?.telegram, account) ||
          !account.ready ||
          workspace?.id != w.id ||
          workspace?.storageProviderId != 'telegram' ||
          workspace?.storageDestinationId != w.storageDestinationId) {
        throw StateError('The active library changed.');
      }
    }

    check();
    final server = await PlaybackServer.open([file.bytes], (
      part,
      offset,
      count,
      token,
    ) async {
      check();
      final data = await _galleryBytes(provider, file, offset, count, token);
      check();
      if (offset == 0 &&
          !validVoiceHeader(Uint8List.sublistView(data, 0, 44), file.bytes)) {
        throw const FormatException('Invalid Studio voice file');
      }
      return data;
    }, wav: true);
    try {
      check();
      _voiceServers.add(server);
      return server.url(0);
    } catch (_) {
      await server.close();
      rethrow;
    }
  }

  void closeScrubPlayer() {
    closeVoiceStreams();
    _scrubPlayer?.close();
    _scrubPlayer = null;
    _schedulePreviews();
  }

  ({int id, String name, TelegramAccount account})? _giftProfile;
  bool _giftWorking = false;
  void _setGiftWorking(bool value) {
    _giftWorking = value;
    if (!_shuttingDown) notifyListeners();
  }

  // Preserve deliberate aliases, including ones chosen before automatic names.
  bool get _usesAutomaticName {
    final source = database?.readSetting('creatorNameSource');
    return source == 'telegram' ||
        (source == null &&
            (database?.readSetting('creatorName') ?? 'Player') == 'Player');
  }

  int? _lookingUpGeneration;
  void _ensureTelegramProfile() {
    final account = connections?.telegram;
    final generation = _profileGeneration;
    if (_shuttingDown ||
        account == null ||
        !account.ready ||
        identical(_giftProfile?.account, account) ||
        _lookingUpGeneration == generation) {
      return;
    }
    _lookingUpGeneration = generation;
    _track(
      _readTelegramName(account, generation).whenComplete(() {
        if (_lookingUpGeneration == generation) _lookingUpGeneration = null;
      }),
    );
  }

  Future<void> _readTelegramName(
    TelegramAccount account,
    int generation,
  ) async {
    Map<String, Object?> user;
    try {
      user = await account.request(
        'getMe',
        const {},
        const Duration(seconds: 8),
      );
    } on Exception {
      // A profile lookup must never prevent local recording or sign-in.
      return;
    }
    if (_shuttingDown ||
        generation != _profileGeneration ||
        !identical(connections?.telegram, account) ||
        !account.ready ||
        user['@type'] != 'user') {
      return;
    }
    final first = user['first_name'];
    final name = (first is String ? first : '')
        .replaceAll(
          RegExp(r'[\x00-\x1f\x7f-\x9f\u202a-\u202e\u2066-\u2069]'),
          ' ',
        )
        .trim();
    final usableName = name.isNotEmpty && name.length <= 80;
    final id = user['id'];
    if (id is int && GiftTag.validRecipient(id)) {
      // Native playback has a generic greeting for an empty name.
      _giftProfile = (id: id, name: usableName ? name : '', account: account);
      notifyListeners();
    }
    if (usableName && _usesAutomaticName) _saveCreator(name, automatic: true);
  }

  void _notifyOverlays() => notifyListeners();
  void _connectionsChanged() {
    final ready = connections?.telegram?.ready == true;
    if (!_shuttingDown && ready != _telegramAccountReady) {
      _giftProfile = null;
      ++_profileGeneration;
      closeScrubPlayer();
      _scrubUpload?.cancel();
      previewFrames = PreviewFrames();
      if (ready) {
        _ensureTelegramProfile();
      } else if (database?.readSetting('creatorNameSource') == 'telegram') {
        _saveCreator('Player', automatic: true);
      }
    }
    if (ready && !_telegramAccountReady) {
      for (final w in database?.workspaces ?? <WorkspaceRecord>[]) {
        if (w.storageProviderId == 'telegram') {
          transfers?.providerAvailable(w.id);
        }
      }
      if (!_shuttingDown && workspace?.storageProviderId == 'telegram') {
        _track(synchronizeLibrary());
      }
    }
    _telegramAccountReady = ready;
    final signature = StreamPlatform.values
        .map((p) => connections?.account(p)?.id ?? '')
        .join(';');
    if (signature != _overlayAccountSignature) {
      _overlayAccountSignature = signature;
      if (broadcastHealth.active) _track(_restartOverlayFeeds());
    }
    notifyListeners();
  }

  LocalIdentity? identity;
  BroadcastSession? broadcast;
  BroadcastHealth broadcastHealth = const BroadcastHealth(
    phase: 'stopped',
    active: false,
  );
  String? broadcastDestinationId, broadcastDestinationName;
  StreamSubscription<BroadcastHealth>? _broadcastChanges;
  List<Map<String, dynamic>> audioMeters = [];
  final Map<String, String> audioNames = {};
  final Map<String, bool> audioEnabled = {};
  Uint8List? previewBytes;
  bool _sourceConfiguring = false,
      _sourceInspecting = false,
      _refreshingSources = false;
  int? availableBytes;
  double? estimatedCapacitySeconds;
  final Stopwatch _meterClock = Stopwatch()..start();
  int _lastMeterUpdate = 0;
  int _lastAudioSample = 0;
  String recordingQuality = 'high';
  final Set<String> _pressureReasons = {};
  bool get waitUntilStopped =>
      database?.readSetting('waitUntilStopped') == true;
  bool get waitingForRecording => _pressureReasons.contains('gameplay');
  void setWaitUntilStopped(bool enabled) {
    database!.writeSetting('waitUntilStopped', enabled);
    _syncGameplayHold();
    notifyListeners();
  }

  void _syncGameplayHold() {
    _paceSharing();
    _capturePressure('gameplay', waitUntilStopped && recording);
  }

  final _traffic = RealtimeTransferPolicy();
  void _voiceActivityChanged() => _paceSharing();

  void _paceSharing({bool sample = false}) {
    if (!sample) _schedulePreviews();
    final queue = transfers;
    if (_shuttingDown || queue == null) return;
    final health = broadcastHealth;
    if (!queue.providers.values.any(usesTelegramStorage)) {
      queue.setNetworkPolicy(
        streaming: health.active,
        congested: health.active && (health.congestion ?? 0) >= .2,
      );
      return;
    }
    final budget = _traffic.update(
      now: _meterClock.elapsed,
      recording: recording,
      voice:
          discordVoice.active ||
          (recording && voiceTrial && discordVoice.enabled),
      streaming: health.active,
      live: health.phase == 'live' || health.phase == 'streaming',
      sample: sample,
      congestion: health.congestion,
      queuedBytes: health.queuedBytes,
      outputBytesPerSecond: health.bytesPerSecond,
      transferStalled: queue.progressStalled,
    );
    queue.setNetworkPolicy(
      streaming: health.active,
      congested:
          budget.congested || (health.active && budget.bytesPerSecond == null),
      backgroundBytesPerSecond: budget.bytesPerSecond,
    );
  }

  bool get sharingPausedForCapture => _pressureReasons.isNotEmpty;
  String? get captureHoldLabel {
    if (waitingForRecording) return 'Waiting for recording to finish';
    if (_pressureReasons.contains('disk')) {
      return 'Keeping space free for recording';
    }
    if (_pressureReasons.contains('thermal')) {
      return 'Recording device needs to cool down';
    }
    if (_pressureReasons.contains('cpu')) {
      return 'Giving recording priority while the device is busy';
    }
    return null;
  }

  void _capturePressure(String reason, bool active) {
    // The recording reserve protects the capture writer. Applying it to idle
    // uploads can prevent the very uploads needed to reclaim storage.
    // A pre-start gameplay hold must survive until the engine acknowledges.
    final held = sharingPausedForCapture;
    if (reason == 'gameplay' && !active && !recording) {
      if (!held) return;
      _pressureReasons.clear();
    } else {
      if (reason != 'gameplay' && !recording) return;
      final changed = active
          ? _pressureReasons.add(reason)
          : _pressureReasons.remove(reason);
      if (!changed) return;
    }
    if (transfers == null || _shuttingDown) return;
    if (_pressureReasons.isEmpty) {
      transfers!.start();
    } else if (!held) {
      transfers!.suspend();
    }
    notifyListeners();
  }

  bool streamingBusy = false;
  bool appForeground = true;
  bool _runtimeReady = false, _initializing = false;
  Future<void>? _initializationWork, _shutdownWork;
  String? exportPhase;
  EditingProgress? get editingProgress {
    final phase = exportPhase;
    if (phase == null) return null;
    return phase == downloadingEditingFootage
        ? editingDownloadProgress(_editingDownloadJobIds, _sharingSnapshot)
        : (status: phase, fraction: _editingNativeFraction);
  }

  double? _editingNativeFraction;
  final _editingDownloadJobIds = <String>{};
  bool _editingCanContinueOffline = false;
  bool get editingCanContinueOffline => _editingCanContinueOffline;
  int _editingRecordingOffset = 0;
  int _editingTotalRecordings = 0;
  MediaCancellation? _exportCancellation;
  final MediaCancellation _mediaCancellation = MediaCancellation();
  Completer<void>? _exportCompletion;
  CancellationToken? _exportDownloadCancellation;
  Future<void>? _editingRecoveryWork;
  MediaCancellation? _editingRecoveryCancellation;
  String? _nativeRecoveryId;
  String? _activeEditingRequestId;
  String? _nativeExportId;
  String? _nativeFinishedSplitId;
  bool _preparingFinishedMedia = false;
  bool get preparingSharedVideo => _preparingFinishedMedia;
  Future<void>? _fileShareWork;
  List<RemoteRecording> remoteRecordings = [];
  List<RemoteFile> sharedFiles = [];
  bool sharedIndexOffline = false;
  bool _restoringAccounts = false;

  String get sharedLibraryStatus {
    if (workspace?.storageProviderId != 'telegram') {
      return 'Showing the last known shared library. Refresh to check current availability.';
    }
    final account = connections?.telegram;
    if (_restoringAccounts ||
        connections?.telegramConnecting == true ||
        account?.authorization.stage == TelegramAuthorizationStage.starting) {
      return 'Connecting to Telegram…';
    }
    if (account?.ready != true) {
      return 'Check your Telegram connection in Settings. Saved videos are still available.';
    }
    return indexing
        ? 'Checking Telegram for new videos…'
        : 'Telegram couldn’t refresh the gallery. Try again when you’re online.';
  }

  DateTime? sharedIndexObservedUtc;
  void _restoreSharedIndex() {
    remoteRecordings = [];
    sharedFiles = [];
    sharedIndexOffline = false;
    sharedIndexObservedUtc = null;
    final w = workspace;
    if (w == null) return;
    final cached = database!.readSetting(
      workspaceSettingKey('remoteIndex', w.id),
    );
    if (cached == null) return;
    try {
      final snapshot = RemoteIndexSnapshot.fromJson(cached, providerId: w.id);
      remoteRecordings = snapshot.recordings;
      sharedFiles = snapshot.sharedFiles;
      sharedIndexObservedUtc = snapshot.observedUtc;
      sharedIndexOffline = true;
    } catch (_) {
      notice =
          'The saved shared index needs to be refreshed. Original footage is unchanged.';
    }
  }

  bool indexing = false;
  bool _sharedIndexRefreshPending = false;
  static const _sharedIndexUnavailableNotice =
      'The sharing folder is unavailable. Showing your last-known shared files.';
  static const _sharedIndexIncompleteNotice =
      'Some shared videos or files couldn’t be checked. Refresh the gallery to try again. Your saved files are safe.';
  static const _sharedIndexUnsupportedNotice =
      'This sharing destination is unavailable on this device. Showing last-known shared files.';
  bool _queueRebuilding = false;
  String workspaceSettingKey(String prefix, String id) =>
      '$prefix.${sha256.convert(utf8.encode(id))}';
  final _previewRevisions = <(String, String), String>{};
  String? sharedPreviewRevision(RemoteFile file) =>
      _previewRevisions[(file.providerId, file.key)];
  String importMarker(String id) =>
      'imported.${sha256.convert(utf8.encode(id))}';
  String importErrorMarker(String id) =>
      'importError.${sha256.convert(utf8.encode(id))}';
  List<String> get availableTimezones => [
    'UTC',
    ...tz.timeZoneDatabase.locations.keys.where(
      (v) => v != 'UTC' && v != 'Etc/UTC',
    ),
  ]..sort();
  String dateLabel(DateTime start) =>
      workspaceDate(start, _location(workspace?.timeZone ?? 'UTC'));

  StudioDatabase? database;
  TransferDatabase? transferDatabase;
  TransferQueue? transfers;
  RecordingController? recorder;
  late Directory support;
  WorkspaceRecord? workspace;
  List<CaptureSource> sources = [];
  CaptureFormat? format;
  double? fps;
  String? error, notice, activeRecordingId;
  String? _storageWarningId, _storageApprovedId;
  bool loading = true,
      busy = false,
      includeTestCamera = false,
      initializationFailed = false;
  String creatorName = 'Player';
  Timer? _poll;
  StreamSubscription<EngineEvent>? _engineEvents;
  StreamSubscription<List<TransferJob>>? _transferEvents;
  final Set<Future<void>> _engineTasks = {};
  Future<void>? _pollWork, _reconnectWork;
  bool _shuttingDown = false;
  @override
  void notifyListeners() {
    if (!_shuttingDown) super.notifyListeners();
  }

  void _track(Future<void> work) {
    late final Future<void> tracked;
    tracked = work
        .catchError((Object e) {
          error = messageFor(e);
          notifyListeners();
        })
        .whenComplete(() => _engineTasks.remove(tracked));
    _engineTasks.add(tracked);
  }

  Future<void> _pendingSegments = Future.value();
  List<TransferJob>? _latestTransferSnapshot;
  Future<void>? _transferReconciliationWork;
  int _pendingMediaWork = 0;
  List<TransferJob> _sharingSnapshot = const [];
  bool get preparingMedia => _pendingMediaWork > 0;
  bool get hasPendingSharing =>
      preparingMedia ||
      _fileShareWork != null ||
      (database != null && _sharedVideoRows().isNotEmpty) ||
      jobs.any(
        (job) =>
            job.status != TransferStatus.completed &&
            job.status != TransferStatus.cancelled,
      );
  String get sharingStatus {
    final current = (_runtimeReady ? _sharingSnapshot : jobs)
        .where((j) => j.providerId == workspace?.id)
        .toList();
    final failed = current
        .where((j) => j.status == TransferStatus.failed)
        .length;
    if (failed > 0) {
      return '$failed transfer${failed == 1 ? '' : 's'} need attention in Transfers. Your local footage is safe.';
    }
    if (preparingMedia) {
      return workspace?.autoShare == true
          ? 'Saving and checking footage. Completed files will be shared when ready.'
          : 'Saving and checking footage on this device.';
    }
    if (recoverableSharedVideos.isNotEmpty && _fileShareWork == null) {
      return 'A video is waiting to finish preparing for sharing. Use Finish sharing to continue.';
    }
    final waiting = current
        .where(
          (j) =>
              j.status != TransferStatus.completed &&
              j.status != TransferStatus.cancelled,
        )
        .length;
    if (waiting > 0) {
      return '$waiting file${waiting == 1 ? '' : 's'} still need sharing or downloading. See Transfers for progress.';
    }
    return workspace?.autoShare == true
        ? 'No files waiting for transfer. Completed parts are copied automatically.'
        : 'Your recording stays on this device. Sharing is off.';
  }

  List<RecordingRecord> library({String query = ''}) =>
      database?.recordings(workspaceId: workspace?.id, query: query) ?? [];
  List<WorkspaceRecord> get workspaces => database?.workspaces ?? [];
  List<TransferJob> get jobs => transfers?.jobs ?? [];
  CapturePhase get phase => recorder?.phase ?? CapturePhase.disconnected;
  bool get recording =>
      recorder?.state.recording == true ||
      {CapturePhase.recording, CapturePhase.stopping}.contains(phase);
  String get _recordingStartedNotice => workspace?.autoShare == true
      ? waitUntilStopped
            ? 'Recording. Uploads resume when you stop.'
            : 'Recording. Completed segments will be shared with ${workspace!.name}.'
      : 'Recording on this device. Automatic sharing is off.';

  bool get noticeIsRecordingStart =>
      recording && notice == _recordingStartedNotice;

  bool? get ipadVideoSignalReady {
    final engine = recorder?.engine;
    if (engine is! AppleRecordingEngine) return null;
    if (recorder?.source == null || _sourceConfiguring) return false;
    final ready = engine.diagnostics['videoSignalReady'];
    return ready is bool ? ready : null;
  }

  bool get finalizingCapture =>
      recorder?.engine is AppleRecordingEngine &&
      (recorder!.engine as AppleRecordingEngine).diagnostics['finishing'] ==
          true;
  String get captureStatus {
    if (finalizingCapture || phase == CapturePhase.stopping) {
      return 'Saving recording…';
    }
    if (phase == CapturePhase.starting) return 'Starting recording…';
    if (phase == CapturePhase.disconnected) return 'Not connected';
    if (recorder?.source == null) return 'Choose a video source';
    final engine = recorder?.engine;
    if (engine is AppleRecordingEngine && ipadVideoSignalReady != true) {
      return 'Waiting for video signal';
    }
    if (engine is AppleRecordingEngine &&
        engine.diagnostics['audioEnabled'] == true &&
        engine.diagnostics['audioSignalReady'] != true) {
      return 'Waiting for capture-card audio';
    }
    return phase == CapturePhase.ready
        ? 'Ready to record'
        : 'Check your equipment';
  }

  bool get canRecord {
    if (busy ||
        streamingBusy ||
        _preparingFinishedMedia ||
        _sourceConfiguring ||
        recorder?.source == null ||
        phase != CapturePhase.ready ||
        exportPhase != null) {
      return false;
    }
    final engine = recorder?.engine;
    return engine is! AppleRecordingEngine ||
        (engine.diagnostics['videoSignalReady'] == true &&
            (engine.diagnostics['audioEnabled'] != true ||
                engine.diagnostics['audioSignalReady'] == true) &&
            engine.diagnostics['finishing'] != true);
  }

  Duration get duration => recorder?.state.duration ?? Duration.zero;
  String get ffmpegPath => ffmpegExecutable ?? _desktopMediaTool('ffmpeg');
  String get ffprobePath => ffprobeExecutable ?? _desktopMediaTool('ffprobe');

  String _desktopMediaTool(String name) {
    if (!Platform.isWindows) return name;
    if (_externalWindowsMediaFolder.isNotEmpty) {
      return p.join(
        support.path,
        'media-tools',
        _externalWindowsMediaFolder,
        '$name.exe',
      );
    }
    return p.join(p.dirname(Platform.resolvedExecutable), 'tools', '$name.exe');
  }

  Future<void> initialize() {
    if (_shuttingDown) {
      return Future.error(
        StateError('This workspace has closed. Open the application again.'),
      );
    }
    final pending = _initializationWork;
    if (pending != null) return pending;
    late final Future<void> work;
    // Publish the shared future before initialization can notify listeners.
    work = Future<void>.microtask(_initialize).whenComplete(() {
      if (identical(_initializationWork, work)) _initializationWork = null;
    });
    _initializationWork = work;
    return work;
  }

  Future<void> _initialize() async {
    if (_shuttingDown) return;
    if (_initializing || _runtimeReady) return;
    _initializing = true;
    loading = true;
    initializationFailed = false;
    error = null;
    notifyListeners();
    try {
      if (applicationDirectory != null) {
        support = applicationDirectory!;
      } else if (Platform.isWindows) {
        final base = Platform.environment['LOCALAPPDATA'];
        if (base == null || !p.isAbsolute(base)) {
          throw StateError('Windows local application storage is unavailable.');
        }
        support = Directory(p.join(base, 'MediaWorkspace', 'Capture'));
      } else {
        support = await getApplicationSupportDirectory();
      }
      await support.create(recursive: true);
      _managedSandboxPaths = managedSandboxPathsFactory?.call(support);
      if (_managedSandboxPaths == null && Platform.isIOS) {
        _managedSandboxPaths = ManagedSandboxPaths(
          support: support,
          documents: await getApplicationDocumentsDirectory(),
        );
      }
      if (_shuttingDown) return;
      // Keep the queue's lifetime owner lock before touching either index.
      final queueOpen = await openRecoverableTransferDatabase(
        p.join(support.path, 'transfers.sqlite'),
      );
      transferDatabase = queueOpen.database;
      if (_managedSandboxPaths != null) {
        transferDatabase!.useLocalPathResolver(resolveLocalMediaPath);
      }
      if (_shuttingDown) return;
      if (queueOpen.recovered) {
        notice =
            'The damaged sharing queue was preserved and rebuilt. Completed recordings are safe. Recording uploads will be reconciled; reselect any other files you still want to share.';
      }
      final metadataOpen = await openRecoverableDatabase(
        p.join(support.path, 'metadata.sqlite'),
      );
      database = metadataOpen.database;
      if (_managedSandboxPaths != null) {
        database!.useLocalPathResolver(resolveLocalMediaPath);
      }
      if (_shuttingDown) return;
      if (metadataOpen.recovered) {
        for (final root in [
          Directory(p.join(support.path, 'recordings')),
          Directory(p.join(support.path, 'Capture')),
        ]) {
          if (await root.exists()) await database!.recoverManifests(root);
        }
        notice =
            'Your recording library index was rebuilt from saved manifests. The damaged metadata was preserved. Check your workspace and sharing settings.';
      }
      if (_shuttingDown) return;
      creatorName = database!.readSetting('creatorNameSource') == 'telegram'
          ? 'Player'
          : database!.readSetting('creatorName') as String? ?? 'Player';
      identity = database!.ensureLocalIdentity(
        displayName: creatorName,
        deviceName: Platform.isIOS ? 'iPad' : Platform.localHostname,
        platform: Platform.isWindows
            ? 'windows'
            : Platform.isIOS
            ? 'ipados'
            : 'test',
      );
      if (database!.workspaces.isEmpty) {
        var localZone = 'UTC';
        try {
          final zone = await FlutterTimezone.getLocalTimezone();
          _location(zone.identifier);
          localZone = zone.identifier;
        } catch (_) {
          database!.writeSetting('timeZoneDetection', 'unavailable');
        }
        if (_shuttingDown) return;
        database!.saveWorkspace(
          WorkspaceRecord(
            id: const Uuid().v4(),
            name: 'Personal recordings',
            timeZone: localZone,
            participantIds: identity == null ? [] : [identity!.participantId],
          ),
        );
      }
      recordingQuality =
          database!.readSetting('recordingQuality') as String? ?? 'high';
      final pendingExport = database!.readSetting('pendingExport');
      if (pendingExport is Map && pendingExport['state'] == 'preparing') {
        notice =
            'An editing export was interrupted. Your original footage is safe.';
      }
      final remembered = database!.readSetting('workspaceId');
      workspace =
          database!.workspaces.where((w) => w.id == remembered).firstOrNull ??
          database!.workspaces.first;
      final owner = _telegramRecordingOwner(workspace!);
      final restoredOwner = owner.id != workspace!.id;
      if (restoredOwner) {
        workspace = owner;
        database!.writeSetting('workspaceId', owner.id);
      }
      _restoreSharedIndex();
      recoverEditingRequests();
      recoverSharedVideoPreparations();
      connections =
          accountConnectionsFactory?.call(support, database!) ??
          AccountConnections(
            support: support,
            secretStore: accountSecrets,
            readSetting: database!.readSetting,
            writeSetting: database!.writeSetting,
          );
      connections!.addListener(_connectionsChanged);
      _buildQueue();
      if (owner.autoShare &&
          owner.storageProviderId == 'telegram' &&
          (restoredOwner || _managedSandboxPaths != null)) {
        await _retryRestoredSegments(owner, restoredOwner: restoredOwner);
      }
      await _bindEngine(_createEngine());
      if (_shuttingDown) return;
      // Never classify a surviving OBS output as interrupted before querying it.
      if (!onboardingRequired) await reconnect();
      if (_shuttingDown) return;
      if (!recording && !finalizingCapture) {
        database!.recoverInterruptedRecordings();
      } else if (activeRecordingId != null) {
        database!.recoverInterruptedRecordings(
          exceptRecordingId: activeRecordingId,
        );
      }
      _runtimeReady = true;
      _restoringAccounts = true;
      _track(
        connections!.initialize().whenComplete(() {
          _restoringAccounts = false;
          if (sharedIndexOffline) notifyListeners();
        }),
      );
      if (voiceTrial) _track(discordVoice.load());
      _track(_restoreOverlaySecrets());
      _track(_scanEditingRecovery());
      transfers?.setForeground(appForeground);
      if (workspace != null && sharingConfigured(workspace!)) {
        _track(synchronizeLibrary());
      }
      _poll = Timer.periodic(const Duration(seconds: 1), (_) {
        _pollWork ??= _refresh().whenComplete(() => _pollWork = null);
      });
    } catch (e) {
      initializationFailed = true;
      error = messageFor(e);
      await _engineEvents?.cancel();
      await _transferEvents?.cancel();
      await _broadcastChanges?.cancel();
      await _pendingSegments;
      while (_engineTasks.isNotEmpty) {
        await Future.wait(_engineTasks.toList());
      }
      await broadcast?.dispose();
      await recorder?.dispose();
      await transfers?.close();
      transferDatabase?.close();
      database?.close();
      await connections?.close();
      connections = null;
      broadcast = null;
      recorder = null;
      transfers = null;
      transferDatabase = null;
      database = null;
      workspace = null;
    } finally {
      _initializing = false;
      loading = false;
      notifyListeners();
    }
  }

  RecordingEngine _createEngine() =>
      recordingEngineFactory?.call(support) ??
      (Platform.isIOS
          ? AppleRecordingEngine()
          : Platform.isWindows
          ? WindowsRecordingEngine(
              ManagedObs(
                rootDirectory: p.join(support.path, 'managed-engine'),
                launcherScript: p.join(
                  p.dirname(Platform.resolvedExecutable),
                  'tools',
                  'windows-engine.ps1',
                ),
              ),
              recordingDirectory: Directory(p.join(recordingRoot.path, 'obs')),
              journalDirectory: Directory(
                p.join(support.path, 'engine-journals'),
              ),
            )
          : UnsupportedRecordingEngine());
  Future<void> _bindEngine(RecordingEngine engine) async {
    await _engineEvents?.cancel();
    recorder = RecordingController(engine);
    _engineEvents = engine.events.listen(
      (event) {
        // Timestamp anchors and device failures must not wait behind expensive
        // completed-file hashing/validation. Only closed media is serialized.
        final associated = EngineEvent(event.type, {
          ...event.data,
          if (event.data['recordingId'] == null && activeRecordingId != null)
            'recordingId': activeRecordingId,
        });
        if (!{'segmentReady', 'closedFile'}.contains(event.type)) {
          _track(_onEngineEvent(associated));
          return;
        }
        _pendingMediaWork++;
        _pendingSegments = _pendingSegments
            .then((_) => _onEngineEvent(associated))
            .catchError((Object e) {
              error = messageFor(e);
              notifyListeners();
            })
            .whenComplete(() {
              _pendingMediaWork--;
              notifyListeners();
            });
      },
      onError: (Object e) {
        error = messageFor(e);
        notifyListeners();
      },
    );
  }

  bool sharingConfigured(WorkspaceRecord value) =>
      {'nativeFolder', 'telegram'}.contains(value.storageProviderId)
      ? value.storageDestinationId != null
      : value.destinationPath != null;
  String get sharingDestination => workspace == null
      ? 'Local recording'
      : workspace!.storageProviderId == 'telegram'
      ? (database!.readSetting(
                  workspaceSettingKey('telegramTitle', workspace!.id),
                )
                as String? ??
            'Selected private Telegram destination')
      : workspace!.storageProviderId == 'nativeFolder'
      ? (database!.readSetting(workspaceSettingKey('folderName', workspace!.id))
                as String? ??
            'Selected Files folder')
      : workspace!.destinationPath ?? 'Local recording';
  TelegramStorageProvider? _viewProvider;
  StorageProvider _galleryProvider(WorkspaceRecord w) {
    final connection = connections;
    final account = connection?.telegram;
    final chat = int.tryParse(w.storageDestinationId ?? '');
    if (storageProviderFactory != null ||
        w.storageProviderId != 'telegram' ||
        connection == null ||
        account == null ||
        chat == null) {
      return _providerFor(w);
    }
    return TelegramStorageProvider(
      id: w.id,
      account: account,
      chatId: chat,
      workDirectory: Directory(
        p.join(connection.support.path, 'telegram-work', w.id),
      ),
    );
  }

  // Only coarse local status codes. Never record media paths or account data.
  Future<Uint8List> _galleryBytes(
    TelegramStorageProvider source,
    RemoteFile file,
    int start,
    int length,
    CancellationToken token, {
    bool cover = false,
  }) async {
    try {
      return await source.playbackRange(file, start, length, token);
    } on ProviderFailure catch (e) {
      final reason = e.requiresAuthentication
          ? 'authentication'
          : e.networkUnavailable
          ? 'offline'
          : e.message.contains('unsafe local cache')
          ? 'cache-path'
          : e.message.contains('identity')
          ? 'identity'
          : e.message.contains('still loading')
          ? 'partial'
          : e.retryable
          ? 'temporary'
          : 'unavailable';
      try {
        final log = File(
          p.join(
            support.path,
            cover ? 'cover-read-status.txt' : 'playback-read-status.txt',
          ),
        );
        if (await FileSystemEntity.type(log.path, followLinks: false) !=
            FileSystemEntityType.link) {
          await log.writeAsString(reason);
        }
      } on FileSystemException {
        // A diagnostic failure must not change playback.
      }
      rethrow;
    }
  }

  Future<PlaybackServer> openPlayback(List<RemoteFile> files) async {
    final w = workspace;
    final account = connections?.telegram;
    if (w == null ||
        w.storageProviderId != 'telegram' ||
        account == null ||
        !account.ready) {
      throw StateError('Connect Telegram to watch this recording.');
    }
    final cached = _viewProvider;
    final source =
        cached != null &&
            identical(cached.account, account) &&
            cached.id == w.id &&
            cached.chatId.toString() == w.storageDestinationId
        ? cached
        : _galleryProvider(w);
    if (source is! TelegramStorageProvider) {
      throw StateError('Refresh the Gallery and try again.');
    }
    _scrubUpload?.cancel();
    _scrubPlayer?.close();
    _scrubPlayer = ScrubSession(
      [for (final f in files) f.sha256],
      previewFrames,
      source.fetchScrubRange,
      () =>
          !_shuttingDown &&
          appForeground &&
          !recording &&
          !broadcastHealth.active &&
          identical(connections?.telegram, account) &&
          account.ready &&
          workspace?.id == w.id &&
          workspace?.storageDestinationId == w.storageDestinationId,
    );
    PlaybackTrace.start(support);
    return PlaybackServer.open([for (final file in files) file.bytes], (
      part,
      start,
      length,
      token,
    ) {
      if (_shuttingDown ||
          !identical(connections?.telegram, account) ||
          workspace?.id != w.id ||
          workspace?.storageDestinationId != w.storageDestinationId ||
          workspace?.storageProviderId != 'telegram') {
        throw StateError('The active library changed.');
      }
      return _galleryBytes(source, files[part], start, length, token);
    });
  }

  StorageProvider _providerFor(WorkspaceRecord value) {
    if (storageProviderFactory != null) return storageProviderFactory!(value);
    if (value.storageProviderId == 'telegram') {
      final chatId = int.tryParse(value.storageDestinationId ?? '');
      if (chatId == null || connections == null) {
        throw UnsupportedError('Reconnect this workspace’s Telegram account.');
      }
      return connections!.telegramProvider(
        value.id,
        chatId,
        segmentProbe: (path, digest, cancellation) {
          final tools = MediaToolchain(
            ffmpegPath: ffmpegPath,
            ffprobePath: ffprobePath,
          );
          final inspector =
              telegramVideoInspectorFactory?.call(tools) ??
              TelegramVideoInspector(tools: tools);
          return inspector.inspectSegment(path, digest, cancellation);
        },
      );
    }
    if (value.storageProviderId == 'nativeFolder') {
      if (!Platform.isIOS) {
        throw UnsupportedError(
          'This sharing destination belongs to an iPad Files bookmark. Choose a local workspace for this device.',
        );
      }
      return NativeFolderProvider(
        id: value.id,
        bookmarkId: value.storageDestinationId!,
        temporaryDirectory: Directory(p.join(support.path, 'folder-work')),
        operations: NativeFolderOperations(
          invoke: AppleRecordingEngine.folderInvoke,
          events: AppleRecordingEngine.nativeEvents,
        ),
      );
    }
    return LocalFolderProvider(
      id: value.id,
      root: Directory(value.destinationPath!),
    );
  }

  void _buildQueue() {
    final providers = <String, StorageProvider>{};
    for (final w in database!.workspaces) {
      if (sharingConfigured(w)) {
        try {
          providers[w.id] = _providerFor(w);
        } on UnsupportedError {
          /* Other-device bookmark remains unavailable, never rebound. */
        }
      }
    }
    transfers = TransferQueue(
      database: transferDatabase!,
      providers: providers,
      concurrency: 1,
      maximumPendingJobs: maximumPendingTransfers,
      localPathForIO: _managedSandboxPaths?.forIO,
      automaticUploadLimit: providers.values.any(usesTelegramStorage)
          ? 500000
          : null,
      bytesPerSecond: database!.readSetting('uploadBytesPerSecond') as int?,
    );
    _paceSharing();
    _sharingSnapshot = transfers!.jobs;
    _transferEvents = transfers!.changes.listen((jobs) {
      final previous = _sharingSnapshot;
      _sharingSnapshot = jobs;
      // Byte ticks update the visible progress row directly. Reconcile
      // imports, previews and gallery state on actual queue transitions.
      if (previous.length == jobs.length &&
          jobs.indexed.every((entry) {
            final before = previous[entry.$1], after = entry.$2;
            return before.id == after.id &&
                before.status == after.status &&
                before.attempts == after.attempts &&
                before.error == after.error &&
                before.nextAttemptUtc == after.nextAttemptUtc;
          }) &&
          jobs.any(
            (job) =>
                job.status == TransferStatus.uploading ||
                job.status == TransferStatus.downloading,
          )) {
        if (_editingDownloadJobIds.isNotEmpty) notifyListeners();
        return;
      }
      _notePreviewJobs(previous, jobs);
      _schedulePreviews();
      if (Platform.isIOS) {
        AppleRecordingEngine.setTransferActivity(
          appForeground &&
              jobs.any(
                (j) => {
                  TransferStatus.preparing,
                  TransferStatus.uploading,
                  TransferStatus.downloading,
                  TransferStatus.verifying,
                }.contains(j.status),
              ),
        ).catchError((Object _) {});
      }
      _reconcileTransferSnapshot(jobs);
      notifyListeners();
    });
    transfers!.setForeground(appForeground && _runtimeReady);
    transfers!.recoverInterrupted();
    if (connections?.telegram?.ready == true) {
      for (final w in database!.workspaces.where(
        (w) => w.storageProviderId == 'telegram',
      )) {
        transfers!.providerAvailable(w.id);
      }
    }

    _queueRebuilding = false;
    _schedulePreviews();
    _queueReadySegments();
    _track(_queueFinalManifests());
    if (!sharingPausedForCapture) transfers!.start();
  }

  Directory get recordingRoot {
    final configured = database?.readSetting('recordingDirectory');
    return Directory(
      Platform.isWindows && configured is String && p.isAbsolute(configured)
          ? configured
          : p.join(support.path, 'recordings'),
    );
  }

  List<Directory> get recordingRoots => {
    p.join(support.path, 'recordings'),
    recordingRoot.path,
    ...((database?.readSetting('recordingRoots') as List?)
            ?.whereType<String>() ??
        const <String>[]),
  }.where(p.isAbsolute).map(Directory.new).toList();

  Future<void> chooseRecordingDirectory(String directory) async {
    if (!Platform.isWindows) {
      throw UnsupportedError(
        'Recording folders are managed through Files on iPad.',
      );
    }
    if (recording || broadcastHealth.active || busy || exportPhase != null) {
      throw StateError(
        'Finish recording, streaming and editing exports before changing the recording folder.',
      );
    }
    final engine = recorder?.engine;
    if (engine is! WindowsRecordingEngine) {
      throw StateError('Connect the recording engine first.');
    }
    final root = Directory(p.absolute(directory));
    await root.create(recursive: true);
    final resolved = await root.resolveSymbolicLinks();
    await engine.changeRecordingDirectory(Directory(p.join(resolved, 'obs')));
    final previousRoots = recordingRoots.map((d) => d.path).toSet();
    database!.writeSetting(
      'recordingRoots',
      {...previousRoots, resolved}.toList(),
    );
    database!.writeSetting('recordingDirectory', resolved);
    await database!.recoverManifests(Directory(resolved));
    notice =
        'New recordings will save to your selected folder. Existing footage remains in place.';
    notifyListeners();
  }

  int get segmentSeconds =>
      database?.readSetting('segmentSeconds') as int? ?? 300;
  Future<void> setSegmentDuration(int seconds) async {
    if (![60, 120, 300].contains(seconds)) {
      throw ArgumentError('Choose one, two or five minutes.');
    }
    if (recording || broadcastHealth.active) {
      throw StateError(
        'Stop recording and streaming before changing segment duration.',
      );
    }
    final engine = recorder?.engine;
    if (engine is WindowsRecordingEngine) {
      await engine.setSegmentDuration(Duration(seconds: seconds));
    }
    if (engine is AppleRecordingEngine) {
      engine.setSegmentDuration(Duration(seconds: seconds));
    }
    database!.writeSetting('segmentSeconds', seconds);
    notifyListeners();
  }

  Future<CaptureSource> sourceDetails(CaptureSource source) async {
    final engine = recorder?.engine;
    if (engine is! WindowsRecordingEngine ||
        source.kind != SourceKind.captureCard) {
      return source;
    }
    if (_sourceConfiguring || _sourceInspecting) {
      throw StateError('Wait for your selected source to finish connecting.');
    }
    final previousBusy = busy;
    busy = true;
    _sourceInspecting = true;
    previewBytes = null;
    notifyListeners();
    late final CaptureSource detailed;
    try {
      detailed = await engine.sourceDetails(source);
    } finally {
      _sourceInspecting = false;
      busy = previousBusy;
      notifyListeners();
    }
    if (detailed.formats.isEmpty) {
      throw StateError(
        'This capture device has no supported recording mode. Check its connection or choose another device.',
      );
    }
    sources = [
      for (final value in sources) value.id == detailed.id ? detailed : value,
    ];
    return detailed;
  }

  Future<void> prepareEquipment() async {
    if (busy || recording) return;
    final engine = recorder?.engine;
    if (engine is! WindowsRecordingEngine) {
      await reconnect();
      return;
    }
    busy = true;
    error = null;
    notifyListeners();
    try {
      await engine.managed.prepare(
        recordingDirectory: p.join(recordingRoot.path, 'obs'),
        onStep: (step) {
          notice = step;
          notifyListeners();
        },
      );
      await reconnect();
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> reconnect() {
    final pending = _reconnectWork;
    if (pending != null) return pending;
    late final Future<void> work;
    work = _performReconnect().whenComplete(() {
      if (identical(_reconnectWork, work)) _reconnectWork = null;
    });
    _reconnectWork = work;
    return work;
  }

  Future<void> _performReconnect() async {
    error = null;
    try {
      await recorder!.recover();
      _syncGameplayHold();
      if (recorder!.state.recording || recorder!.state.streaming) {
        _restoreActiveRecordingAssociation();
        final engine = recorder!.engine;
        if (engine is WindowsRecordingEngine) {
          recorder!.source = engine.recoveredSource;
          format = engine.recoveredOutputFormat;
          fps = engine.recoveredFrameRate;
        }
        notice = recorder!.state.recording
            ? 'The recording engine is still recording. Your footage was not stopped when the interface closed.'
            : 'Your livestream is still running. The interface reconnected without stopping it.';
      } else {
        await refreshSources();
      }
    } catch (e) {
      error = messageFor(e);
    }
    if (phase != CapturePhase.disconnected) await _connectBroadcast();
    notifyListeners();
  }

  void _restoreActiveRecordingAssociation() {
    final engine = recorder?.engine;
    final confirmed = engine is RecordingRecoveryEngine
        ? (engine as RecordingRecoveryEngine).currentRecordingId
        : null;
    final stored = confirmed == null ? null : database!.recording(confirmed);
    if (confirmed != null &&
        stored != null &&
        recorder!.state.recording &&
        {'interrupted', 'completed'}.contains(stored.status) &&
        !stored.captureComplete &&
        stored.expectedSegmentCount == null) {
      database!.resumeConfirmedRecording(confirmed);
    }
    activeRecordingId =
        confirmed != null &&
            database!.recording(confirmed)?.status == 'recording'
        ? confirmed
        : null;
  }

  Future<void> _connectBroadcast() async {
    if (broadcast != null) return;
    final engine = recorder?.engine;
    if (engine is WindowsRecordingEngine) {
      final session = WindowsBroadcastSession(
        engine.broadcastClient,
        Directory(p.join(support.path, 'secrets')),
        composition: engine.composition,
        onError: (e) {
          error =
              'The livestream connection needs attention. Local recording continues.';
          notifyListeners();
        },
      );
      broadcast = session;
      await session.monitor();
    } else if (engine is AppleRecordingEngine) {
      broadcast = AppleBroadcastSession(
        engine.events.map((e) => {'type': e.type, ...e.data}),
      );
    } else {
      return;
    }
    _broadcastChanges = broadcast!.changes.listen((value) {
      final wasActive = broadcastHealth.active;
      broadcastHealth = value;
      if (value.active != wasActive) {
        if (value.active) {
          _track(_restartOverlayFeeds());
        } else {
          _overlayFeeds?.stop();
        }
      }
      _paceSharing(sample: true);
      notifyListeners();
    });
    broadcastHealth = await broadcast!.snapshot();
    _paceSharing();
    final stored = database!.readSetting('streamDestination');
    if (stored is Map) {
      broadcastDestinationId = stored['id'] as String?;
      broadcastDestinationName = stored['name'] as String?;
      if (broadcastDestinationId != null) {
        try {
          await broadcast!.restore(broadcastDestinationId!);
        } catch (_) {
          notice = 'Your stream credentials need to be configured again.';
        }
      }
    }
  }

  Future<void> _retryMovedManifest(
    WorkspaceRecord owner,
    TransferJob job,
  ) async {
    final marker = 'repairedManifestPath.${job.id}';
    if (database!.readSetting(marker) == true || !sharingConfigured(owner)) {
      return;
    }
    final file = File(job.localPath);
    try {
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
              FileSystemEntityType.file ||
          await file.length() > 256 * 1024) {
        return;
      }
      final manifest = RecordingFinalManifest.verifiedCopy(
        path: file.path,
        key: job.remoteKey,
        metadata: job.metadata,
        digest: await sha256File(file),
        bytes: await file.length(),
      );
      if (manifest == null ||
          job.id != 'manifest-${manifest.id}' ||
          _shuttingDown) {
        return;
      }
      final id = manifest.id;
      final snapshot = database!.readSetting('sharing.$id');
      if (database!.recording(id)?.workspaceId != owner.id ||
          !database!.recordingMediaComplete(id) ||
          snapshot is! Map ||
          snapshot['autoShare'] != true ||
          snapshot['storageProviderId'] != owner.storageProviderId ||
          snapshot['storageDestinationId'] != owner.storageDestinationId ||
          snapshot['destinationPath'] != owner.destinationPath ||
          transferDatabase!.get(job.id)?.status != TransferStatus.failed) {
        return;
      }
      final parts = database!.segments(id);
      if (parts.length != manifest.expectedSegments.length) return;
      for (var i = 0; i < parts.length; i++) {
        if (jsonEncode(
              ExpectedRemoteSegment.fromJson(parts[i].toJson()).toJson(),
            ) !=
            jsonEncode(manifest.expectedSegments[i].toJson())) {
          return;
        }
      }
      transfers!.resume(job.id);
      database!.writeSetting(marker, true);
    } on FileSystemException {
      return;
    } on FormatException {
      return;
    }
  }

  // After restoring a channel or repairing a sandbox path, retry a failed
  // file read if the local recording still matches the queued upload.
  Future<void> _retryRestoredSegments(
    WorkspaceRecord owner, {
    required bool restoredOwner,
  }) async {
    for (final job in jobs) {
      if (_shuttingDown ||
          transferDatabase!.pendingCount >= maximumPendingTransfers) {
        return;
      }
      if (job.providerId == owner.id &&
          job.direction == TransferDirection.upload &&
          job.status == TransferStatus.failed &&
          job.error?.startsWith('Choose this moved local file again') == true) {
        if (job.metadata['kind'] == 'recordingManifest') {
          await _retryMovedManifest(owner, job);
        } else if (job.metadata['studioClips'] is Map &&
            sharingConfigured(owner)) {
          final digest = sha256
              .convert(utf8.encode(jsonEncode(job.metadata['studioClips'])))
              .toString();
          final marker = 'repairedClips.$digest';
          if (job.localPath != _clipPath(digest) ||
              database!.readSetting(marker) == true) {
            continue;
          }
          try {
            final f = File(job.localPath);
            if (verifiedHighlightBatch(
                  path: f.path,
                  key: job.remoteKey,
                  metadata: job.metadata,
                  digest: digest,
                  bytes: await f.length(),
                ) &&
                await sha256File(f) == digest &&
                !_shuttingDown &&
                transferDatabase!.get(job.id)?.status ==
                    TransferStatus.failed) {
              transfers!.resume(job.id);
              database!.writeSetting(marker, true);
            }
          } on FileSystemException {
            continue;
          }
        }
        continue;
      }
      final segment = job.metadata['segment'];
      if (job.providerId != owner.id ||
          job.direction != TransferDirection.upload ||
          job.status != TransferStatus.failed ||
          !const {
            'The file or sharing drive is unavailable. Check the drive and available space.',
            'Telegram could not access the local file. Check storage and permissions.',
          }.contains(job.error) ||
          segment is! Map ||
          segment['recordingId'] is! String) {
        continue;
      }
      final marker = 'repairedUploadPath.${job.id}';
      final telegramReadFailure =
          job.error?.startsWith('Telegram could not access') == true;
      if (!restoredOwner &&
          ((!telegramReadFailure && job.storedLocalPath == job.localPath) ||
              database!.readSetting(marker) == true)) {
        continue;
      }
      final id = segment['recordingId'] as String;
      if (database!.recording(id)?.workspaceId != owner.id) continue;
      final part = database!
          .segments(id)
          .where((s) => s.id == job.id)
          .firstOrNull;
      if (part == null ||
          part.path != job.localPath ||
          part.sizeBytes != segment['sizeBytes'] ||
          part.sha256 != segment['sha256']) {
        continue;
      }
      try {
        if (await sha256File(File(part.path)) == part.sha256 &&
            !_shuttingDown &&
            transferDatabase!.get(job.id)?.status == TransferStatus.failed) {
          transfers!.resume(job.id);
          database!.writeSetting(marker, true);
        }
      } on FileSystemException {
        // Leave unavailable originals in Transfers for a manual retry.
      }
    }
  }

  // Older builds created a new workspace even when the selected channel
  // had not changed. Only redirect empty duplicates with one unambiguous
  // owner. Never move footage, change sharing consent or rebind a job.
  WorkspaceRecord _telegramRecordingOwner(WorkspaceRecord selected) {
    if (selected.storageProviderId != 'telegram' ||
        selected.storageDestinationId == null ||
        database!.recordings(workspaceId: selected.id).isNotEmpty ||
        transferDatabase!.list().any((j) => j.providerId == selected.id) ||
        _sharedVideoRows().any((r) => r['workspaceId'] == selected.id)) {
      return selected;
    }
    final owners = database!.workspaces
        .where(
          (w) =>
              w.storageProviderId == 'telegram' &&
              w.storageDestinationId == selected.storageDestinationId &&
              database!.recordings(workspaceId: w.id).isNotEmpty,
        )
        .toList();
    return owners.length == 1 && owners.single.autoShare == selected.autoShare
        ? owners.single
        : selected;
  }

  Future<void> selectTelegramDestination(
    TelegramDestination destination,
  ) async {
    final account = connections?.telegram;
    if (account == null || !account.ready) {
      throw StateError('Connect your Telegram account first.');
    }
    final checked = await account.privateDestination(destination.chatId);
    if (!checked.canPost) {
      throw StateError(
        'Choose a private destination where you can share files.',
      );
    }
    final previous = workspace!;
    if (previous.storageProviderId == 'telegram' &&
        previous.storageDestinationId == checked.destinationId) {
      final owner = _telegramRecordingOwner(previous);
      database!.writeSetting(
        workspaceSettingKey('telegramTitle', owner.id),
        checked.title,
      );
      await selectWorkspace(owner);
      return;
    }
    final occupied =
        database!.recordings(workspaceId: previous.id).isNotEmpty ||
        jobs.any(
          (j) =>
              j.providerId == previous.id &&
              j.status != TransferStatus.cancelled,
        );
    final next = occupied
        ? WorkspaceRecord(
            id: const Uuid().v4(),
            name: checked.title,
            timeZone: previous.timeZone,
            storageProviderId: 'telegram',
            storageDestinationId: checked.destinationId,
          )
        : previous.copyWith(
            name: checked.title,
            storageProviderId: 'telegram',
            storageDestinationId: checked.destinationId,
            clearDestinationPath: true,
            autoShare: false,
          );
    await saveWorkspace(next);
    database!.writeSetting(
      workspaceSettingKey('telegramTitle', next.id),
      checked.title,
    );
    notice =
        'Private Telegram destination selected. Enable automatic sharing in this workspace when you are ready.';
    notifyListeners();
    _track(synchronizeLibrary());
  }

  Future<void> importStreamConnection(
    StreamPlatform platform, {
    String? broadcastId,
  }) async {
    final client = connections?.service(platform);
    if (client?.account == null) {
      throw StateError('Connect your streaming account first.');
    }
    final ingest = await client!.ingest(broadcastId: broadcastId);
    final endpoint =
        ingest.rtmpsEndpoint ??
        Uri.parse(
          platform == StreamPlatform.twitch
              ? 'rtmps://ingest.global-contribute.live-video.net/app'
              : 'rtmps://a.rtmps.youtube.com/live2',
        );
    await configureBroadcast(
      name: client.account!.displayName,
      platform: platform.name,
      endpoint: endpoint.toString(),
      key: ingest.streamKey,
    );
    database!.writeSetting('streamBroadcast.${platform.name}', broadcastId);
    notice =
        'Your account streaming connection is ready. The platform still controls streaming eligibility.';
    notifyListeners();
  }

  Future<void> configureBroadcast({
    required String name,
    required String platform,
    required String endpoint,
    required String key,
  }) async {
    if (streamingBusy) {
      throw StateError('Wait for the streaming control to finish.');
    }
    if (broadcastHealth.active) {
      throw StateError('Stop streaming before changing the destination.');
    }
    await _connectBroadcast();
    if (broadcast == null) {
      throw StateError('Connect your recording equipment first.');
    }
    broadcastHealth = await _actualBroadcastHealth();
    _paceSharing();
    notifyListeners();
    if (broadcastHealth.active) {
      throw StateError('Stop streaming before changing the destination.');
    }
    final id = broadcastDestinationId ?? const Uuid().v4();
    final destination = BroadcastDestination(
      id: id,
      name: name,
      platform: platform,
      endpoint: Uri.parse(endpoint.trim()),
    );
    await broadcast!.configure(destination, key);
    broadcastDestinationId = id;
    broadcastDestinationName = name;
    database!.writeSetting('streamDestination', {
      'id': id,
      'name': name,
      'platform': platform,
    });
    notifyListeners();
  }

  Future<void> toggleBroadcast() async {
    if (streamingBusy) return;
    final requestedStop = broadcastHealth.active;
    if (!requestedStop) {
      if (busy || _sourceConfiguring || _sourceInspecting) {
        throw StateError(
          'Wait for your equipment check to finish before going live.',
        );
      }
      if (_preparingFinishedMedia) {
        throw StateError(
          'Finish preparing the shared video before going live.',
        );
      }
    }
    if (exportPhase != null && !requestedStop) {
      throw StateError(
        'Finish or cancel the editing export before going live.',
      );
    }
    streamingBusy = true;
    notifyListeners();
    try {
      if (!requestedStop) await _cancelEditingRecovery();
      await _connectBroadcast();
      if (broadcast == null || broadcastDestinationId == null) {
        throw StateError(
          'Choose your streaming destination in Settings first.',
        );
      }
      broadcastHealth = await _actualBroadcastHealth();
      if (broadcastHealth.active != requestedStop) {
        notice = broadcastHealth.active
            ? 'Your livestream is already running. Its state was recovered without starting or stopping it.'
            : 'Your livestream had already stopped. No new stream was started.';
        return;
      }
      if (requestedStop) {
        await broadcast!.stop();
      } else {
        if (recorder?.source == null) {
          throw StateError('Choose your gameplay source first.');
        }
        await _restoreOverlaySecrets();
        if (overlayLayers.isNotEmpty) {
          await _applyOverlayLayers(overlayLayers, persist: false);
        }
        broadcastHealth = const BroadcastHealth(
          phase: 'connecting',
          active: true,
        );
        _paceSharing();
        await broadcast!.start();
        await _restartOverlayFeeds();
      }
      broadcastHealth = await _actualBroadcastHealth();
    } finally {
      try {
        if (broadcast != null) broadcastHealth = await _actualBroadcastHealth();
      } catch (_) {
        // Preserve the conservative active/connecting state after an ambiguous acknowledgement.
      }
      _paceSharing();
      if (!broadcastHealth.active) _overlayFeeds?.stop();
      streamingBusy = false;
      notifyListeners();
    }
  }

  Future<BroadcastHealth> _actualBroadcastHealth() async {
    final session = broadcast;
    if (session == null) {
      return const BroadcastHealth(phase: 'stopped', active: false);
    }
    final health = await session.snapshot();
    final native = await recorder?.engine.snapshot();
    if (native?.streaming == true && !health.active) {
      return const BroadcastHealth(phase: 'live', active: true);
    }
    return health;
  }

  void setBandwidthLimit(int? bytesPerSecond) {
    transfers!.setBandwidthLimit(bytesPerSecond);
    database!.writeSetting('uploadBytesPerSecond', bytesPerSecond);
    _paceSharing();
    notifyListeners();
  }

  Future<void> closeIdleEngine() async {
    final engine = recorder?.engine;
    if (engine is! WindowsRecordingEngine) return;
    if (recording || broadcastHealth.active || streamingBusy || busy) {
      throw StateError(
        'Stop recording and streaming before closing the recording engine.',
      );
    }
    busy = true;
    notifyListeners();
    try {
      await _pendingSegments;
      await _broadcastChanges?.cancel();
      await broadcast?.dispose();
      broadcast = null;
      if (!await engine.closeIfIdle()) {
        throw StateError(
          'OBS did not close. Check for a recording, stream or open dialog in OBS, then try again.',
        );
      }
      await _engineEvents?.cancel();
      await recorder!.dispose();
      await _bindEngine(_createEngine());
      previewBytes = null;
      audioMeters = [];
      audioEnabled.updateAll((key, value) => false);
      notice = 'Recording engine closed safely.';
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> setForeground(bool foreground) async {
    if (_shuttingDown) return;
    appForeground = foreground;
    _schedulePreviews();
    // Transfer policy must change immediately, before an optional account or
    // native presence request can wait for the network or fail.
    transfers?.setForeground(foreground && _runtimeReady);
    if (foreground) {
      _ensureTelegramProfile();
      _track(connections?.validateSessions() ?? Future<void>.value());
    }
    final work = <Future<void>>[];
    final telegram = connections?.telegram;
    if (telegram != null) {
      work.add(
        telegram.setForeground(foreground).catchError((Object _) {
          if (!_shuttingDown && appForeground == foreground) {
            notice =
                'Telegram could not update its connection. Recording and queued sharing remain safe.';
            notifyListeners();
          }
        }),
      );
    }
    if (Platform.isIOS) {
      work.add(
        AppleRecordingEngine.setTransferActivity(
          foreground &&
              jobs.any(
                (j) => {
                  TransferStatus.preparing,
                  TransferStatus.uploading,
                  TransferStatus.downloading,
                  TransferStatus.verifying,
                }.contains(j.status),
              ),
        ).catchError((Object _) {
          if (!_shuttingDown && appForeground == foreground) {
            error =
                'The device could not update foreground transfer activity. Reopen the app to check pending sharing.';
            notifyListeners();
          }
        }),
      );
    }
    await Future.wait(work);
  }

  Future<void> refreshSources() async {
    if (_refreshingSources || _sourceConfiguring || _sourceInspecting) {
      throw StateError('Wait for your equipment check to finish.');
    }
    if (recording ||
        broadcastHealth.active ||
        recorder?.state.streaming == true) {
      throw StateError(
        'Stop recording and streaming before changing equipment.',
      );
    }
    final previousBusy = busy;
    busy = true;
    _refreshingSources = true;
    recorder!.source = null;
    format = null;
    fps = null;
    previewBytes = null;
    notifyListeners();
    try {
      await setSegmentDuration(segmentSeconds);
      final selectedQuality =
          database!.readSetting('recordingQuality') as String?;
      if (selectedQuality != null) {
        try {
          await setQuality(selectedQuality);
        } catch (_) {
          notice = 'Your saved recording quality needs to be selected again.';
        }
      }
      sources = await recorder!.engine.sources(
        includeTestCameras: includeTestCamera,
      );
      final remembered = database!.readSetting('sourceId') as String?;
      var match = sources.where((s) => s.id == remembered).firstOrNull;
      if (match != null) {
        match = await sourceDetails(match);
        final formatIndex = database!.readSetting('formatIndex') as int?;
        final savedFormat = database!.readSetting('captureFormat');
        final f = match.formats
            .where(
              (f) =>
                  f.index == formatIndex &&
                  (savedFormat is! Map ||
                      (savedFormat['width'] == f.width &&
                          savedFormat['height'] == f.height &&
                          (savedFormat['stableId'] == null ||
                              savedFormat['stableId'] == f.stableId))),
            )
            .firstOrNull;
        final rate = database!.readSetting('fps') as num?;
        // Never select a different camera/source/format as an implicit fallback.
        // Windows restores its own per-slot selections below. Replaying an
        // older route here would replace the current mic and undo its mute.
        if (recorder!.engine is! WindowsRecordingEngine) {
          final rememberedAudio = database!.readSetting('audioInputId');
          final availableAudio = await audioInputs();
          final selectedAudio = availableAudio
              .where((input) => input.id == rememberedAudio)
              .firstOrNull;
          if (selectedAudio != null) await selectAudioInput(selectedAudio);
        }
        if (match.formats.isEmpty ||
            (f != null &&
                rate != null &&
                f.frameRates.contains(rate.toDouble()))) {
          await selectSource(match, selectedFormat: f, rate: rate?.toDouble());
        } else {
          notice =
              'Your previous capture format is unavailable. Choose a supported format.';
        }
      } else if (remembered != null) {
        recorder!.source = null;
        format = null;
        fps = null;
        previewBytes = null;
        notice =
            'Your previous video source is unavailable. Choose a replacement.';
      }
      final engine = recorder?.engine;
      if (engine is WindowsRecordingEngine) {
        for (final slot in [
          'game',
          'microphone',
          'voiceChat',
          'additional1',
          'additional2',
        ]) {
          final saved = database!.readSetting('audio.$slot');
          if (saved is! Map) continue;
          if (slot == 'game' &&
              saved['videoSourceId'] != recorder?.source?.id) {
            continue;
          }
          if (slot == 'game' &&
              (saved['id'] as String? ?? '').startsWith('hdmi:')) {
            continue;
          }
          final choices = await audioChoices(slot);
          final match = choices
              .where((c) => c['id'] == saved['id'])
              .firstOrNull;
          if (match == null) {
            notice =
                'Your selected audio source is unavailable. Choose a replacement.';
            continue;
          }
          if (saved['enabled'] == false && slot != 'game') {
            // Never persist an intermediate enabled state or briefly unmute
            // a private input while reconnecting.
            await engine.restoreMutedAudio(match['id'] as String);
            audioNames[slot] = match['name'] as String;
            audioEnabled[slot] = false;
          } else {
            await chooseAudio(slot, match);
            if (saved['enabled'] == false) await enableAudio(slot, false);
          }
        }
        final processing = database!.readSetting('audioProcessing');
        if (processing is Map) {
          await engine.processAudio(
            duck: processing['duck'] == true,
            noiseSuppression: processing['noiseSuppression'] == true,
            gameGainDb: (processing['gameGainDb'] as num?)?.toDouble() ?? -9,
            microphoneGainDb:
                (processing['microphoneGainDb'] as num?)?.toDouble() ?? -3,
            voiceGainDb: (processing['voiceGainDb'] as num?)?.toDouble() ?? -3,
          );
        }
      }
      notifyListeners();
    } finally {
      _refreshingSources = false;
      busy = previousBusy;
      notifyListeners();
    }
  }

  Future<List<Map<String, dynamic>>> audioChoices(String slot) async {
    final engine = recorder?.engine;
    if (engine is! WindowsRecordingEngine) return [];
    return engine.audioChoices(slot);
  }

  Future<void> chooseAudio(String slot, Map<String, dynamic> choice) async {
    final engine = recorder?.engine;
    if (engine is! WindowsRecordingEngine) {
      throw UnsupportedError(
        'Individual app audio capture is available on Windows.',
      );
    }
    await engine.chooseAudio(choice['id'] as String);
    audioNames[slot] = choice['name'] as String;
    audioEnabled[slot] = true;
    database!.writeSetting('audio.$slot', {
      'id': choice['id'],
      'name': choice['name'],
      'enabled': true,
      if (slot == 'game') 'videoSourceId': recorder?.source?.id,
    });
    notifyListeners();
  }

  Future<void> enableAudio(String slot, bool enabled) async {
    final engine = recorder?.engine;
    if (engine is! WindowsRecordingEngine) return;
    await engine.setAudioEnabled(slot, enabled);
    audioEnabled[slot] = enabled;
    final saved = database!.readSetting('audio.$slot');
    if (saved is Map) {
      database!.writeSetting('audio.$slot', {...saved, 'enabled': enabled});
    }
    notifyListeners();
  }

  Future<void> setAudioProcessing({
    required bool duck,
    required bool noiseSuppression,
    double? microphoneGainDb,
    double? voiceGainDb,
    double? gameGainDb,
  }) async {
    final engine = recorder?.engine;
    if (engine is! WindowsRecordingEngine) return;
    final saved = database!.readSetting('audioProcessing') as Map? ?? const {};
    final microphone =
        microphoneGainDb ??
        (saved['microphoneGainDb'] as num?)?.toDouble() ??
        -3;
    final voice =
        voiceGainDb ?? (saved['voiceGainDb'] as num?)?.toDouble() ?? -3;
    final game = gameGainDb ?? (saved['gameGainDb'] as num?)?.toDouble() ?? -9;
    await engine.processAudio(
      duck: duck,
      noiseSuppression: noiseSuppression,
      microphoneGainDb: microphone,
      voiceGainDb: voice,
      gameGainDb: game,
    );
    database!.writeSetting('audioProcessing', {
      'duck': duck,
      'noiseSuppression': noiseSuppression,
      'microphoneGainDb': microphone,
      'voiceGainDb': voice,
      'gameGainDb': game,
    });
    notifyListeners();
  }

  Future<List<String>> qualityChoices() async {
    final engine = recorder?.engine;
    return engine is WindowsRecordingEngine
        ? await engine.qualityChoices()
        : ['standard', 'high', 'best'];
  }

  Future<void> setQuality(String value) async {
    if (recording || broadcastHealth.active) {
      throw StateError('Stop recording and streaming before changing quality.');
    }
    final engine = recorder?.engine;
    if (engine is WindowsRecordingEngine) {
      await engine.setQuality(value);
    } else if (engine is AppleRecordingEngine) {
      await engine.setQuality(value);
    }
    recordingQuality = value;
    database!.writeSetting('recordingQuality', value);
    notifyListeners();
  }

  Future<List<CaptureAudioInput>> audioInputs() async {
    final engine = recorder?.engine;
    return engine is AudioInputEngine
        ? await (engine as AudioInputEngine).audioInputs()
        : [];
  }

  Future<void> selectAudioInput(CaptureAudioInput input) async {
    final engine = recorder?.engine;
    if (engine is! AudioInputEngine) {
      throw UnsupportedError('Audio route selection is unavailable.');
    }
    if (engine is WindowsRecordingEngine) {
      await chooseAudio('microphone', {'id': input.id, 'name': input.name});
      return;
    } else {
      await (engine as AudioInputEngine).selectAudioInput(input);
      audioNames['game'] = input.name;
      audioEnabled['game'] = true;
      notifyListeners();
    }
    database!.writeSetting('audioInputId', input.id);
  }

  Future<void> selectSource(
    CaptureSource source, {
    CaptureFormat? selectedFormat,
    double? rate,
  }) async {
    if (_sourceConfiguring) {
      throw StateError('Wait for your selected source to finish connecting.');
    }
    final previousBusy = busy;
    busy = true;
    _sourceConfiguring = true;
    previewBytes = null;
    final engine = recorder!.engine;
    if (engine is AppleRecordingEngine) audioMeters = [];
    notifyListeners();
    try {
      await recorder!.select(source, format: selectedFormat, fps: rate);
      format = selectedFormat;
      fps = rate;
      database!.writeSetting('sourceId', source.id);
      database!.writeSetting('formatIndex', selectedFormat?.index);
      database!.writeSetting('fps', rate);
      database!.writeSetting(
        'captureFormat',
        selectedFormat == null
            ? null
            : {
                'width': selectedFormat.width,
                'height': selectedFormat.height,
                'stableId': selectedFormat.stableId,
              },
      );
      error = null;
    } finally {
      if (engine is AppleRecordingEngine) {
        engine.diagnostics = {
          ...engine.diagnostics,
          'videoSignalReady': false,
          'audioSignalReady': false,
        };
      }
      _sourceConfiguring = false;
      busy = previousBusy;
      notifyListeners();
    }
  }

  Future<void> start() async {
    if (busy ||
        streamingBusy ||
        workspace == null ||
        exportPhase != null ||
        _preparingFinishedMedia) {
      return;
    }
    busy = true;
    error = null;
    notifyListeners();
    final id = const Uuid().v4();
    try {
      await _cancelEditingRecovery();
      final actual = await recorder!.engine.snapshot();
      if (actual.recording) {
        await recorder!.recover();
        _restoreActiveRecordingAssociation();
        notice =
            'Your existing recording is still running. No new recording was started.';
        return;
      }
      if (finalizingCapture) {
        throw StateError(
          'Your last recording is still saving. Wait a moment before starting another.',
        );
      }
      final source = recorder!.source;
      if (source == null) throw StateError('Choose your video source first.');
      if (recorder!.engine is AppleRecordingEngine &&
          (recorder!.engine as AppleRecordingEngine)
                  .diagnostics['videoSignalReady'] !=
              true) {
        throw StateError(
          'Waiting for your selected video source. Check its connection and preview before recording.',
        );
      }
      if ((Platform.isIOS || Platform.isWindows) &&
          availableBytes != null &&
          availableBytes! < forecastSpaceNeeded) {
        throw StateError(
          'There isn’t room to save another recording part safely. Clear some downloads or free space on this device.',
        );
      }
      // Windows final segments require the verified validator/remuxer before any
      // recording is offered. Never record knowing sharing cannot validate it.
      if (Platform.isWindows &&
          (!await File(ffmpegPath).exists() ||
              !await File(ffprobePath).exists())) {
        throw StateError(
          'Media tools are missing. Complete the Windows installation before recording.',
        );
      }
      final startUtc = DateTime.now().toUtc();
      final location =
          tz.timeZoneDatabase.locations[workspace!.timeZone] ?? tz.UTC;
      database!.beginRecording(
        RecordingRecord(
          id: id,
          workspaceId: workspace!.id,
          creatorName: creatorName,
          creatorId: identity?.participantId,
          deviceId: identity?.deviceId,
          sourceName: source.name,
          startUtc: startUtc,
          width: format?.width ?? 1920,
          height: format?.height ?? 1080,
          fps: fps ?? 60,
        ),
        defaultTitleDate: tz.TZDateTime.from(startUtc, location),
      );
      database!.writeSetting('sharing.$id', {
        'autoShare': workspace!.autoShare,
        'destinationPath': workspace!.destinationPath,
        'storageProviderId': workspace!.storageProviderId,
        'storageDestinationId': workspace!.storageDestinationId,
      });
      activeRecordingId = id;
      if (waitUntilStopped) _capturePressure('gameplay', true);
      if (voiceTrial) discordVoice.prepareGame(id);
      await recorder!.start(id);
      if (voiceTrial) discordVoice.gameStarted();
      notice = _recordingStartedNotice;
    } catch (e) {
      // An ambiguous engine acknowledgement may still represent active capture.
      final actual = await recorder!.engine.snapshot().catchError(
        (_) => const EngineSnapshot(),
      );
      if (actual.recording) {
        _restoreActiveRecordingAssociation();
      }
      if ((!actual.recording || activeRecordingId != id) &&
          database!.recording(id) != null) {
        database!.finishRecording(
          id,
          endUtc: DateTime.now().toUtc(),
          status: 'failed',
        );
      }
      if (actual.recording) {
        try {
          await recorder!.recover();
          _restoreActiveRecordingAssociation();
        } catch (_) {}
      } else {
        activeRecordingId = null;
      }
      error = messageFor(e);
    } finally {
      _syncGameplayHold();
      busy = false;
      notifyListeners();
    }
  }

  Future<void> stop() async {
    if (busy) return;
    if (voiceTrial) discordVoice.gameStopped();
    final id = activeRecordingId;
    _stoppingRecording = true;
    busy = true;
    notifyListeners();
    try {
      await recorder!.stop();
      // Native finalisation may complete after Stop returns; segment events keep
      // their recording association until a later start. No success claim yet.
      if (id != null) {
        final current = database!.recording(id);
        if (current != null &&
            current.status == 'recording' &&
            !current.captureComplete) {
          database!.finishRecording(
            id,
            endUtc: database!.segments(id).isEmpty
                ? DateTime.now().toUtc()
                : current.startUtc.add(
                    Duration(
                      microseconds: database!.segments(id).last.endOffsetUs,
                    ),
                  ),
            status: 'interrupted',
          );
        }
      }
      notice = Platform.isIOS
          ? 'Recording stopped. Keep Studio open while your video is saved.'
          : 'Recording stopped. Finalising and validating footage.';
    } catch (e) {
      error = messageFor(e);
    } finally {
      _syncGameplayHold();
      busy = false;
      _stoppingRecording = false;
      notifyListeners();
    }
  }

  final Set<String> _recordingsAwaitingTitle = {};
  Future<void> stopAndNameRecording(
    Future<String?> Function(RecordingRecord) chooseTitle,
  ) async {
    if (busy) return;
    final id = activeRecordingId;
    if (id != null && !_recordingsAwaitingTitle.add(id)) return;
    try {
      await stop();
      if (id == null || phase != CapturePhase.ready || _shuttingDown) return;
      final recording = database!.recording(id);
      if (recording == null) return;
      final title = (await chooseTitle(recording))?.trim();
      if (!_shuttingDown &&
          title != null &&
          title.isNotEmpty &&
          title != recording.displayTitle) {
        database!.renameRecording(recording.id, title);
        notifyListeners();
      }
    } finally {
      if (id != null && _recordingsAwaitingTitle.remove(id) && !_shuttingDown) {
        await _queueFinalManifests();
      }
    }
  }

  Future<void> _refresh() async {
    _paceSharing();
    if (voiceTrial && phase == CapturePhase.disconnected) {
      discordVoice.gameStopped();
    }
    if (!busy && !recording && sharingPausedForCapture) {
      _syncGameplayHold();
    }
    if (recorder == null || busy || phase == CapturePhase.disconnected) return;
    try {
      recorder!.state = await recorder!.engine.snapshot();
      _syncGameplayHold();
      if (_meterClock.elapsedMilliseconds - _lastAudioSample > 1000) {
        audioMeters = [];
      }
      final engine = recorder!.engine;
      if (engine is AppleRecordingEngine) {
        availableBytes = (engine.diagnostics['availableBytes'] as num?)
            ?.toInt();
        final bitrate = engine.diagnostics['targetVideoBitrate'] as num?;
        estimatedCapacitySeconds =
            availableBytes != null && bitrate != null && bitrate > 0
            ? math.max(0, availableBytes! - 3000000000) *
                  8 /
                  ((bitrate + 192000) * 2)
            : null;
        _capturePressure(
          'disk',
          availableBytes != null && availableBytes! < 3600000000,
        );
        _capturePressure(
          'thermal',
          (engine.diagnostics['thermalState'] as num? ?? 0) >= 2,
        );
      }
      if (voiceTrial && !recorder!.state.recording) discordVoice.gameStopped();
      if (phase == CapturePhase.interrupted) {
        await reconnect();
      }
      if (phase == CapturePhase.recording && !recorder!.state.recording) {
        notice = 'Recording was interrupted. Completed footage has been kept.';
        await reconnect();
      }
      notifyListeners();
    } catch (e) {
      error =
          'The recording engine is not responding. Reconnect to check whether it is still recording.';
      notifyListeners();
    }
  }

  Future<void> _onEngineEvent(EngineEvent event) async {
    final data = event.data;
    // A cold OBS start can outlast the first connection attempt. Its socket
    // retries independently, before source and audio managers exist.
    if (event.type == 'Connected' &&
        phase == CapturePhase.disconnected &&
        _reconnectWork == null &&
        !_shuttingDown) {
      await reconnect();
      return;
    }
    if (event.type == 'engineConnectionLost') {
      if (voiceTrial) discordVoice.gameStopped();
      recorder!.source = null;
      format = null;
      fps = null;
      previewBytes = null;
      notice =
          'The recording engine disconnected. Existing footage has been kept; reconnecting to check its current state.';
      notifyListeners();
      return;
    }
    if (event.type == 'engineStateRecovered') {
      if (data['recording'] == true || data['streaming'] == true) {
        final engine = recorder?.engine;
        if (engine is WindowsRecordingEngine) {
          recorder!.source = engine.recoveredSource;
          format = engine.recoveredOutputFormat;
          fps = engine.recoveredFrameRate;
        }
        notice =
            'The recording engine reconnected. Active capture was left running.';
      } else {
        await reconnect();
        notice =
            'The recording engine restarted. Check your equipment before recording again. Previously saved footage was kept.';
      }
      notifyListeners();
      return;
    }
    if (event.type == 'sourceUnavailable') {
      if (recorder?.source?.id == data['sourceId']) {
        recorder!.source = null;
        format = null;
        fps = null;
        previewBytes = null;
      }
      notice =
          data['message'] as String? ??
          'Your selected source is unavailable. Choose a replacement.';
      notifyListeners();
      return;
    }
    if (event.type == 'audioRecovered') {
      for (final raw in data['sources'] as List) {
        final source = raw as Map;
        final slot = source['slot'] as String;
        audioNames[slot] = source['name'] as String;
        audioEnabled[slot] = source['enabled'] == true;
        if (source['available'] != true) {
          notice =
              'A previously selected audio input is unavailable. Existing recording has been preserved.';
        }
      }
      notifyListeners();
      return;
    }
    if (event.type == 'audioCleared' || event.type == 'audioUnavailable') {
      final slot = data['slot'] as String;
      audioNames.remove(slot);
      audioEnabled[slot] = false;
      if (data['message'] is String) notice = data['message'] as String;
      notifyListeners();
      return;
    }
    if (event.type == 'audioSelected') {
      final slot = data['slot'] as String;
      audioNames[slot] = data['name'] as String;
      audioEnabled[slot] = data['enabled'] != false;
      database!.writeSetting('audio.$slot', {
        'id': data['id'],
        'name': data['name'],
        'enabled': data['enabled'] != false,
        'videoSourceId': data['videoSourceId'],
      });
      notifyListeners();
      return;
    }

    if (event.type == 'streamingOverlaySourceState') {
      final id = data['id'];
      final state = data['phase'];
      if (id is String && state is String) overlaySourceStates[id] = state;
      if (state == 'failed') {
        notice =
            data['message'] as String? ??
            'A stream overlay stopped updating. Local recording continues.';
      }
      notifyListeners();
      return;
    }
    if (event.type == 'finishedMediaSplitProgress') {
      notice =
          data['message'] as String? ??
          'Preparing playable video parts · ${data['phase'] ?? 'processing'}';
      notifyListeners();
      return;
    }
    if (event.type == 'previewFrame') {
      if (_sourceConfiguring || _sourceInspecting) return;
      final bytes = data['bytes'];
      if (bytes is! List<int> || bytes.length > 8 * 1024 * 1024) return;
      previewBytes = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
      notifyListeners();
      return;
    }
    if (event.type == 'audioMeters') {
      if (_meterClock.elapsedMilliseconds - _lastMeterUpdate < 100) return;
      _lastMeterUpdate = _meterClock.elapsedMilliseconds;
      _lastAudioSample = _meterClock.elapsedMilliseconds;
      audioMeters = [
        for (final value in data['levels'] as List)
          Map<String, dynamic>.from(value as Map),
      ];
      notifyListeners();
      return;
    }
    if (event.type == 'captureHealth' || event.type == 'storage') {
      availableBytes = (data['availableBytes'] as num?)?.toInt();
      estimatedCapacitySeconds = (data['estimatedSecondsRemaining'] as num?)
          ?.toDouble();
      if (recorder?.engine is WindowsRecordingEngine &&
          estimatedCapacitySeconds != null) {
        // Preserve both the original MKV and prepared MP4. A folder on the same
        // Windows drive adds the explicitly enabled sharing copy as well.
        final destination = workspace?.destinationPath;
        final sameDrive =
            workspace?.autoShare == true &&
            destination != null &&
            p.rootPrefix(destination).toLowerCase() ==
                p.rootPrefix(recordingRoot.path).toLowerCase();
        estimatedCapacitySeconds =
            estimatedCapacitySeconds! / (sameDrive ? 3 : 2);
      }
      if (availableBytes != null) {
        _capturePressure(
          'disk',
          availableBytes! <
              ((data['reserveBytes'] as num?)?.toInt() ?? 3000000000) * 1.2,
        );
      }
      if (data['cpuPercent'] is num) {
        _capturePressure('cpu', (data['cpuPercent'] as num) >= 85);
      }
    }

    if (event.type == 'thermalState') {
      _capturePressure('thermal', (data['value'] as num? ?? 0) >= 2);
    }
    if (voiceTrial &&
        (event.type == 'captureStarted' || event.type == 'obsVoiceClock')) {
      final start = DateTime.tryParse(data['startUTC'] as String? ?? '');
      if (activeRecordingId != null &&
          start != null &&
          data['recordingId'] == activeRecordingId) {
        discordVoice.captureStarted(activeRecordingId!, start);
      }
    }
    if (event.type == 'captureStarted' && data['recordingId'] != null) {
      final id = data['recordingId'] as String;
      final start = DateTime.tryParse(data['startUTC'] as String? ?? '');
      if (start != null &&
          database!.recording(id)?.status == 'recording' &&
          database!.segments(id).isEmpty) {
        database!.updateCaptureStart(id, startUtc: _captureUtc(start.toUtc()));
        database!.updateMediaMetadata(
          id,
          timing: CaptureTiming(
            sourceStart:
                data['sourcePTSValue'] is int &&
                    data['sourcePTSTimescale'] is int
                ? MediaTimestamp(
                    value: data['sourcePTSValue'] as int,
                    timescale: data['sourcePTSTimescale'] as int,
                  )
                : null,
            hostStart:
                data['hostPTSValue'] is int && data['hostPTSTimescale'] is int
                ? MediaTimestamp(
                    value: data['hostPTSValue'] as int,
                    timescale: data['hostPTSTimescale'] as int,
                  )
                : null,
            confidence: _useFreshClock ? 'networkClock' : 'deviceClockOnly',
          ),
        );
      }
    } else if (event.type == 'recordingFinalized') {
      final id = data['recordingId'] as String?;
      if (id != null && database!.recording(id) != null) {
        final count = data['expectedSegmentCount'];
        if (data['successful'] == false ||
            data['completeSequence'] == false ||
            count is! int) {
          database!.writeSetting(
            'captureIncident.${sha256.convert(utf8.encode(id))}',
            'Capture ended with incomplete continuity evidence. Validated footage is preserved.',
          );
          notice =
              'Some footage needs recovery. Saved recording parts have been kept.';
        } else {
          database!.markCaptureComplete(
            id,
            expectedSegmentCount: count,
            endUtc: DateTime.tryParse(data['endUTC'] as String? ?? '')?.toUtc(),
          );
          database!.writeSetting(
            'captureIncident.${sha256.convert(utf8.encode(id))}',
            null,
          );
          await _queueFinalManifests();
        }
        final engine = recorder?.engine;
        if (engine is WindowsRecordingEngine) {
          await engine.acknowledgeFinalized(id);
        }
      }
    } else if (event.type == 'exportProgress') {
      if (_nativeExportId == null || data['operationId'] != _nativeExportId) {
        return;
      }
      final phase = data['phase'] as String? ?? '';
      final index = data['currentRecordingIndex'];
      final fraction = data['progress'];
      final measuredJoin =
          {
                'Joining recording',
                'Aligning gameplay',
                'Correcting gameplay clock',
              }.contains(phase) &&
              data['progressScope'] == 'phase' &&
              fraction is num
          ? fraction.toDouble()
          : null;
      final joinPercent = editingPhasePercent(measuredJoin);
      final status = editingProcessingStatus(
        phase,
        recordingIndex: data['recordingId'] != null && index is int
            ? _editingRecordingOffset + index
            : null,
        totalRecordings: _editingTotalRecordings,
        joinPercent: joinPercent,
      );
      if (exportPhase == status) return;
      exportPhase = status;
      _editingNativeFraction = joinPercent == null ? null : measuredJoin;
    } else if (event.type == 'segmentReady' && data['shareable'] == true) {
      final path = data['path'] as String;
      // Native recovery events may arrive after relaunch; derive the UUID only
      // from the app-owned directory then require its DB association.
      final id =
          data['recordingId'] as String? ??
          _recordingFromPath(path) ??
          activeRecordingId;
      if (id == null || database!.recording(id) == null) {
        throw StateError(
          'Recovered footage needs a matching recording manifest. Originals are safe.',
        );
      }
      await _publish(
        id,
        path,
        (data['sequence'] as num).toInt() - 1,
        ((data['startSeconds'] as num) * 1000000).round(),
        ((data['endSeconds'] as num) * 1000000).round(),
      );
    } else if (event.type == 'closedFile') {
      final id = data['recordingId'] as String? ?? activeRecordingId;
      if (id != null) {
        await _prepareObsSegment(id, data);
        final engine = recorder!.engine;
        if (engine is WindowsRecordingEngine) {
          await engine.acknowledgeClosedFile(data['path'] as String);
        }
      }
    } else if ({
      'interruption',
      'captureFailure',
      'performanceWarning',
      'warning',
      'segmentNeedsRecovery',
    }.contains(event.type)) {
      error =
          data['message'] as String? ??
          'Capture performance needs attention. Check your recording equipment.';
    } else if (event.type == 'sourcesChanged' ||
        event.type == 'audioRoutesChanged') {
      notice =
          'Your recording equipment changed. Check the selected video and audio sources.';
    }
    notifyListeners();
  }

  String? _recordingFromPath(String path) {
    final parts = p.split(path);
    return parts
        .where((v) => RegExp(r'^[0-9a-fA-F]{8}-[0-9a-fA-F-]{27}$').hasMatch(v))
        .firstOrNull;
  }

  Future<void> _prepareObsSegment(String id, Map<String, dynamic> data) async {
    final source = File(data['path'] as String);
    if (await FileSystemEntity.type(source.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw StateError('A recording segment could not be found.');
    }
    final sequence = data['sequence'] as int;
    if (sequence == 0 && database!.segments(id).isEmpty) {
      final start = DateTime.tryParse(
        data['observedStartUtc'] as String? ?? '',
      );
      if (start != null &&
          database!.recording(id)?.status == 'recording' &&
          database!.segments(id).isEmpty) {
        database!.updateCaptureStart(id, startUtc: _captureUtc(start.toUtc()));
      }
    }
    final directory = Directory(p.join(recordingRoot.path, id));
    await directory.create(recursive: true);
    final ready = p.join(
      directory.path,
      'part-${sequence.toString().padLeft(4, '0')}.mp4',
    );
    final previous = database!.segments(id);
    final existing = previous
        .where((item) => item.sequence == sequence)
        .firstOrNull;
    if (existing != null && !p.equals(existing.path, ready)) {
      throw StateError(
        'The saved part belongs to another location. Both files were kept.',
      );
    }
    // Only a committed segment hash can identify a prior remux. A crash can
    // leave an unindexed, partial or unrelated MP4 at the expected filename.
    final target = File(ready);
    final type = await FileSystemEntity.type(ready, followLinks: false);
    if (type != FileSystemEntityType.notFound &&
        type != FileSystemEntityType.file) {
      throw StateError(
        'The recording destination is not an ordinary file. The original is safe.',
      );
    }
    final cachedHash = type == FileSystemEntityType.file
        ? await sha256File(target)
        : null;
    final originalsKey = 'originals.${sha256.convert(utf8.encode(id))}';
    final originals = (database!.readSetting(originalsKey) as List? ?? const [])
        .map((v) => Map<String, Object?>.from(v as Map))
        .toList();
    final original = originals
        .where((v) => v['path'] == source.absolute.path)
        .firstOrNull;
    final remux =
        existing == null || original == null || cachedHash != existing.sha256;
    final sourceBefore = await source.stat();
    final tools = MediaToolchain(
      ffmpegPath: ffmpegPath,
      ffprobePath: ffprobePath,
    );
    _mediaCancellation.throwIfCancelled();
    // Keep the stage on the same volume as its destination. Never reuse or
    // delete an old preparation file left by another attempt.
    final stage = remux ? await directory.createTemp('.obs-') : null;
    final staged = stage == null ? null : File(p.join(stage.path, 'part.mp4'));
    try {
      if (staged != null) {
        await tools.run(ffmpegPath, [
          '-v',
          'error',
          '-nostdin',
          '-n',
          '-protocol_whitelist',
          'file,pipe',
          '-f',
          'matroska',
          '-i',
          source.path,
          '-map',
          '0',
          '-c',
          'copy',
          '-movflags',
          '+faststart',
          staged.path,
        ], cancellation: _mediaCancellation);
      }
      final media = await MediaProbe(tools).inspect(
        staged?.path ?? ready,
        fullDecode: true,
        cancellation: _mediaCancellation,
      );
      if (!media.containerName.split(',').contains('mov')) {
        throw StateError(
          'The recording could not be prepared as MP4. The original is safe.',
        );
      }
      if (media.video.single.codec != 'h264' ||
          media.audio.any((stream) => stream.codec != 'aac')) {
        throw StateError(
          'The recording engine used an unsupported format. Your original footage is safe. Stop recording and prepare your equipment again.',
        );
      }
      final streams = [for (final stream in media.streams) stream.raw];
      final seconds = media.videoDuration == null
          ? null
          : media.videoDuration!.inMicroseconds / 1000000;
      if (seconds == null || seconds <= 0) {
        throw StateError(
          'The recording video timestamps are unavailable. The original has been kept.',
        );
      }
      final hash = await sha256File(source);
      final after = await source.stat();
      if (sourceBefore.size != after.size ||
          sourceBefore.modified != after.modified ||
          (original != null && original['sha256'] != hash)) {
        throw StateError(
          'A closed original changed unexpectedly. It has been preserved.',
        );
      }
      if (staged != null) {
        final stagedHash = existing != null || cachedHash != null
            ? await sha256File(staged)
            : null;
        if (existing != null && stagedHash != existing.sha256) {
          throw StateError(
            'The original could not rebuild the exact saved part. Existing files were kept.',
          );
        }
        _mediaCancellation.throwIfCancelled();
        if (await FileSystemEntity.type(ready, followLinks: false) != type ||
            (cachedHash != null && await sha256File(target) != cachedHash)) {
          throw StateError(
            'The recording folder changed during recovery. Your original is safe.',
          );
        }
        if (cachedHash == null || cachedHash != stagedHash) {
          if (cachedHash != null) {
            await target.rename('$ready.unverified-${const Uuid().v4()}');
          }
          await staged.rename(ready);
        }
      }
      if (original == null) {
        originals.add({
          'path': source.absolute.path,
          'root': source.parent.absolute.path,
          'sizeBytes': after.size,
          'sha256': hash,
        });
        database!.writeSetting(originalsKey, originals);
      }
      _storeMediaFacts(id, streams);
      final offset =
          existing?.startOffsetUs ??
          (previous.isEmpty ? 0 : previous.last.endOffsetUs);
      await _publish(
        id,
        ready,
        sequence,
        offset,
        offset + (seconds * 1000000).round(),
      );
    } finally {
      if (stage != null && staged != null) {
        try {
          if (await FileSystemEntity.type(stage.path, followLinks: false) ==
              FileSystemEntityType.directory) {
            if (await FileSystemEntity.type(staged.path, followLinks: false) ==
                FileSystemEntityType.file) {
              await staged.delete();
            }
            await stage.delete();
          }
        } on FileSystemException {
          // Leave locked or unexpected items in place. Do not mask the original error.
        }
      }
    }
  }

  void _storeMediaFacts(String id, List<Map<String, dynamic>> streams) {
    final video = streams.where((v) => v['codec_type'] == 'video').firstOrNull;
    final audio = streams.where((v) => v['codec_type'] == 'audio').toList();
    final tracks = <AudioTrackDescription>[];
    for (var i = 0; i < audio.length; i++) {
      final stream = audio[i];
      final tags = stream['tags'] as Map?;
      final title = tags?['title'] as String?;
      final name = title ?? 'Audio ${i + 1}';
      final lower = name.toLowerCase();
      final role = lower.contains('mix')
          ? 'mix'
          : lower.contains('game')
          ? 'gameplay'
          : lower.contains('microphone')
          ? 'microphone'
          : lower.contains('voice')
          ? 'voiceChat'
          : 'unknown';
      tracks.add(
        AudioTrackDescription(
          index: i,
          name: name,
          role: role,
          codec: stream['codec_name'] as String? ?? 'unknown',
          sampleRate: int.tryParse('${stream['sample_rate']}'),
          channels: stream['channels'] as int?,
        ),
      );
    }
    database!.updateMediaMetadata(
      id,
      videoCodec: video?['codec_name'] as String?,
      audioTracks: tracks,
    );
  }

  Future<void> _publish(
    String id,
    String path,
    int sequence,
    int start,
    int end,
  ) async {
    final file = File(path);
    // iPad recovery replays closed fragments at launch. A completed upload
    // already has a validated segment and receipt. Do not publish it again.
    if (Platform.isIOS && activeRecordingId != id) {
      final saved = database!.recording(id);
      if (saved != null &&
          saved.captureComplete &&
          saved.videoCodec != 'unknown' &&
          saved.deviceId != null &&
          saved.deviceId == identity?.deviceId &&
          saved.workspaceId == workspace?.id &&
          workspace?.storageProviderId == 'telegram') {
        final part = database!
            .segments(id)
            .where((s) => s.sequence == sequence)
            .singleOrNull;
        if (part != null &&
            part.id == '$id-$sequence' &&
            part.startOffsetUs == start &&
            part.endOffsetUs == end &&
            (_managedSandboxPaths?.forIO(part.path) ?? part.path) == path &&
            await uploadedPartSnapshot(
                  part: part,
                  path: path,
                  provider: saved.workspaceId,
                  jobs: jobs,
                ) !=
                null) {
          return;
        }
      }
    }
    if (Platform.isIOS && database!.recording(id)?.videoCodec == 'unknown') {
      final media = await AppleRecordingEngine.validateFile(path);
      final descriptions = media['audioTracks'];
      database!.updateMediaMetadata(
        id,
        videoCodec: media['videoCodec'] as String?,
        audioTracks: descriptions is List
            ? [
                for (final item in descriptions)
                  AudioTrackDescription.fromJson(item),
              ]
            : null,
      );
    }
    final digest = await cleanupDigest(file);
    final segment = SegmentRecord(
      id: '$id-$sequence',
      recordingId: id,
      sequence: sequence,
      path: path,
      startOffsetUs: start,
      endOffsetUs: end,
      sizeBytes: await file.length(),
      sha256: digest,
    );
    await database!.addReadySegment(segment);
    final rec = database!.recording(id)!;
    final w = database!.workspaces.where((w) => w.id == rec.workspaceId).first;
    if (rec.status != 'recording') database!.reconcileFinalizedMedia(id);
    final manifestPath = p.join(
      file.parent.path,
      'Recording Manifest-$sequence.json',
    );
    if (!await File(manifestPath).exists()) {
      await database!.writeManifest(id, manifestPath);
    }
    if (!_queueRebuilding) _queueReadySegments();
    await _queueFinalManifests();
    notice = 'Footage saved${w.autoShare ? ' · sharing to ${w.name}' : ''}.';
    if (storagePolicy.gigabytes > 0 && activeRecordingId == id && recording) {
      _track(checkStorageTarget(id));
    }
  }

  /// Rebuild the upload outbox from durable ready segments after interruption.
  void _queueReadySegments() {
    if (_queueRebuilding || _shuttingDown) return;
    var room =
        transfers!.maximumPendingJobs -
        transfers!.jobs.where((j) => !j.terminal).length;
    if (room <= 0) return;
    final queuedIds = transfers!.jobs.map((j) => j.id).toSet();
    for (final rec in database!.recordings()) {
      if (localCopyRemoved(rec.id)) continue;
      final w = database!.workspaces
          .where((w) => w.id == rec.workspaceId)
          .first;
      final sharing = database!.readSetting('sharing.${rec.id}');
      if (!(sharing is Map &&
          sharing['autoShare'] == true &&
          sharing['destinationPath'] == w.destinationPath &&
          w.autoShare &&
          sharing['storageDestinationId'] == w.storageDestinationId &&
          (sharing['storageProviderId'] ?? 'localFolder') ==
              w.storageProviderId &&
          sharingConfigured(w))) {
        continue;
      }
      for (final segment in database!.segments(rec.id)) {
        if (queuedIds.contains(segment.id) ||
            !File(segment.path).existsSync()) {
          continue;
        }
        if (room <= 0) return;
        room--;
        transfers!.enqueueUpload(
          id: segment.id,
          providerId: w.id,
          sourcePath: segment.path,
          remoteKey:
              '${rec.id}/Part${segment.sequence.toString().padLeft(3, '0')}.mp4',
          metadata: {
            'schemaVersion': 1,
            'recording': rec.toJson(),
            ..._markBackup(rec),
            'segment': segment.toJson(basenameOnly: true),
          },
        );
      }
    }
  }

  final Set<String> _manifestPublishing = {}, _localManifestPublishing = {};
  Future<void> _queueFinalManifests() async {
    if (_queueRebuilding || _shuttingDown) return;
    await _publishAfterCapture();
    for (final record in database!.recordings()) {
      // Ready parts can share while naming is open. The final manifest gets
      // the chosen name once, without replacing an existing upload.
      if (_recordingsAwaitingTitle.contains(record.id) ||
          localCopyRemoved(record.id) ||
          database!.readSetting(
                'captureIncident.${sha256.convert(utf8.encode(record.id))}',
              ) !=
              null) {
        continue;
      }
      if (!database!.recordingMediaComplete(record.id) ||
          _manifestPublishing.contains(record.id)) {
        continue;
      }
      final parts = database!.segments(record.id);
      final localFinalManifest = p.join(
        File(parts.first.path).parent.path,
        'Recording Final Manifest.json',
      );
      if (_localManifestPublishing.add(record.id)) {
        try {
          if (!await File(localFinalManifest).exists()) {
            await database!.writeManifest(record.id, localFinalManifest);
          }
        } finally {
          _localManifestPublishing.remove(record.id);
        }
      }
      final w = database!.workspaces.firstWhere(
        (w) => w.id == record.workspaceId,
      );
      final snapshot = database!.readSetting('sharing.${record.id}');
      if (!w.autoShare ||
          !sharingConfigured(w) ||
          snapshot is! Map ||
          snapshot['autoShare'] != true) {
        continue;
      }
      if ((snapshot['storageProviderId'] ?? 'localFolder') !=
              w.storageProviderId ||
          snapshot['destinationPath'] != w.destinationPath ||
          snapshot['storageDestinationId'] != w.storageDestinationId) {
        continue;
      }
      if (transfers!.jobs.any((j) => j.id == 'manifest-${record.id}')) continue;
      if (transfers!.jobs.where((j) => !j.terminal).length >=
          transfers!.maximumPendingJobs) {
        return;
      }
      _manifestPublishing.add(record.id);
      try {
        final segments = database!.segments(record.id);
        await RecordingFinalManifest(
          recording: record.toJson(),
          expectedSegments: [
            for (final part in segments)
              ExpectedRemoteSegment.fromJson(part.toJson()),
          ],
          captureComplete: true,
          finalEndOffsetUs: segments.last.endOffsetUs,
        ).enqueueUpload(
          queue: transfers!,
          providerId: w.id,
          localFile: File(
            p.join(
              support.path,
              'recordings',
              record.id,
              'Shared Recording Manifest.json',
            ),
          ),
        );
      } finally {
        _manifestPublishing.remove(record.id);
      }
    }
  }

  Future<void> retryMediaImport(String id) async {
    database!.writeSetting(importErrorMarker(id), null);
    await reconcileDownloads();
  }

  Future<void> synchronizeLibrary() async {
    _ensureTelegramProfile();
    final selected = workspace;
    if (selected == null || !sharingConfigured(selected)) {
      remoteRecordings = [];
      sharedFiles = [];
      sharedIndexOffline = false;
      sharedIndexObservedUtc = null;
      notifyListeners();
      return;
    }
    if (_shuttingDown) return;
    if (indexing) {
      _sharedIndexRefreshPending = true;
      return;
    }
    bool stillSelected() =>
        workspace?.id == selected.id &&
        workspace?.destinationPath == selected.destinationPath &&
        workspace?.storageProviderId == selected.storageProviderId &&
        workspace?.storageDestinationId == selected.storageDestinationId;
    indexing = true;
    notifyListeners();
    try {
      final provider = _galleryProvider(selected);
      final result = await RemoteRecordingIndex(provider).scan();
      if (_shuttingDown || !stillSelected()) return;
      if (!result.destinationAvailable) {
        // A disconnected drive is not evidence of deletion. Keep the previously
        // loaded last-known index and its original observation timestamp.
        sharedIndexOffline = true;
        // A Telegram scan can race TDLib account restoration. Gallery shows
        // live connection state, while local folders retain their offline notice.
        if (selected.storageProviderId != 'telegram') {
          notice = _sharedIndexUnavailableNotice;
        }
        return;
      }
      _thumbnailQueue.retryFailed();
      _viewProvider = provider is TelegramStorageProvider ? provider : null;
      remoteRecordings = result.recordings;
      sharedFiles = result.sharedFiles;
      sharedIndexOffline = false;
      sharedIndexObservedUtc = DateTime.now().toUtc();
      var incomplete = result.issues.isNotEmpty || result.truncated;

      // Register only explicit stable identities. Existing labels and device
      // ownership remain local authority; names never manufacture identities.
      final known = {
        for (final value in database!.participants) value.id: value,
      };
      final knownDevices = {
        for (final value in database!.devices) value.id: value,
      };
      final current = database!.workspaces.firstWhere(
        (w) => w.id == selected.id,
      );
      final members = current.participantIds.toSet();
      final candidates = <(String?, String, String?)>[
        for (final recording in result.recordings)
          (recording.creatorId, recording.creatorName, recording.deviceId),
        for (final file in result.sharedFiles)
          (
            file.metadata['creatorId'] as String?,
            file.metadata['creatorName'] as String? ?? 'Workspace member',
            null,
          ),
      ];
      for (final candidate in candidates) {
        final id = candidate.$1;
        if (id == null) continue;
        try {
          final participant = ParticipantRecord(
            id: id,
            displayName: candidate.$2,
          );
          if (!members.contains(id) && members.length >= 256) {
            incomplete = true;
            continue;
          }
          if (!known.containsKey(id)) {
            database!.saveParticipant(participant);
            known[id] = participant;
          }
          members.add(id);
          final deviceId = candidate.$3;
          if (deviceId != null) {
            final existing = knownDevices[deviceId];
            if (existing != null && existing.participantId != id) {
              incomplete = true;
            } else if (existing == null) {
              final device = DeviceRecord(
                id: deviceId,
                participantId: id,
                name: 'Recording device',
                platform: 'unknown',
              );
              database!.saveDevice(device);
              knownDevices[deviceId] = device;
            }
          }
        } on FormatException {
          // One invalid identity cannot prevent unrelated valid shared files
          // from being browsed or replace a previously configured participant.
          incomplete = true;
        } on StateError {
          incomplete = true;
        }
      }
      if (members.length != current.participantIds.length ||
          !members.containsAll(current.participantIds)) {
        final updated = current.copyWith(participantIds: members.toList());
        database!.saveWorkspace(updated);
        workspace = updated;
      }

      // Cache only a clean complete scan. A partial live subset may be shown,
      // but must not replace prior durable evidence or merge stale missing parts.
      if (!incomplete) {
        try {
          final snapshot = RemoteIndexSnapshot.fromResult(
            result,
            providerId: selected.id,
            observedUtc: sharedIndexObservedUtc!,
          );
          database!.writeSetting(
            workspaceSettingKey('remoteIndex', selected.id),
            snapshot.toJson(),
          );
        } on FormatException {
          incomplete = true;
        }
      }
      if (!incomplete && storagePolicy.automatic && storageIdle) {
        try {
          await clearRecordingCache(manual: false, live: result.recordings);
        } on Exception {
          // A failed cleanup must never turn a successful gallery scan into a failure.
        }
        if (_shuttingDown || !stillSelected()) return;
      }
      if (incomplete) {
        notice = _sharedIndexIncompleteNotice;
      } else if ({
        _sharedIndexUnavailableNotice,
        _sharedIndexIncompleteNotice,
        _sharedIndexUnsupportedNotice,
      }.contains(notice)) {
        notice = null;
      }
    } on UnsupportedError {
      if (!_shuttingDown && stillSelected()) {
        sharedIndexOffline = true;
        notice = _sharedIndexUnsupportedNotice;
      }
    } finally {
      indexing = false;
      _schedulePreviews();
      final refreshRequested = _sharedIndexRefreshPending;
      _sharedIndexRefreshPending = false;
      notifyListeners();
      // Coalesce refresh requests arriving during this scan. Workspace switches
      // still discard old results and refresh only the newly selected destination.
      if (!_shuttingDown &&
          (refreshRequested || !stillSelected()) &&
          workspace != null &&
          sharingConfigured(workspace!)) {
        _track(synchronizeLibrary());
      }
    }
  }

  Future<List<String>> downloadRecording(
    RemoteRecording remote, {
    Set<int>? onlyParts,
  }) async {
    final w = workspace!;
    if (!sharingConfigured(w)) {
      throw StateError('Choose your workspace sharing folder first.');
    }
    if (remote.hasGaps && onlyParts == null) {
      throw StateError(
        'This shared recording has missing parts. Wait for sharing to finish before downloading it for editing.',
      );
    }
    for (final segment in remote.segments) {
      if (segment.remoteFile.providerId != w.id) {
        throw StateError('The workspace changed. Refresh the shared library.');
      }
    }
    final local = database!.recording(remote.id);
    if (local != null && local.workspaceId != w.id) {
      throw StateError(
        'A recording identifier conflicts with another workspace.',
      );
    }
    final directory = Directory(p.join(recordingRoot.path, remote.id));
    await directory.create(recursive: true);
    final requested = <String>[];
    for (final segment in remote.segments) {
      if (onlyParts != null && !onlyParts.contains(segment.sequence)) continue;
      final existing = database!
          .segments(remote.id)
          .where((s) => s.sequence == segment.sequence)
          .firstOrNull;
      if (existing != null &&
          await File(existing.path).exists() &&
          await sha256File(File(existing.path)) == segment.sha256) {
        continue;
      }
      final baseId = 'download-${w.id}-${segment.id}';
      final active = jobs
          .where(
            (j) =>
                j.providerId == w.id &&
                j.remoteKey == segment.remoteFile.key &&
                j.direction == TransferDirection.download &&
                !j.terminal,
          )
          .firstOrNull;
      if (active != null) {
        requested.add(active.id);
        continue;
      }
      final previous = jobs.where((j) => j.id == baseId).firstOrNull;
      final id = previous == null ? baseId : '$baseId-${const Uuid().v4()}';
      var target = p.join(
        directory.path,
        'part-${segment.sequence.toString().padLeft(4, '0')}.mp4',
      );
      if (await File(target).exists() &&
          await sha256File(File(target)) != segment.sha256) {
        target = p.join(
          directory.path,
          'restored-${segment.sequence}-${const Uuid().v4()}.mp4',
        );
      }
      final job = transfers!.enqueueDownload(
        id: id,
        providerId: w.id,
        remoteKey: segment.remoteFile.key,
        expectedFile: segment.remoteFile,
        destinationPath: target,
      );
      requested.add(job.id);
    }
    notice =
        'Missing footage is queued for download. Existing validated files are reused.';
    notifyListeners();
    return requested;
  }

  /// Also called after reopening the application; each failed import is isolated.
  Future<void> reconcileDownloads() => _reconcileTransferSnapshot(jobs);

  Future<void> _reconcileTransferSnapshot(List<TransferJob> jobs) {
    // Every queue event contains the complete durable history. Retain only the
    // latest snapshot while closed-media validation is slow; queuing one closure
    // per progress event would keep arbitrarily many copies of that history.
    // Completed jobs remain in later snapshots, so replacing an intermediate
    // snapshot cannot lose a terminal import or ready-segment publication.
    _latestTransferSnapshot = jobs;
    final pending = _transferReconciliationWork;
    if (pending != null) return pending;
    final previous = _pendingSegments;
    final completion = Completer<void>();
    _transferReconciliationWork = completion.future;
    _pendingSegments = completion.future;
    Future<void> drain() async {
      try {
        try {
          await previous;
        } catch (e) {
          error = messageFor(e);
          notifyListeners();
        }
        while (_latestTransferSnapshot != null) {
          final snapshot = _latestTransferSnapshot!;
          _latestTransferSnapshot = null;
          try {
            await _ingestDownloads(snapshot);
            if (snapshot.any((job) => job.terminal)) {
              _queueReadySegments();
              await _queueFinalManifests();
            }
          } catch (e) {
            // A failed pass must not strand a newer snapshot behind its error.
            error = messageFor(e);
            notifyListeners();
          }
        }
      } finally {
        // Keep this synchronous with the loop's last check. A separate future
        // finalizer would let a late event join an already-finished worker.
        _transferReconciliationWork = null;
        completion.complete();
      }
    }

    unawaited(drain());
    return completion.future;
  }

  Future<void> _ingestDownloads(List<TransferJob> jobs) async {
    for (final job in jobs.where(
      (j) =>
          j.direction == TransferDirection.upload &&
          j.status == TransferStatus.completed &&
          j.metadata['kind'] == 'recordingManifest',
    )) {
      final raw = job.metadata['recording'];
      if (raw is! Map || raw['id'] is! String) continue;
      final record = database!.recording(raw['id'] as String);
      if (record == null) continue;
      final reference = RemoteMediaReference(
        providerId: job.providerId,
        key: job.remoteKey,
        providerConfirmed: true,
        integrityVerified: job.remoteFile?.sha256 != null,
      );
      final others = record.remoteReferences
          .where((ref) => ref.providerId != job.providerId)
          .toList();
      database!.updateMediaMetadata(
        record.id,
        remoteReferences: [...others, reference],
      );
    }

    for (final job in jobs.where(
      (j) =>
          j.direction == TransferDirection.download &&
          j.status == TransferStatus.completed,
    )) {
      if (database!.readSetting(importMarker(job.id)) == true ||
          database!.readSetting(importErrorMarker(job.id)) != null) {
        continue;
      }
      _pendingMediaWork++;
      try {
        await _ingestDownload(job);
      } catch (e) {
        if (_shuttingDown && e is MediaCancelled) continue;
        database!.writeSetting(
          importErrorMarker(job.id),
          'Downloaded footage needs recovery. The saved file has been kept.',
        );
        error =
            'One downloaded recording could not be added to the library. Other transfers can continue.';
      } finally {
        _pendingMediaWork--;
      }
    }
    notifyListeners();
  }

  Future<void> _ingestDownload(TransferJob job) async {
    final remote = job.remoteFile;
    if (remote == null) {
      throw StateError('Downloaded footage has no remote metadata.');
    }
    if (!remote.metadata.containsKey('recording') &&
        !remote.metadata.containsKey('segment') &&
        remote.metadata['kind'] != 'recordingManifest' &&
        (remote.metadata['kind'] == 'sharedFile' ||
            remote.key.startsWith('shared-files/'))) {
      RemoteRecordingIndex.parseSharedFile(remote, providerId: job.providerId);
      database!.writeSetting(importMarker(job.id), true);
      _previewRevisions[(remote.providerId, remote.key)] = job.id;
      notice = 'Shared file downloaded.';
      return;
    }
    final parsed = RemoteRecordingIndex.parseFile(
      remote,
      providerId: job.providerId,
    );
    final segment = parsed.segments.single;
    final w = database!.workspaces.where((w) => w.id == job.providerId).first;
    final rawRecord = Map<String, Object?>.from(
      remote.metadata['recording'] as Map,
    );
    final indexed = remoteRecordings
        .where((r) => r.id == parsed.id && r.isComplete)
        .firstOrNull;
    final record = RecordingRecord.fromJson({
      ...rawRecord,
      if (workspace?.id == job.providerId && indexed?.title != null)
        'title': indexed!.title,
      'workspaceId': w.id,
      'status': 'recording',
      'endUtc': null,
    });
    final existing = database!.recording(record.id);
    if (existing != null &&
        (existing.workspaceId != w.id ||
            existing.creatorName != record.creatorName ||
            existing.sourceName != record.sourceName ||
            existing.startUtc != record.startUtc ||
            existing.width != record.width ||
            existing.height != record.height ||
            existing.fps != record.fps)) {
      throw StateError(
        'A recording identifier conflicts with existing footage.',
      );
    }
    if (!await _validateDownloaded(
      job.localPath,
      record: record,
      segment: segment,
    )) {
      throw StateError('Media validation failed.');
    }
    if (existing == null) database!.beginRecording(record);
    final existingSegment = database!
        .segments(record.id)
        .where((s) => s.id == segment.id)
        .firstOrNull;
    if (existingSegment != null && existingSegment.path != job.localPath) {
      if (existingSegment.sha256 != segment.sha256 ||
          existingSegment.sizeBytes != remote.bytes ||
          existingSegment.sequence != segment.sequence ||
          existingSegment.startOffsetUs != segment.startOffsetUs ||
          existingSegment.endOffsetUs != segment.endOffsetUs) {
        throw StateError(
          'Restored segment metadata differs from the original.',
        );
      }
      await database!.restoreSegmentFile(
        segment.id,
        job.localPath,
        replaceInvalidExisting: true,
      );
    } else {
      await database!.addReadySegment(
        SegmentRecord(
          id: segment.id,
          recordingId: record.id,
          sequence: segment.sequence,
          path: job.localPath,
          startOffsetUs: segment.startOffsetUs,
          endOffsetUs: segment.endOffsetUs,
          sizeBytes: remote.bytes,
          sha256: remote.sha256,
        ),
      );
    }
    if (indexed != null) {
      database!.markCaptureComplete(
        record.id,
        expectedSegmentCount: indexed.expectedSegmentCount!,
        endUtc: indexed.endUtc,
      );
    }
    database!.reconcileFinalizedMedia(
      record.id,
      captureEnded: activeRecordingId != record.id || !recording,
    );
    if (database!.segments(record.id).every((s) => File(s.path).existsSync())) {
      database!.writeSetting(
        'removed.${sha256.convert(utf8.encode(record.id))}',
        false,
      );
    }
    database!.writeSetting(importMarker(job.id), true);
    notice = 'Downloaded footage is available in your library.';
  }

  Future<bool> _validateDownloaded(
    String path, {
    required RecordingRecord record,
    required RemoteSegment segment,
  }) async {
    late final int width, height;
    late final double frameRate, durationSeconds;
    if (Platform.isIOS) {
      final result = await AppleRecordingEngine.validateFile(path);
      if (result['playable'] != true ||
          result['videoCodec'] != 'h264' ||
          ((result['audioTrackCount'] as num? ?? 0) > 0 &&
              result['audioCodec'] != 'aac')) {
        return false;
      }
      width = (result['width'] as num).toInt();
      height = (result['height'] as num).toInt();
      frameRate = (result['frameRate'] as num).toDouble();
      durationSeconds =
          ((result['videoDurationSeconds'] ?? result['durationSeconds']) as num)
              .toDouble();
    } else {
      final info = await MediaProbe(
        MediaToolchain(ffmpegPath: ffmpegPath, ffprobePath: ffprobePath),
      ).inspect(path, fullDecode: true, cancellation: _mediaCancellation);
      if (!info.containerName.split(',').contains('mov') ||
          info.video.single.codec != 'h264' ||
          info.audio.any((s) => s.codec != 'aac')) {
        return false;
      }
      width = info.video.single.width;
      height = info.video.single.height;
      frameRate = info.video.single.frameRate;
      final videoDuration = info.videoDuration;
      if (videoDuration == null) return false;
      durationSeconds = videoDuration.inMicroseconds / 1000000;
    }
    final expectedDuration =
        (segment.endOffsetUs - segment.startOffsetUs) / 1000000;
    // Allow rounding of a frame boundary, not a recording with invented duration.
    final boundaryTolerance = 2 / record.fps + .005;
    return width == record.width &&
        height == record.height &&
        frameRate.isFinite &&
        (frameRate - record.fps).abs() <= math.max(.1, record.fps * .01) &&
        durationSeconds.isFinite &&
        durationSeconds > 0 &&
        (durationSeconds - expectedDuration).abs() <= boundaryTolerance;
  }

  Future<void> selectWorkspace(WorkspaceRecord value) async {
    if (recording || busy || exportPhase != null || _fileShareWork != null) {
      throw StateError(
        'Finish recording or the editing export before switching workspaces.',
      );
    }
    final selected = _telegramRecordingOwner(value);
    workspace = selected;
    _restoreSharedIndex();
    database!.writeSetting('workspaceId', selected.id);
    if (sharingConfigured(selected)) _track(synchronizeLibrary());
    notifyListeners();
  }

  Future<void> saveWorkspace(WorkspaceRecord value) async {
    _location(value.timeZone);
    if (recording || busy || exportPhase != null || _fileShareWork != null) {
      throw StateError(
        'Finish recording or the editing export before changing workspace settings.',
      );
    }
    // Provider IDs currently belong to workspaces, not destination revisions.
    // Never rebind a persisted job (including a paused, failed or completed one)
    // to a different folder. Recorded sessions also keep their chosen destination
    // while final segments are still arriving. A cancelled job cannot be resumed.
    void requireStableDestination() {
      final previous = database!.workspaces
          .where((item) => item.id == value.id)
          .firstOrNull;
      String? normalized(String? path) {
        if (path == null) return null;
        final result = p.normalize(p.absolute(path));
        return Platform.isWindows ? result.toLowerCase() : result;
      }

      if (previous != null &&
          (normalized(previous.destinationPath) !=
                  normalized(value.destinationPath) ||
              previous.storageProviderId != value.storageProviderId ||
              previous.storageDestinationId != value.storageDestinationId) &&
          (database!.recordings(workspaceId: value.id).isNotEmpty ||
              transferDatabase!.list().any(
                (job) =>
                    job.providerId == value.id &&
                    job.status != TransferStatus.cancelled,
              ) ||
              _sharedVideoRows().any((r) => r['workspaceId'] == value.id))) {
        throw StateError(
          'This workspace already contains recordings or transfers. Create a new workspace to use another sharing folder.',
        );
      }
    }

    requireStableDestination();
    busy = true;
    notifyListeners();
    try {
      // Complete already-delivered finalisation events before changing configuration.
      await _pendingSegments;
      requireStableDestination();
      _queueRebuilding = true;
      await transfers!.close();
      await _transferEvents?.cancel();
      try {
        // A segment may have been queued while active transfer I/O was closing.
        requireStableDestination();
        final memberIds = {
          ...value.participantIds,
          if (identity != null) identity!.participantId,
        }.toList();
        final updated = value.copyWith(participantIds: memberIds);
        final previous = database!.workspaces
            .where((w) => w.id == updated.id)
            .firstOrNull;
        final changed =
            previous != null &&
            (previous.destinationPath != updated.destinationPath ||
                previous.storageProviderId != updated.storageProviderId ||
                previous.storageDestinationId != updated.storageDestinationId);
        if (changed) {
          database!.writeSetting(
            workspaceSettingKey('remoteIndex', updated.id),
            null,
          );
        }
        database!.saveWorkspace(updated);
        workspace = updated;
        if (changed) _restoreSharedIndex();
        database!.writeSetting('workspaceId', value.id);
      } finally {
        // Even a failed metadata write must leave the original queue recoverable.
        _buildQueue();
      }
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  void setCreator(String value) => _saveCreator(value, automatic: false);

  void _saveCreator(String value, {required bool automatic}) {
    if (value.trim().isEmpty) throw ArgumentError('Enter a display name.');
    creatorName = value.trim();
    database!.writeSetting(
      'creatorNameSource',
      automatic ? 'telegram' : 'manual',
    );
    database!.writeSetting('creatorName', creatorName);
    identity = database!.ensureLocalIdentity(
      displayName: creatorName,
      deviceName: Platform.isIOS ? 'iPad' : Platform.localHostname,
      platform: Platform.isWindows
          ? 'windows'
          : Platform.isIOS
          ? 'ipados'
          : 'test',
    );
    notifyListeners();
  }

  Future<void> shareSavedPart(String path) async {
    if (!Platform.isIOS) {
      throw UnsupportedError('Use your workspace sharing folder on Windows.');
    }
    await AppleRecordingEngine.shareSavedFile(path);
  }

  String _sharedFilename(String path) {
    var name = p
        .basename(path)
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '_')
        .replaceAll(RegExp(r'[. ]+$'), '');
    if (name.isEmpty ||
        RegExp(
          r'^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])(?:\.|$)',
          caseSensitive: false,
        ).hasMatch(name)) {
      name = 'Shared $name';
    }
    try {
      LocalFolderProvider.validateKey(name);
    } catch (_) {
      name =
          'Shared File${p.extension(path).replaceAll(RegExp(r'[^A-Za-z0-9.]'), '').substring(0, math.min(12, p.extension(path).replaceAll(RegExp(r'[^A-Za-z0-9.]'), '').length))}';
    }
    return name;
  }

  Future<String> downloadSharedFile(RemoteFile file) => _fetchSharedFile(file);

  Future<String> _fetchSharedFile(
    RemoteFile file, {
    bool playback = false,
  }) async {
    final w = workspace!;
    RemoteRecordingIndex.parseSharedFile(file, providerId: w.id);
    final keyHash = sha256.convert(utf8.encode(file.key)).toString();
    final directory = Directory(
      p.join(support.path, 'shared-files', w.id, keyHash),
    );
    await directory.create(recursive: true);
    final name = _sharedFilename(file.key);
    final canonical = p.join(directory.path, name);
    if (await _matchesSavedSharedFile(canonical, file)) return canonical;

    // Recovery writes beside a damaged original. Reuse a verified recovery
    // copy from the durable download history, including while offline.
    for (final job in jobs.reversed) {
      final saved = job.remoteFile;
      if (job.direction != TransferDirection.download ||
          job.status != TransferStatus.completed ||
          job.providerId != w.id ||
          job.remoteKey != file.key ||
          saved == null ||
          saved.providerId != w.id ||
          saved.key != file.key ||
          saved.bytes != file.bytes ||
          saved.sha256 != file.sha256 ||
          !p.equals(p.dirname(p.normalize(job.localPath)), directory.path) ||
          p.equals(job.localPath, canonical)) {
        continue;
      }
      if (await _matchesSavedSharedFile(job.localPath, file)) {
        return job.localPath;
      }
    }

    final occupied = await FileSystemEntity.type(canonical, followLinks: false);
    final target = occupied == FileSystemEntityType.notFound
        ? canonical
        : p.join(directory.path, 'Restored-${const Uuid().v4()}-$name');
    final existing = jobs
        .where(
          (j) =>
              j.direction == TransferDirection.download &&
              j.providerId == w.id &&
              j.remoteKey == file.key &&
              !j.terminal,
        )
        .firstOrNull;
    final job =
        existing ??
        transfers!.enqueueDownload(
          providerId: w.id,
          remoteKey: file.key,
          destinationPath: target,
          expectedFile: file,
        );
    if (playback) {
      await transfers!.awaitPlaybackDownload(job.id);
    } else {
      await transfers!.awaitCompleted([job.id]);
    }
    await reconcileDownloads();
    return job.localPath;
  }

  Future<bool> _matchesSavedSharedFile(
    String path,
    RemoteFile expected, {
    Future<String> Function(File) digest = sha256File,
  }) async {
    final file = File(path);
    try {
      if (await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.file) {
        return false;
      }
      final before = await file.stat();
      if (before.type != FileSystemEntityType.file ||
          before.size != expected.bytes ||
          await digest(file) != expected.sha256) {
        return false;
      }
      final after = await file.stat();
      return after.type == FileSystemEntityType.file &&
          after.size == before.size &&
          after.modified == before.modified &&
          after.changed == before.changed &&
          await FileSystemEntity.type(path, followLinks: false) ==
              FileSystemEntityType.file;
    } on FileSystemException {
      return false;
    }
  }

  Future<void> shareFile(String path, {StreamImport? streamImport}) =>
      _startFileShare(path, streamImport: streamImport);
  Future<void> shareGift(String path, GiftTag tag) =>
      _startFileShare(path, gift: tag);
  Future<void> _startFileShare(
    String path, {
    String? resumeId,
    GiftTag? gift,
    StreamImport? streamImport,
  }) {
    if (_shuttingDown) {
      throw StateError('Open the app again before sharing this file.');
    }
    if (_fileShareWork != null) {
      throw StateError('Finish preparing the current shared file first.');
    }
    late final Future<void> work;
    work =
        _shareFile(
          path,
          resumeId: resumeId,
          gift: gift,
          streamImport: streamImport,
        ).whenComplete(() {
          _fileShareWork = null;
          _interruptSharedVideoPreparation();
        });
    _fileShareWork = work;
    return work;
  }

  Future<void> _shareFile(
    String path, {
    String? resumeId,
    GiftTag? gift,
    StreamImport? streamImport,
  }) async {
    final w = workspace!;
    final sender = connections?.telegram;
    if (gift != null &&
        (w.storageProviderId != 'telegram' ||
            sender?.ready != true ||
            p.extension(path).toLowerCase() != '.mp4')) {
      throw StateError('Choose an MP4 and connect to your Telegram channel.');
    }
    if (!sharingConfigured(w)) {
      throw StateError('Choose a workspace folder in Settings first.');
    }
    if (resumeId != null) await _validateSharedVideoResume(resumeId, path);
    final displayName = _sharedFilename(path);
    if (Platform.isIOS && !p.isWithin(support.path, path)) {
      final original = File(path);
      final before = await original.stat();
      final imported = Directory(
        p.join(support.path, 'imports', const Uuid().v4()),
      );
      await imported.create(recursive: true);
      final copy = File(p.join(imported.path, displayName));
      try {
        await original.copy(copy.path);
        final after = await original.stat();
        if (before.size != after.size || before.modified != after.modified) {
          throw StateError(
            'This file changed while importing. Save it, then choose it again.',
          );
        }
      } on FileSystemException {
        throw StateError(
          'This file could not be imported. Check free space and choose it again from Files. The original is unchanged.',
        );
      }
      path = copy.path;
    }
    final ceiling = _providerFor(w).capabilities.maximumFileBytes;
    // Aim for five minutes at this replay's measured bitrate. Never enlarge
    // the provider limit, and retain completed chunks across preparation retry.
    final maximum = streamImport == null
        ? ceiling
        : math.min(
            ceiling ?? 1800000000,
            (await File(path).length() *
                    300 ~/
                    math.max(1, streamImport.durationSeconds))
                .clamp(65536, 400000000),
          );
    if (maximum != null && await File(path).length() > maximum) {
      if (gift != null) {
        throw StateError(
          'Choose a smaller video that fits in one Telegram post.',
        );
      }
      if (!{
        '.mp4',
        '.mov',
        '.mkv',
        '.webm',
        '.m4v',
      }.contains(p.extension(path).toLowerCase())) {
        throw StateError(
          'This project file is too large for this destination. Choose another sharing provider; project files cannot be split safely.',
        );
      }
      if (busy ||
          streamingBusy ||
          phase == CapturePhase.starting ||
          recording ||
          broadcastHealth.active ||
          exportPhase != null) {
        throw StateError(
          'Finish recording, streaming and editing exports before preparing a large shared video. Your original file is unchanged.',
        );
      }
      late final FinishedMediaResult split;
      late final Map<String, Object?> sharingPlan;
      _pendingMediaWork++;
      _preparingFinishedMedia = true;
      notifyListeners();
      try {
        await _cancelEditingRecovery();
        sharingPlan = await _prepareSharedVideoPlan(
          path,
          maximum,
          streamImport: streamImport,
          resumeId: resumeId,
        );
        if (Platform.isIOS) {
          final operationId = sharingPlan['id'] as String;
          _nativeFinishedSplitId = operationId;
          final result = await AppleRecordingEngine.splitFinishedMedia(
            operationId: operationId,
            path: path,
            maximumBytes: maximum,
            expectedSha256: sharingPlan['sha256'] as String,
          );
          final parts = result['parts'] as List;
          split = FinishedMediaResult(
            segmented: result['preservedOriginal'] != true,
            directory: result['directory'] is String
                ? Directory(result['directory'] as String)
                : null,
            manifest: Map<String, Object?>.from(result['manifest'] as Map),
            parts: [
              for (final value in parts)
                FinishedMediaPart(
                  path: (value as Map)['path'] as String,
                  sequence: value['index'] as int,
                  bytes: value['bytes'] as int,
                  sha256: value['sha256'] as String,
                  duration: Duration(
                    microseconds:
                        ((value['videoDurationSeconds'] as num) * 1000000)
                            .round(),
                  ),
                ),
            ],
          );
        } else {
          split =
              await FinishedMediaSegmenter(
                MediaToolchain(
                  ffmpegPath: ffmpegPath,
                  ffprobePath: ffprobePath,
                ),
              ).resumeOrSplit(
                sourcePath: path,
                destinationDirectory: p.join(
                  support.path,
                  'shared-media',
                  sharingPlan['id'] as String,
                ),
                maximumBytes: maximum,
                cancellation: _mediaCancellation,
                onProgress: (completed, total) {
                  notice =
                      'Preparing video parts · $completed of $total checked';
                  notifyListeners();
                },
              );
        }
      } finally {
        _nativeFinishedSplitId = null;
        _preparingFinishedMedia = false;
        _pendingMediaWork--;
        notifyListeners();
      }
      final collectionId = sharingPlan['id'] as String;
      final existingJobs = jobs;
      final missing = split.parts
          .where(
            (part) => !existingJobs.any(
              (j) =>
                  j.providerId == w.id &&
                  j.remoteKey ==
                      'shared-files/$collectionId/${p.basename(part.path)}' &&
                  j.status != TransferStatus.cancelled,
            ),
          )
          .length;
      if (missing + existingJobs.where((j) => !j.terminal).length >
          transfers!.maximumPendingJobs) {
        throw StateError(
          'Finish some transfers before sharing this many video parts. Your original file and preparation were kept.',
        );
      }
      var offsetUs = 0;
      for (final part in split.parts) {
        final startUs = offsetUs;
        offsetUs += part.duration.inMicroseconds;
        final key = 'shared-files/$collectionId/${p.basename(part.path)}';
        final existing = existingJobs
            .where(
              (j) =>
                  j.providerId == w.id &&
                  j.remoteKey == key &&
                  j.status != TransferStatus.cancelled,
            )
            .firstOrNull;
        if (existing != null) {
          if (existing.status == TransferStatus.failed) {
            transfers!.resume(existing.id);
          }
          continue;
        }
        final presentation =
            streamImport != null && w.storageProviderId == 'telegram'
            ? await (telegramVideoInspectorFactory?.call(
                        MediaToolchain(
                          ffmpegPath: ffmpegPath,
                          ffprobePath: ffprobePath,
                        ),
                      ) ??
                      TelegramVideoInspector(
                        tools: MediaToolchain(
                          ffmpegPath: ffmpegPath,
                          ffprobePath: ffprobePath,
                        ),
                      ))
                  .inspect(part.path, cancellation: _mediaCancellation)
            : null;
        if (_shuttingDown ||
            workspace?.id != w.id ||
            workspace?.storageDestinationId != w.storageDestinationId ||
            workspace?.destinationPath != w.destinationPath) {
          throw StateError('Destination changed. Open your import again.');
        }
        final baseId = '$collectionId-${part.sequence}';
        transfers!.enqueueUpload(
          id: transferDatabase!.get(baseId) == null
              ? baseId
              : '$baseId-${newTransferId()}',
          providerId: w.id,
          sourcePath: part.path,
          remoteKey: 'shared-files/$collectionId/${p.basename(part.path)}',
          metadata: {
            'schemaVersion': 1,
            'kind': 'sharedFile',
            'displayName': p.basename(part.path),
            'originalDisplayName': displayName,
            if (presentation != null)
              telegramVideoPresentationKey: presentation.toJson(),
            'creatorName': streamImport?.name ?? creatorName,
            if (streamImport != null)
              'streamImport': {
                ...streamImport.toJson(),
                'offsetUs': startUs,
                'durationUs': part.duration.inMicroseconds,
              },
            if (identity != null && streamImport == null)
              'creatorId': identity!.participantId,
            'mediaCollection': {
              'schemaVersion': 1,
              'id': collectionId,
              'sequence': part.sequence,
              'expectedParts': split.parts.length,
              'durationUs': part.duration.inMicroseconds,
            },
          },
        );
      }
      _sharedVideoQueued(collectionId);
      notifyListeners();
      return;
    }
    TelegramVideoPresentation? presentation;
    // Preview is optional. Preserve ordinary document sharing while capture,
    // streaming, exports or other media work already have priority.
    if (w.storageProviderId == 'telegram' &&
        !busy &&
        !streamingBusy &&
        !recording &&
        !broadcastHealth.active &&
        exportPhase == null &&
        !_preparingFinishedMedia &&
        !_sourceConfiguring &&
        !_sourceInspecting &&
        phase != CapturePhase.starting) {
      busy = true;
      notifyListeners();
      try {
        final tools = MediaToolchain(
          ffmpegPath: ffmpegPath,
          ffprobePath: ffprobePath,
        );
        presentation =
            await (telegramVideoInspectorFactory?.call(tools) ??
                    TelegramVideoInspector(tools: tools))
                .inspect(path, cancellation: _mediaCancellation);
      } finally {
        busy = false;
        if (!_shuttingDown) notifyListeners();
      }
    }
    if (_shuttingDown ||
        workspace?.id != w.id ||
        workspace?.storageProviderId != w.storageProviderId ||
        workspace?.storageDestinationId != w.storageDestinationId ||
        workspace?.destinationPath != w.destinationPath) {
      throw StateError(
        'The sharing destination changed. Choose the file again.',
      );
    }
    if (gift != null &&
        (presentation == null ||
            !identical(connections?.telegram, sender) ||
            sender?.ready != true)) {
      throw StateError(
        'Wait until recording stops and choose a playable H.264 MP4 with AAC audio.',
      );
    }
    transfers!.enqueueUpload(
      providerId: w.id,
      sourcePath: path,
      remoteKey: 'shared-files/${const Uuid().v4()}/$displayName',
      metadata: {
        'schemaVersion': 1,
        'kind': 'sharedFile',
        'displayName': displayName,
        'creatorName': streamImport?.name ?? creatorName,
        if (streamImport != null) 'streamImport': streamImport.toJson(),
        if (identity != null && streamImport == null)
          'creatorId': identity!.participantId,
        if (gift != null) 'studioGift': gift.toJson(),
        if (presentation != null)
          telegramVideoPresentationKey: presentation.toJson(),
      },
    );
    notifyListeners();
  }

  final _thumbnailQueue = GalleryThumbnailQueue();

  Future<String?> remoteThumbnail(
    RemoteFile file, {
    Uint8List? playedFrame,
  }) async {
    final provider = _viewProvider;
    if (provider == null ||
        telegramVideoThumbnail(file) != null ||
        !file.key.toLowerCase().endsWith('.mp4') ||
        file.providerId != provider.id) {
      return null;
    }
    bool current() =>
        !_shuttingDown &&
        !recording &&
        !broadcastHealth.active &&
        identical(_viewProvider, provider) &&
        identical(connections?.telegram, provider.account) &&
        provider.account.ready &&
        workspace?.id == provider.id &&
        workspace?.storageProviderId == 'telegram' &&
        workspace?.storageDestinationId == provider.chatId.toString();
    if (!current()) return null;
    final cacheId = sha256
        .convert(
          utf8.encode(
            jsonEncode([
              provider.id,
              provider.chatId,
              file.key,
              file.sha256,
              file.bytes,
            ]),
          ),
        )
        .toString();
    return _thumbnailQueue.run(
      playedFrame == null ? 'remote:$cacheId' : 'played:$cacheId',
      () => galleryRemoteFrame(
        support: support,
        cacheKey: cacheId,
        playedFrame: playedFrame,
        bytes: file.bytes,
        current: current,
        read: (length) async {
          final cancel = CancellationToken();
          final timer = Timer(const Duration(seconds: 14), cancel.cancel);
          try {
            return await _galleryBytes(
              provider,
              file,
              0,
              length,
              cancel,
              cover: true,
            );
          } finally {
            timer.cancel();
          }
        },
        decode: (source, output) {
          const position = Duration(milliseconds: 250);
          if (Platform.isIOS) {
            return AppleRecordingEngine.thumbnail(
              source,
              position: position,
            ).timeout(const Duration(seconds: 12));
          }
          return MediaThumbnailer(
            MediaToolchain(
              ffmpegPath: ffmpegPath,
              ffprobePath: ffprobePath,
              timeout: const Duration(seconds: 5),
            ),
          ).createPreview(
            sourcePath: source,
            destinationPath: output,
            position: position,
            cancellation: _mediaCancellation,
          );
        },
      ),
    );
  }

  Future<String?> thumbnailFor(RecordingRecord recording) async {
    if (_shuttingDown) return null;
    final parts = database?.segments(recording.id) ?? const <SegmentRecord>[];
    for (final part in parts) {
      if (_shuttingDown) return null;
      if (await FileSystemEntity.type(part.path, followLinks: false) !=
          FileSystemEntityType.file) {
        continue;
      }
      return _thumbnail(
        recording.id,
        part.path,
        part.sha256,
        expectedBytes: part.sizeBytes,
        footageDuration: Duration(
          microseconds: part.endOffsetUs - part.startOffsetUs,
        ),
      );
    }
    return null;
  }

  Future<String?> sharedThumbnail(RemoteFile file) async {
    if (_shuttingDown || file.providerId != workspace?.id) return null;
    final hash = sha256.convert(utf8.encode(file.key)).toString();
    final source = File(
      p.join(
        support.path,
        'shared-files',
        workspace!.id,
        hash,
        _sharedFilename(file.key),
      ),
    );
    if (await FileSystemEntity.type(source.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await source.length() != file.bytes ||
        _shuttingDown) {
      return remoteThumbnail(file);
    }
    // Prefer an existing local copy over requesting a preview range.
    return _thumbnail('shared:$hash:${file.sha256}', source.path, hash);
  }

  Future<String?> _thumbnail(
    String key,
    String source,
    String digest, {
    int? expectedBytes,
    Duration? footageDuration,
  }) async {
    if (_shuttingDown) return null;
    final file = File(source);
    final FileStat stat;
    try {
      if (await FileSystemEntity.type(source, followLinks: false) !=
          FileSystemEntityType.file) {
        return null;
      }
      stat = await file.stat();
    } on FileSystemException {
      return null;
    }
    if (_shuttingDown ||
        stat.type != FileSystemEntityType.file ||
        stat.size < 1 ||
        (expectedBytes != null && stat.size != expectedBytes)) {
      return null;
    }

    const preferredTime = Duration(seconds: 2);
    final time = footageDuration != null && footageDuration <= preferredTime
        ? Duration.zero
        : preferredTime;
    final cacheId = sha256
        .convert(
          utf8.encode(
            jsonEncode([
              key,
              digest,
              source,
              stat.size,
              stat.modified.microsecondsSinceEpoch,
              stat.changed.microsecondsSinceEpoch,
              time.inMicroseconds,
            ]),
          ),
        )
        .toString();
    return _thumbnailQueue.run(cacheId, () async {
      if (_shuttingDown) return null;
      final latest = await file.stat();
      if (latest.type != FileSystemEntityType.file ||
          latest.size != stat.size ||
          latest.modified != stat.modified ||
          latest.changed != stat.changed) {
        return null;
      }
      final capturesActive = recording || broadcastHealth.active;
      if (Platform.isIOS) {
        return AppleRecordingEngine.thumbnail(
          source,
          position: time,
          cacheOnly: capturesActive,
        ).timeout(const Duration(seconds: 12));
      }
      final path = p.join(support.path, 'thumbnails-v2', '$cacheId.png');
      if (await FileSystemEntity.type(path, followLinks: false) ==
          FileSystemEntityType.file) {
        return path;
      }
      if (_shuttingDown || recording || broadcastHealth.active) return null;
      return MediaThumbnailer(
        MediaToolchain(
          ffmpegPath: ffmpegPath,
          ffprobePath: ffprobePath,
          timeout: const Duration(seconds: 5),
        ),
      ).createPreview(
        sourcePath: source,
        destinationPath: path,
        position: time,
        cancellation: _mediaCancellation,
      );
    });
  }

  bool localCopyRemoved(String id) =>
      database!.readSetting('removed.${sha256.convert(utf8.encode(id))}') ==
      true;

  /// Called only by the explicit local-deletion confirmation in recording details.
  /// Remote provider methods are deliberately not involved.
  Future<void> deleteLocalRecording(String id) async {
    if (_fileShareWork != null ||
        recording ||
        broadcastHealth.active ||
        busy ||
        exportPhase != null) {
      throw StateError(
        'Finish recording, streaming and exports before deleting local footage.',
      );
    }
    final record = database!.recording(id);
    if (record == null ||
        !record.captureComplete ||
        !database!.recordingMediaComplete(id)) {
      throw StateError(
        'This recording is still finalising or needs recovery. Recover its saved parts before deleting it here.',
      );
    }
    final parts = database!.segments(id);
    final originals =
        database!.readSetting('originals.${sha256.convert(utf8.encode(id))}')
            as List? ??
        const [];
    final paths = {
      for (final p in parts) p.path,
      for (final entry in originals) (entry as Map)['path'] as String,
    };
    if (jobs.any(
      (job) =>
          job.status != TransferStatus.completed &&
          job.status != TransferStatus.cancelled &&
          (paths.contains(job.localPath) ||
              (job.metadata['recording'] is Map &&
                  (job.metadata['recording'] as Map)['id'] == id)),
    )) {
      throw StateError(
        'Finish or cancel this recording’s transfers before deleting its local files.',
      );
    }
    busy = true;
    notifyListeners();
    try {
      await _pendingSegments;
      final roots = [
        ...recordingRoots,
        Directory(p.join(support.path, 'Capture')),
      ];
      final protected = [
        for (final w in database!.workspaces)
          if (w.destinationPath != null) Directory(w.destinationPath!),
      ];
      final grouped = <String, List<LocalMediaFile>>{};
      for (final part in parts) {
        final root = roots
            .where((root) => p.isWithin(root.path, part.path))
            .firstOrNull;
        if (root == null) {
          throw StateError(
            'This local file is outside the managed recording folders. It was preserved.',
          );
        }
        grouped
            .putIfAbsent(root.path, () => [])
            .add(
              LocalMediaFile(
                path: _managedSandboxPaths?.forIO(part.path) ?? part.path,
                sizeBytes: part.sizeBytes,
                sha256: part.sha256,
              ),
            );
      }
      final originals =
          database!.readSetting('originals.${sha256.convert(utf8.encode(id))}')
              as List? ??
          const [];
      for (final entry in originals) {
        final value = entry as Map;
        grouped
            .putIfAbsent(value['root'] as String, () => [])
            .add(
              LocalMediaFile(
                path: value['path'] as String,
                sizeBytes: value['sizeBytes'] as int,
                sha256: value['sha256'] as String,
                kind: LocalMediaFileKind.recordedOriginal,
              ),
            );
      }
      final plans =
          <({LocalMediaRemoval remover, LocalMediaRemovalPlan plan})>[];
      for (final entry in grouped.entries) {
        final remover = LocalMediaRemoval(
          recordingsRoot: Directory(entry.key),
          protectedRoots: protected,
        );
        final plan = await remover.validate(
          recordingId: id,
          files: entry.value,
        );
        if (!plan.canRemove) throw StateError(plan.refusals.first.reason);
        plans.add((remover: remover, plan: plan));
      }
      if (Platform.isIOS) await AppleRecordingEngine.deleteLocalRecording(id);
      for (final item in plans) {
        final result = await item.remover.remove(item.plan);
        if (!result.completed) {
          throw StateError(
            'Some local files changed during deletion and were preserved. Refresh the library to check them.',
          );
        }
      }
      database!.writeSetting(
        'removed.${sha256.convert(utf8.encode(id))}',
        true,
      );
      notice =
          'Local footage removed. Shared files and recording metadata were kept.';
    } finally {
      busy = false;
      notifyListeners();
    }
  }

  Future<void> recoverLibrary() async {
    for (final root in [
      ...recordingRoots,
      Directory(p.join(support.path, 'Capture')),
    ]) {
      if (await root.exists()) await database!.recoverManifests(root);
    }
    notice = 'Recovered recording metadata. Existing footage was preserved.';
    await reconcileDownloads();
    await _queueFinalManifests();
    notifyListeners();
  }

  Future<void> cancelExport() async {
    final completion = _exportCompletion;
    _exportCancellation?.cancel();
    _exportDownloadCancellation?.cancel();
    if (Platform.isIOS && _nativeExportId != null) {
      await AppleRecordingEngine.cancelEditingExport(_nativeExportId!);
    }
    await completion?.future;
  }

  Future<bool> _availableLocally(String id) async {
    final record = database!.recording(id);
    if (record == null || record.status == 'recording') return false;
    final parts = database!.segments(id);
    if (parts.isEmpty ||
        (record.captureComplete && !database!.recordingMediaComplete(id))) {
      return false;
    }
    for (final part in parts) {
      String path;
      try {
        path = _managedSandboxPaths?.forIO(part.path) ?? part.path;
      } on FileSystemException {
        return false;
      }
      if (!await File(path).exists() ||
          await sha256File(File(path)) != part.sha256) {
        return false;
      }
    }
    return true;
  }

  String editingFolderLabel(Set<String> ids) {
    final dates = <String>{
      for (final id in ids)
        if (database!.recording(id) != null)
          dateLabel(database!.recording(id)!.startUtc)
        else if (remoteRecordings.any((r) => r.id == id))
          dateLabel(remoteRecordings.firstWhere((r) => r.id == id).startUtc),
    }.toList()..sort();
    final date = dates.isEmpty
        ? dateLabel(DateTime.now().toUtc())
        : dates.length == 1
        ? dates.first
        : '${dates.first} to ${dates.last}';
    final brand = Brand.exportFolder
        .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f]'), '')
        .trim();
    final title = '$date ${brand.isEmpty ? 'Editing export' : brand}';
    var result = '';
    for (final rune in title.runes) {
      final next = result + String.fromCharCode(rune);
      if (utf8.encode(next).length > 110) break;
      result = next;
    }
    return result.trim().replaceAll(RegExp(r'[ .]+$'), '');
  }

  Future<String> prepareSelectionForEditing(
    Set<String> ids,
    String destination, {
    String? resumeRequestId,
  }) async {
    if (exportPhase != null) {
      throw StateError('An editing export is already in progress.');
    }
    if (_shuttingDown ||
        busy ||
        streamingBusy ||
        _sourceConfiguring ||
        _sourceInspecting ||
        _refreshingSources ||
        _preparingFinishedMedia ||
        phase == CapturePhase.starting ||
        recording ||
        broadcastHealth.active) {
      throw StateError(
        'Finish recording, streaming and media setup before preparing an editing export.',
      );
    }
    if (ids.isEmpty) throw ArgumentError('Choose at least one recording.');
    // Reserve the operation before awaiting recovery. Capture/start and another
    // export must see this reservation even while idle maintenance unwinds.
    final completion = Completer<void>();
    final cancellation = MediaCancellation();
    _exportCompletion = completion;
    _exportCancellation = cancellation;
    _exportDownloadCancellation = CancellationToken();
    exportPhase = 'Finding footage';
    Map<String, Object?>? editingPlan;
    try {
      notifyListeners();
      await _cancelEditingRecovery();
      cancellation.throwIfCancelled();
      if (_shuttingDown) throw const MediaCancelled();
      editingPlan = beginEditingRequest(
        ids,
        destination,
        resumeRequestId: resumeRequestId,
      );
      final requested = <String>{};
      for (final id in ids) {
        final local = database!.recording(id);
        if (local != null && local.workspaceId != workspace!.id) {
          throw StateError(
            'The workspace changed. Select its recordings again.',
          );
        }
        if (await _availableLocally(id)) continue;
        final shared = remoteRecordings.where((r) => r.id == id).firstOrNull;
        if (shared == null || !shared.isComplete) {
          throw StateError(
            'Some footage is still being shared or is unavailable. Refresh your workspace and try again.',
          );
        }
        exportPhase = downloadingEditingFootage;
        notifyListeners();
        requested.addAll(await downloadRecording(shared));
      }
      if (requested.isNotEmpty) {
        _editingDownloadJobIds.addAll(requested);
        notifyListeners();
        await transfers!.awaitCompleted(
          requested,
          cancellation: _exportDownloadCancellation,
        );
        exportPhase = checkingDownloadedFootage;
        notifyListeners();
      }
      await _pendingSegments;
      await reconcileDownloads();
      _exportCancellation!.throwIfCancelled();
      final selected = [
        for (final id in ids)
          database!.recording(id) ??
              (throw StateError(
                'A download could not be validated. Check Transfers for recovery.',
              )),
      ];
      for (final record in selected) {
        final shared = remoteRecordings
            .where((r) => r.id == record.id && r.isComplete)
            .firstOrNull;
        if (shared != null) {
          database!.markCaptureComplete(
            record.id,
            expectedSegmentCount: shared.expectedSegmentCount!,
            endUtc: shared.endUtc,
          );
        }
        if (record.status == 'recording') {
          throw StateError(
            'Stop recording before preparing footage for editing.',
          );
        }
        if (record.captureComplete &&
            !database!.recordingMediaComplete(record.id)) {
          throw StateError(
            'Some recording parts are missing. Refresh and download the footage again.',
          );
        }
      }
      final originals = {for (final r in selected) r.id: r};
      final sessions = groupExportSessions(
        [
          for (final r in selected)
            r.copyWith(
              startUtc: r.startUtc.add(
                Duration(milliseconds: timingAdjustmentMilliseconds(r.id)),
              ),
            ),
        ],
        segmentsFor: database!.segments,
        timezone: _location(workspace!.timeZone),
      );
      final label = editingFolderLabel(ids);
      _editingTotalRecordings = selected.length;
      _editingCanContinueOffline =
          Platform.isIOS &&
          destination.isEmpty &&
          requested.isNotEmpty &&
          requested.every(
            (id) => database!.readSetting(importMarker(id)) == true,
          ) &&
          _editingSourcesAreAppOwned(selected);
      if (sessions.length == 1) {
        final output = await _prepareEditing(
          selected,
          destination,
          folderName: label,
          exportIdOverride: childEditingExportId('single'),
        );
        completeEditingRequest(output);
        return output;
      }
      if (sessions.length > 99) {
        throw StateError(
          'Choose fewer than 100 separate sessions for one export.',
        );
      }
      final batchId = editingPlan['id'] as String;
      String? batchDirectory;
      if (!Platform.isIOS) {
        final type = await FileSystemEntity.type(
          destination,
          followLinks: false,
        );
        final marker = File(p.join(destination, '.studio-editing-batch.json'));
        if (type == FileSystemEntityType.notFound) {
          await Directory(p.dirname(destination)).create(recursive: true);
          final stage = await Directory(
            p.dirname(destination),
          ).createTemp('.editing-batch-');
          await File(
            p.join(stage.path, '.studio-editing-batch.json'),
          ).writeAsString(
            jsonEncode({'schemaVersion': 1, 'editingRequestId': batchId}),
            flush: true,
          );
          await stage.rename(destination);
        } else if (type != FileSystemEntityType.directory ||
            resumeRequestId == null ||
            !await marker.exists() ||
            await marker.length() > 4096 ||
            (jsonDecode(await marker.readAsString())
                    as Map)['editingRequestId'] !=
                batchId) {
          throw StateError(
            'Choose a new export folder. Only this interrupted export’s own folder can be resumed. Existing files are preserved.',
          );
        }
        batchDirectory = destination;
      }
      final completed = <Map<String, Object?>>[];
      for (var index = 0; index < sessions.length; index++) {
        _exportCancellation!.throwIfCancelled();
        final session = sessions[index];
        final name = 'Session${(index + 1).toString().padLeft(2, '0')}';
        final output = await _prepareEditing(
          [for (final r in session.recordings) originals[r.id]!],
          Platform.isIOS ? '' : p.join(destination, session.folderLabel),
          batchId: batchId,
          batchName: label,
          sessionName: name,
          exportIdOverride: childEditingExportId('session-$index'),
        );
        _editingRecordingOffset += session.recordings.length;
        batchDirectory ??= p.dirname(output);
        completed.add({
          'label': session.label,
          'directory': p.basename(output),
          'startUtc': session.startUtc.toIso8601String(),
          'endUtc': session.endUtc.toIso8601String(),
          'recordingIds': session.recordings.map((r) => r.id).toList(),
        });
      }
      exportPhase = savingEditingFiles;
      notifyListeners();
      final batchManifest = <String, Object?>{
        'schemaVersion': 1,
        'kind': 'editingSessionCollection',
        'id': batchId,
        'workspaceTimeZone': workspace!.timeZone,
        'sessions': completed,
        'grouping':
            'Connected capture intervals after manual timing adjustments. Separate sessions retain independent timeline origins.',
      };
      await File(p.join(batchDirectory!, 'Sessions.json')).writeAsString(
        const JsonEncoder.withIndent('  ').convert(batchManifest),
        flush: true,
      );
      database!.saveExport(
        id: batchId,
        destinationPath: batchDirectory,
        manifest: batchManifest,
      );
      completeEditingRequest(batchDirectory);
      return batchDirectory;
    } catch (_) {
      if (editingPlan != null) {
        interruptEditingRequest();
        database!.writeSetting('pendingExport', {
          'state': 'interrupted',
          'recordings': ids.toList(),
        });
      }
      rethrow;
    } finally {
      exportPhase = null;
      _editingNativeFraction = null;
      _editingDownloadJobIds.clear();
      _editingCanContinueOffline = false;
      _editingRecordingOffset = 0;
      _editingTotalRecordings = 0;
      _exportCancellation = null;
      _exportDownloadCancellation = null;
      _nativeExportId = null;
      _exportCompletion = null;
      completion.complete();
      notifyListeners();
    }
  }

  bool _editingSourcesAreAppOwned(List<RecordingRecord> recordings) {
    final paths = _managedSandboxPaths;
    if (paths == null) return false;
    try {
      return recordings.every((recording) {
        final segments = database!.segments(recording.id);
        return segments.isNotEmpty &&
            segments.every((part) => File(paths.forIO(part.path)).existsSync());
      });
    } on FileSystemException {
      return false;
    }
  }

  int timingAdjustmentMilliseconds(String id) =>
      (database!.readSetting('timing.${sha256.convert(utf8.encode(id))}')
          as int?) ??
      0;
  void setTimingAdjustment(String id, double seconds) {
    if (!seconds.isFinite || seconds.abs() > 3600) {
      throw ArgumentError('Choose a timing adjustment within one hour.');
    }
    database!.writeSetting(
      'timing.${sha256.convert(utf8.encode(id))}',
      (seconds * 1000).round(),
    );
    notifyListeners();
  }

  Future<String> _prepareEditing(
    List<RecordingRecord> selected,
    String destination, {
    Duration manualOffset = Duration.zero,
    String? folderName,
    String? batchId,
    String? batchName,
    String? sessionName,
    String? exportIdOverride,
  }) async {
    if (selected.isEmpty || selected.any((r) => r.status == 'recording')) {
      throw StateError('Choose completed recordings first.');
    }
    final exportId = exportIdOverride ?? const Uuid().v4();
    _nativeExportId = exportId;
    _editingNativeFraction = null;
    database!.writeSetting('pendingExport', {
      'id': exportId,
      'recordings': selected.map((r) => r.id).toList(),
      'state': 'preparing',
    });
    final automaticOffsets = <String, Duration>{};
    final alignmentResults = <Map<String, Object?>>[];
    final driftEstimates = <String, WaveformDriftEstimate>{};
    final driftAnchors = <String, Duration>{};
    if (selected.length > 1 &&
        database!.readSetting('waveformAlignment') != false) {
      exportPhase = 'Matching audio across recordings';
      notifyListeners();
      final ordered = [...selected]
        ..sort((a, b) => a.startUtc.compareTo(b.startUtc));
      final reference = ordered.first;
      for (final candidate in ordered.skip(1)) {
        try {
          _exportCancellation?.throwIfCancelled();
          final earlier = await _alignRecordings(reference, candidate);
          if (earlier != null) {
            final result = earlier.result;
            final evidence = <String, Object?>{
              'recordingId': candidate.id,
              'referenceRecordingId': reference.id,
              'referenceWindowUtc': earlier.anchorUtc.toIso8601String(),
              ...result.toJson(),
            };
            if (result.accepted && result.suggestedManualAdjustment != null) {
              automaticOffsets[candidate.id] =
                  result.suggestedManualAdjustment!;
              driftAnchors[candidate.id] =
                  result.candidateAnchor ?? Duration.zero;
              final later = await _alignRecordings(
                reference,
                candidate,
                late: true,
              );
              if (later != null &&
                  later.anchorUtc.difference(earlier.anchorUtc) >=
                      const Duration(seconds: 60)) {
                final drift = WaveformDriftEstimate.fromWindows(
                  earlier: result,
                  later: later.result,
                  windowSeparation: later.anchorUtc.difference(
                    earlier.anchorUtc,
                  ),
                );
                driftEstimates[candidate.id] = drift;
                evidence['clockDrift'] = drift.toJson();
                evidence['laterWindow'] = {
                  'referenceWindowUtc': later.anchorUtc.toIso8601String(),
                  ...later.result.toJson(),
                };
              }
            }
            alignmentResults.add(evidence);
          }
        } on MediaCancelled {
          rethrow;
        } catch (_) {
          alignmentResults.add({
            'recordingId': candidate.id,
            'accepted': false,
            'reason':
                'No reliable common audio was available; clock and manual timing retained.',
          });
        }
      }
    }
    final records = [
      for (final r in selected)
        ExportRecording(
          id: r.id,
          creatorDisplayName: r.creatorName,
          startUtc: r.startUtc,
          manualOffset:
              manualOffset +
              Duration(milliseconds: timingAdjustmentMilliseconds(r.id)) +
              (automaticOffsets[r.id] ?? Duration.zero),
          measuredClockDriftPpm: driftEstimates[r.id]?.partsPerMillion,
          clockDriftConfidence: driftEstimates[r.id]?.confidence,
          driftMeasurementInterval: driftEstimates[r.id]?.windowSeparation,
          clockDriftAnchor: driftAnchors[r.id] ?? Duration.zero,
          applyMeasuredClockDrift:
              database!.readSetting('driftCorrection') != false,
          timingUncertainty: r.timing.uncertaintyUs == null
              ? null
              : Duration(microseconds: r.timing.uncertaintyUs!),
          audioTrackNames: {
            for (final track in r.audioTracks) track.index: track.name,
          },
          segments: [
            for (final part in database!.segments(r.id))
              MediaSegment(
                path: part.path,
                sequence: part.sequence,
                closed: true,
              ),
          ],
        ),
    ];
    exportPhase = 'Preparing editing files';
    notifyListeners();
    try {
      late final String output;
      late final Map<String, Object?> manifest;
      if (Platform.isIOS) {
        final result = await AppleRecordingEngine.prepareEditingExport({
          'operationId': exportId,
          'exportId': exportId,
          'folderName': ?folderName,
          'batchId': ?batchId,
          'batchName': ?batchName,
          'sessionName': ?sessionName,
          'recordings': [
            for (final r in records)
              {
                'id': r.id,
                'creatorDisplayName': r.creatorDisplayName,
                'startUtc': r.startUtc.toIso8601String(),
                'manualOffsetSeconds': r.manualOffset.inMicroseconds / 1000000,
                'timingUncertaintySeconds': r.timingUncertainty == null
                    ? null
                    : r.timingUncertainty!.inMicroseconds / 1000000,
                'measuredClockDriftPpm': r.measuredClockDriftPpm,
                'clockDriftAnchorSeconds':
                    r.clockDriftAnchor.inMicroseconds / 1000000,
                'applyMeasuredClockDrift': r.applyMeasuredClockDrift,
                'clockDriftConfidence': r.clockDriftConfidence,
                'driftMeasurementIntervalSeconds':
                    r.driftMeasurementInterval == null
                    ? null
                    : r.driftMeasurementInterval!.inMicroseconds / 1000000,
                'audioTrackNames': r.audioTrackNames.map(
                  (k, v) => MapEntry(k.toString(), v),
                ),
                'segments': [
                  for (final part in r.segments)
                    {
                      'path': part.path,
                      'sequence': part.sequence,
                      'closed': true,
                    },
                ],
              },
          ],
        });
        output = result['directory'] as String;
        manifest = Map<String, Object?>.from(result['manifest'] as Map);
      } else {
        final result =
            await MediaProcessor(
              ffmpegPath: ffmpegPath,
              ffprobePath: ffprobePath,
              recoveryDirectory: Directory(
                p.join(support.path, 'editing-recovery'),
              ),
            ).prepareExport(
              ExportRequest(
                destinationDirectory: destination,
                recordings: records,
                exportId: exportId,
              ),
              cancellation: _exportCancellation,
              onProgress: (phase, completed, _) {
                final status = editingProcessingStatus(
                  phase,
                  recordingIndex:
                      {
                        'Joining gameplay',
                        'Aligning gameplay',
                        'Extracting audio',
                        'Saving aligned audio',
                        'Verifying files',
                      }.contains(phase)
                      ? _editingRecordingOffset + completed
                      : null,
                  totalRecordings: _editingTotalRecordings,
                );
                if (exportPhase == status) return;
                exportPhase = status;
                notifyListeners();
              },
            );
        output = result.directory.path;
        manifest = result.manifest;
      }
      _editingNativeFraction = null;
      exportPhase = savingEditingFiles;
      notifyListeners();
      final enrichedManifest = {
        ...manifest,
        'audioAlignment': alignmentResults,
      };
      final manifestFile = File(p.join(output, 'Recording Manifest.json'));
      // This folder was created by this export operation; source footage is never modified.
      final enrichedFile = File('${manifestFile.path}.enriching');
      await enrichedFile.writeAsString(
        const JsonEncoder.withIndent('  ').convert(enrichedManifest),
        flush: true,
      );
      await enrichedFile.rename(manifestFile.path);
      database!.saveExport(
        id: exportId,
        destinationPath: output,
        manifest: enrichedManifest,
      );
      database!.writeSetting('pendingExport', {
        'id': exportId,
        'state': 'completed',
        'directory': output,
      });
      return output;
    } catch (_) {
      database!.writeSetting('pendingExport', {
        'id': exportId,
        'state': 'interrupted',
      });
      rethrow;
    }
  }

  Future<({WaveformAlignmentResult result, DateTime anchorUtc})?>
  _alignRecordings(
    RecordingRecord reference,
    RecordingRecord candidate, {
    bool late = false,
  }) async {
    final windows =
        <
          ({
            SegmentRecord reference,
            SegmentRecord candidate,
            DateTime refStart,
            DateTime canStart,
            DateTime overlapStart,
            Duration length,
          })
        >[];
    for (final refPart in database!.segments(reference.id)) {
      for (final canPart in database!.segments(candidate.id)) {
        final refStart = reference.startUtc.add(
          Duration(microseconds: refPart.startOffsetUs),
        );
        final canStart = candidate.startUtc.add(
          Duration(microseconds: canPart.startOffsetUs),
        );
        final refEnd = reference.startUtc.add(
          Duration(microseconds: refPart.endOffsetUs),
        );
        final canEnd = candidate.startUtc.add(
          Duration(microseconds: canPart.endOffsetUs),
        );
        final begin = refStart.isAfter(canStart) ? refStart : canStart;
        final end = refEnd.isBefore(canEnd) ? refEnd : canEnd;
        if (end.difference(begin) < const Duration(seconds: 10)) continue;
        windows.add((
          reference: refPart,
          candidate: canPart,
          refStart: refStart,
          canStart: canStart,
          overlapStart: begin,
          length: end.difference(begin),
        ));
      }
    }
    if (windows.isEmpty) return null;
    windows.sort((a, b) => a.overlapStart.compareTo(b.overlapStart));
    final window = late ? windows.last : windows.first;
    final analysisStart = late && window.length > const Duration(seconds: 70)
        ? window.length - const Duration(seconds: 70)
        : Duration.zero;
    final expected = window.canStart.difference(window.refStart);
    final refWindow =
        analysisStart +
        Duration(
          microseconds:
              (math.max(0, expected.inMicroseconds / 1000000 - 10) * 1000000)
                  .round(),
        );
    final canWindow =
        analysisStart +
        Duration(
          microseconds:
              (math.max(0, -expected.inMicroseconds / 1000000 - 10) * 1000000)
                  .round(),
        );
    final aligner = WaveformAligner(
      MediaToolchain(ffmpegPath: ffmpegPath, ffprobePath: ffprobePath),
    );
    late final WaveformAlignmentResult result;
    var actualRefStart = refWindow;
    if (!Platform.isIOS) {
      result = await aligner.align(
        referencePath: window.reference.path,
        candidatePath: window.candidate.path,
        expectedOffset: expected,
        analysisStart: analysisStart,
        cancellation: _exportCancellation,
      );
    } else {
      final ref = await AppleRecordingEngine.audioSamples(
        window.reference.path,
        refWindow.inMicroseconds / 1000000,
      );
      _exportCancellation?.throwIfCancelled();
      final can = await AppleRecordingEngine.audioSamples(
        window.candidate.path,
        canWindow.inMicroseconds / 1000000,
      );
      actualRefStart = Duration(microseconds: (ref.$2 * 1000000).round());
      result = await aligner.alignPcm(
        referenceSamples: ref.$1,
        candidateSamples: can.$1,
        sampleRate: 8000,
        expectedOffset: expected,
        referenceWindowStart: actualRefStart,
        candidateWindowStart: Duration(
          microseconds: (can.$2 * 1000000).round(),
        ),
        cancellation: _exportCancellation,
      );
    }
    // Normalize segment-local delay to recording sample-zero before comparing
    // separate windows. Different segment indexes must not look like clock drift.
    final correction = Duration(
      microseconds:
          window.reference.startOffsetUs - window.candidate.startOffsetUs,
    );
    final normalized = WaveformAlignmentResult(
      accepted: result.accepted,
      confidence: result.confidence,
      correlation: result.correlation,
      peakMargin: result.peakMargin,
      reason: result.reason,
      overlap: result.overlap,
      candidateTimelineOffset: result.candidateTimelineOffset == null
          ? null
          : result.candidateTimelineOffset! + correction,
      suggestedManualAdjustment: result.suggestedManualAdjustment,
      resolution: result.resolution,
      referenceAnchor: result.referenceAnchor == null
          ? null
          : result.referenceAnchor! +
                Duration(microseconds: window.reference.startOffsetUs),
      candidateAnchor: result.candidateAnchor == null
          ? null
          : result.candidateAnchor! +
                Duration(microseconds: window.candidate.startOffsetUs),
    );
    return (
      result: normalized,
      anchorUtc: normalized.referenceAnchor == null
          ? window.refStart.add(actualRefStart)
          : reference.startUtc.add(normalized.referenceAnchor!),
    );
  }

  Future<void> shutdown() => _shutdownWork ??= _shutdown();

  Future<void> _shutdown() async {
    _shuttingDown = true;
    _scrubTimer?.cancel();
    _scrubUpload?.cancel();
    closeScrubPlayer();
    detachHighlightShortcuts();
    discordVoice.removeListener(_voiceActivityChanged);
    if (voiceTrial) await discordVoice.end();
    _clockCancellation?.cancel();
    _mediaCancellation.cancel();
    _exportCancellation?.cancel();
    _exportDownloadCancellation?.cancel();
    try {
      await _initializationWork;
    } catch (_) {
      error ??=
          'The workspace could not finish opening. Existing recordings have been kept.';
    }
    await _cancelEditingRecovery();
    await cancelExport();
    if (_nativeFinishedSplitId != null) {
      await AppleRecordingEngine.cancelFinishedMediaSplit(
        _nativeFinishedSplitId!,
      );
    }
    await _exportCompletion?.future;
    _poll?.cancel();
    await _engineEvents?.cancel();
    await _transferEvents?.cancel();
    await _broadcastChanges?.cancel();
    await _pollWork;
    while (_engineTasks.isNotEmpty) {
      await Future.wait(_engineTasks.toList());
    }
    try {
      await _fileShareWork;
    } catch (_) {
      /* Cancellation retains the original file. */
    }
    await _pendingSegments;
    await _thumbnailQueue.close();
    await _overlayFeeds?.close();
    _overlayFeeds = null;
    await broadcast?.dispose();
    await recorder?.dispose();
    await transfers?.close();
    await connections?.close();
    connections = null;
    transferDatabase?.close();
    database?.close();
  }

  static String messageFor(Object e) {
    if (e is PlatformException) {
      return e.message?.trim().isNotEmpty == true
          ? e.message!
          : 'Your recording equipment needs attention. Check its connection and permissions.';
    }
    if (e is MissingPluginException) {
      return 'This native feature is unavailable in this installation. Repair the app and try again.';
    }
    if (e is ArgumentError) {
      return e.message?.toString() ??
          'Check the selected setting and try again.';
    }
    if (e is ObsException) return e.message;
    if (e is StateError) return e.message;
    if (e is FormatException) return e.message;
    if (e is FileSystemException) {
      if (Platform.isIOS && e.osError?.errorCode == 28) {
        return 'Your iPad is full. Free space in Settings → General → iPad Storage, then try again. Keep Studio installed to protect unfinished uploads.';
      }
      return 'The file or folder could not be accessed. Check the drive, available space and permissions. Existing footage has been kept.';
    }
    return e.toString().replaceFirst(
      RegExp(r'^(Unsupported operation|Exception):\s*'),
      '',
    );
  }
}
