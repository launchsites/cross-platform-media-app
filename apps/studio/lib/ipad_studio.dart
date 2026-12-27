part of 'main.dart';

class _IpadStudioNavigation extends StatefulWidget {
  const _IpadStudioNavigation({
    required this.selectedIndex,
    required this.onSelected,
  });

  final int selectedIndex;
  final ValueChanged<int> onSelected;

  @override
  State<_IpadStudioNavigation> createState() => _IpadStudioNavigationState();
}

class _IpadStudioNavigationState extends State<_IpadStudioNavigation> {
  static const _apple = MethodChannel('media_workspace/apple');
  static const _viewType = 'media_workspace/apple/liquid-glass-navigation';
  static const _timeout = Duration(seconds: 2);
  static const _destinations = [
    (Icons.fiber_manual_record_outlined, 'Record'),
    (Icons.video_library_outlined, 'Gallery'),
    (Icons.settings_outlined, 'Settings'),
  ];
  var _appearance = (
    dark: false,
    highContrast: false,
    reduceMotion: false,
    labelSize: 13.0,
  );
  MethodChannel? _nativeChannel;
  bool _supportsNative = false;
  bool _nativeReady = false;

  Map<String, Object> get _configuration => {
    'selectedIndex': widget.selectedIndex,
    'dark': _appearance.dark,
    'highContrast': _appearance.highContrast,
    'reduceMotion': _appearance.reduceMotion,
    'labelSize': _appearance.labelSize,
  };

  @override
  void initState() {
    super.initState();
    if (Platform.isIOS) unawaited(_checkNativeSupport());
  }

  Future<void> _checkNativeSupport() async {
    try {
      final supported = await _apple
          .invokeMethod<bool>('supportsLiquidGlassNavigation')
          .timeout(_timeout);
      if (mounted && supported == true) {
        setState(() => _supportsNative = true);
      }
    } on MissingPluginException {
      // The Flutter bar is already in use.
    } on PlatformException {
      // The Flutter bar is already in use.
    } on TimeoutException {
      // The Flutter bar is already in use.
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final appearance = (
      dark: Theme.of(context).brightness == ui.Brightness.dark,
      highContrast: MediaQuery.highContrastOf(context),
      reduceMotion: MediaQuery.disableAnimationsOf(context),
      labelSize: MediaQuery.textScalerOf(context).scale(13).clamp(12.0, 42.0),
    );
    if (appearance != _appearance) {
      _appearance = appearance;
      if (_nativeChannel case final channel?) {
        unawaited(_configureNative(channel));
      }
    }
  }

  @override
  void didUpdateWidget(covariant _IpadStudioNavigation oldWidget) {
    super.didUpdateWidget(oldWidget);
    final channel = _nativeChannel;
    if (channel != null && oldWidget.selectedIndex != widget.selectedIndex) {
      unawaited(_configureNative(channel));
    }
  }

  void _onPlatformViewCreated(int id) {
    if (!mounted || !_supportsNative) return;
    final channel = MethodChannel('$_viewType/$id');
    _nativeChannel?.setMethodCallHandler(null);
    _nativeChannel = channel;
    channel.setMethodCallHandler((call) async {
      if (!mounted || !identical(_nativeChannel, channel)) return;
      final index = call.arguments;
      if (call.method == 'select' &&
          index is int &&
          index >= 0 &&
          index < _destinations.length) {
        widget.onSelected(index);
      }
    });
    unawaited(_configureNative(channel));
  }

  Future<void> _configureNative(MethodChannel channel) async {
    try {
      await channel
          .invokeMethod<void>('configure', _configuration)
          .timeout(_timeout);
      if (mounted && identical(_nativeChannel, channel) && !_nativeReady) {
        setState(() => _nativeReady = true);
      }
    } on MissingPluginException {
      _useFallback(channel);
    } on PlatformException {
      _useFallback(channel);
    } on TimeoutException {
      _useFallback(channel);
    }
  }

  void _useFallback(MethodChannel channel) {
    if (!mounted || !identical(_nativeChannel, channel)) return;
    channel.setMethodCallHandler(null);
    _nativeChannel = null;
    setState(() {
      _supportsNative = false;
      _nativeReady = false;
    });
  }

  @override
  void dispose() {
    _nativeChannel?.setMethodCallHandler(null);
    _nativeChannel = null;
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SafeArea(
    top: false,
    minimum: const EdgeInsets.fromLTRB(16, 6, 16, 12),
    child: Align(
      alignment: Alignment.bottomCenter,
      heightFactor: 1,
      child: ConstrainedBox(
        key: const ValueKey('ipad-studio-navigation'),
        constraints: const BoxConstraints(maxWidth: 580),
        child: _supportsNative
            ? SizedBox(
                width: double.infinity,
                height: 82 + _appearance.labelSize * 2.4,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    UiKitView(
                      viewType: _viewType,
                      creationParams: _configuration,
                      creationParamsCodec: const StandardMessageCodec(),
                      onPlatformViewCreated: _onPlatformViewCreated,
                    ),
                    if (!_nativeReady) _flutterBar(context),
                  ],
                ),
              )
            : _flutterBar(context),
      ),
    ),
  );

  Widget _flutterBar(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    const radius = BorderRadius.all(Radius.circular(28));
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: radius,
        boxShadow: [
          if (!_appearance.highContrast)
            BoxShadow(
              color: colors.shadow.withValues(alpha: .13),
              blurRadius: 20,
              offset: const Offset(0, 5),
            ),
        ],
      ),
      child: Material(
        color: colors.surfaceContainerHigh,
        shape: RoundedRectangleBorder(
          borderRadius: radius,
          side: BorderSide(
            color: _appearance.highContrast
                ? colors.outline
                : colors.outlineVariant,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: Padding(
          padding: const EdgeInsets.all(6),
          child: Row(
            children: [
              for (final (index, (icon, label)) in _destinations.indexed)
                Expanded(
                  child: _flutterTab(
                    theme,
                    index: index,
                    icon: icon,
                    label: label,
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _flutterTab(
    ThemeData theme, {
    required int index,
    required IconData icon,
    required String label,
  }) {
    final selected = widget.selectedIndex == index;
    final colors = theme.colorScheme;
    final foreground = selected
        ? colors.onSecondaryContainer
        : colors.onSurfaceVariant;
    final radius = BorderRadius.circular(22);
    return Semantics(
      button: true,
      selected: selected,
      child: Ink(
        decoration: BoxDecoration(
          color: selected ? colors.secondaryContainer : null,
          borderRadius: radius,
        ),
        child: InkWell(
          borderRadius: radius,
          splashFactory: _appearance.reduceMotion
              ? NoSplash.splashFactory
              : null,
          onTap: () => widget.onSelected(index),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(icon, size: 34, color: foreground),
                const SizedBox(height: 5),
                Text(
                  label,
                  textAlign: TextAlign.center,
                  style: theme.textTheme.titleMedium?.copyWith(
                    color: foreground,
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _IpadRecordPage extends StatefulWidget {
  const _IpadRecordPage({
    required this.model,
    required this.showDecemberAccent,
    required this.feedback,
    required this.start,
    required this.stop,
    required this.chooseSource,
    required this.reconnect,
    required this.chooseQuality,
    required this.chooseSharing,
    required this.openTransfers,
    required this.toggleStreaming,
    required this.setAutoShare,
  });

  final WorkspaceController model;
  final bool showDecemberAccent;
  final List<Widget> feedback;
  final VoidCallback start, stop, chooseSource, reconnect, chooseQuality;
  final VoidCallback chooseSharing, openTransfers, toggleStreaming;
  final ValueChanged<bool> setAutoShare;

  @override
  State<_IpadRecordPage> createState() => _IpadRecordPageState();
}

class _IpadRecordPageState extends State<_IpadRecordPage> {
  Timer? _previewTimer;
  bool _showPreview = false;

  void _setup({bool guide = false}) {
    if (_showPreview) _togglePreview();
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        fullscreenDialog: true,
        builder: (c) => CaptureGuide(
          startAtPermissions: !guide,
          model: widget.model,
          onClose: () => Navigator.of(c).pop(),
          onFinish: () => Navigator.of(c).pop(),
        ),
      ),
    );
  }

  void _togglePreview() {
    _previewTimer?.cancel();
    setState(() => _showPreview = !_showPreview);
    if (_showPreview) {
      _previewTimer = Timer(const Duration(seconds: 12), () {
        if (mounted) setState(() => _showPreview = false);
      });
    }
  }

  @override
  void dispose() {
    _previewTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final m = widget.model;
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final starting = m.phase == CapturePhase.starting;
    final saving = m.finalizingCapture || m.phase == CapturePhase.stopping;
    final active = starting || m.recording || saving;
    final streaming = m.broadcastHealth.active;
    final streamDestination = m.broadcastDestinationName;
    final signal = m.ipadVideoSignalReady;
    final ready = signal == true || m.canRecord;
    final awaitingEquipment = !ready && !active;
    final controlsLocked = m.busy || streaming;
    final (status, detail, statusIcon) = switch ((m.recording, signal)) {
      _ when saving => ('Saving recording…', null, Icons.save_outlined),
      _ when starting => ('Starting recording…', null, Icons.hourglass_top),
      (true, false) => (
        'Video signal lost',
        'Check the HDMI IN connection. Elapsed · ${_duration(m.duration)}',
        Icons.link_off_rounded,
      ),
      (true, _) => (
        'Recording · ${_duration(m.duration)}',
        null,
        Icons.fiber_manual_record,
      ),
      (_, true) => (
        'Video connected',
        m.canRecord ? null : m.captureStatus,
        Icons.check_rounded,
      ),
      _
          when m.phase == CapturePhase.disconnected ||
              (m.recorder?.source == null && m.sources.isEmpty) =>
        (
          'Connect your capture card',
          'Plug the capture card into your iPad.',
          Icons.videocam_off_outlined,
        ),
      _ when m.recorder?.source == null => (
        'Choose a video source',
        null,
        Icons.videocam_outlined,
      ),
      _ => (
        'Waiting for video signal',
        'Turn on your console and check that the HDMI cable is plugged into HDMI IN.',
        Icons.link_off_rounded,
      ),
    };
    final workspace = m.workspace;
    final sharingConfigured =
        workspace != null && m.sharingConfigured(workspace);
    final autoShare = workspace?.autoShare == true;
    final estimate = m.estimatedCapacitySeconds;
    final remaining = estimate != null && estimate.isFinite ? estimate : null;
    final storage = m.availableBytes;
    final lowStorage =
        (storage != null && storage < 3600000000) ||
        (remaining != null && remaining <= 600);
    final signalStatus = Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Container(
          width: 52,
          height: 52,
          decoration: BoxDecoration(
            color: m.recording
                ? colors.errorContainer
                : signal == true
                ? const Color(0xff13855a)
                : colors.primaryContainer,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Icon(
            statusIcon,
            size: 28,
            color: m.recording
                ? colors.onErrorContainer
                : signal == true
                ? Colors.white
                : colors.onPrimaryContainer,
          ),
        ),
        const SizedBox(width: 14),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                status,
                style: theme.textTheme.headlineMedium?.copyWith(
                  fontWeight: FontWeight.w700,
                ),
              ),
              if (detail != null) ...[
                const SizedBox(height: 4),
                Text(detail, style: theme.textTheme.bodyLarge),
              ],
            ],
          ),
        ),
        if (widget.showDecemberAccent) ...[
          const SizedBox(width: 10),
          Icon(
            Icons.ac_unit_rounded,
            key: const ValueKey('december-accent'),
            color: colors.tertiary,
            size: 22,
          ),
        ],
      ],
    );

    final controls = <Widget>[
      if (signal == true || _showPreview)
        _controlRow(
          icon: _showPreview
              ? Icons.visibility_off_outlined
              : Icons.visibility_outlined,
          title: _showPreview ? 'Hide picture' : 'Check picture',
          onTap: _togglePreview,
        ),
      if (!active && signal != true && m.recorder?.source != null)
        _controlRow(
          icon: Icons.refresh_rounded,
          title: 'Reconnect',
          onTap: controlsLocked ? null : widget.reconnect,
        ),
      if (!active)
        _controlRow(
          icon: Icons.videocam_outlined,
          title: 'Video source',
          detail: m.recorder?.source?.name,
          onTap: controlsLocked ? null : widget.chooseSource,
        ),
      if (!active && ready) ...[
        _controlRow(
          icon: Icons.high_quality_outlined,
          title: 'Quality',
          detail: switch (m.recordingQuality) {
            'standard' => 'Smaller files',
            'best' => 'Best',
            _ => 'Good',
          },
          onTap: controlsLocked ? null : widget.chooseQuality,
        ),
        if (sharingConfigured)
          SwitchListTile.adaptive(
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 20,
              vertical: 8,
            ),
            secondary: _badge(Icons.cloud_upload_outlined),
            title: Text('Auto-upload', style: _controlTitle(theme)),
            subtitle: Text(m.sharingDestination),
            value: autoShare,
            onChanged: controlsLocked ? null : widget.setAutoShare,
          )
        else
          _controlRow(
            icon: Icons.cloud_upload_outlined,
            title: 'Auto-upload',
            detail: 'Choose a destination',
            onTap: controlsLocked ? null : widget.chooseSharing,
          ),
        if (sharingConfigured && autoShare)
          SwitchListTile.adaptive(
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 20,
              vertical: 4,
            ),
            secondary: _badge(Icons.schedule),
            title: Text('Upload after recording', style: _controlTitle(theme)),
            subtitle: const Text(
              'Pause transfers while recording. Resume automatically when you stop.',
            ),
            value: m.waitUntilStopped,
            onChanged: controlsLocked ? null : m.setWaitUntilStopped,
          ),
      ] else if (active)
        _controlRow(
          icon: Icons.cloud_upload_outlined,
          title: 'Transfers',
          detail: _uploadStatus(m, autoShare),
          onTap: widget.openTransfers,
        ),
      if (streaming ||
          m.streamingBusy ||
          streamDestination != null ||
          (ready && !active))
        _controlRow(
          icon: Icons.sensors,
          title: m.streamingBusy
              ? 'Connecting…'
              : streaming
              ? 'Stop streaming'
              : streamDestination == null
              ? 'Set up streaming'
              : 'Go live',
          detail: streaming && (m.broadcastHealth.congestion ?? 0) >= .2
              ? m.transfers?.holdReason == TransferHoldReason.networkCongestion
                    ? 'Stream connection is unstable. Sharing is paused.'
                    : 'Stream connection is unstable.'
              : streamDestination,
          onTap: m.streamingBusy || (m.busy && !streaming)
              ? null
              : widget.toggleStreaming,
        ),
    ];

    return LayoutBuilder(
      builder: (context, viewport) {
        final largeText = MediaQuery.textScalerOf(context).scale(1) > 1.3;
        // Base the portrait inset on the viewport alone so the button keeps the
        // same position when recording replaces the setup rows below it.
        final topInset =
            !awaitingEquipment &&
                !largeText &&
                viewport.maxHeight > viewport.maxWidth
            ? ((viewport.maxHeight - 520) / 2).clamp(0.0, 164.0)
            : 0.0;
        return SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(20, 12 + topInset, 20, 24),
          child: Center(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxWidth: 670,
                minHeight: awaitingEquipment
                    ? math.max(0, viewport.maxHeight - 36)
                    : 0,
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisAlignment: awaitingEquipment
                    ? MainAxisAlignment.center
                    : MainAxisAlignment.start,
                children: [
                  Material(
                    color: colors.surfaceContainerLow.withValues(alpha: .9),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(28),
                      side: BorderSide(
                        color: colors.outlineVariant.withValues(alpha: .5),
                      ),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.all(20),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          if (awaitingEquipment) ...[
                            signalStatus,
                            const SizedBox(height: 20),
                          ],
                          FilledButton.icon(
                            key: const ValueKey('ipad-record-action'),
                            style: FilledButton.styleFrom(
                              minimumSize: const Size(48, 88),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 16,
                              ),
                              shape: const StadiumBorder(),
                              textStyle: theme.textTheme.headlineSmall
                                  ?.copyWith(fontWeight: FontWeight.w700),
                              backgroundColor: m.recording
                                  ? colors.error
                                  : null,
                              foregroundColor: m.recording
                                  ? colors.onError
                                  : null,
                            ),
                            onPressed:
                                m.busy ||
                                    starting ||
                                    saving ||
                                    (awaitingEquipment && controlsLocked)
                                ? null
                                : m.recording
                                ? widget.stop
                                : awaitingEquipment
                                ? _setup
                                : m.canRecord
                                ? widget.start
                                : null,
                            icon: Icon(
                              awaitingEquipment
                                  ? Icons.cable_rounded
                                  : m.recording
                                  ? Icons.stop_rounded
                                  : Icons.radio_button_checked_rounded,
                              size: 32,
                            ),
                            label: Text(
                              saving
                                  ? 'Saving recording…'
                                  : starting
                                  ? 'Starting recording…'
                                  : m.recording
                                  ? 'Stop recording'
                                  : awaitingEquipment
                                  ? 'Set up capture card'
                                  : 'Start recording',
                              textAlign: TextAlign.center,
                            ),
                          ),
                          if (awaitingEquipment) ...[
                            const SizedBox(height: 16),
                            TextButton.icon(
                              onPressed: controlsLocked
                                  ? null
                                  : () => _setup(guide: true),
                              icon: const Icon(Icons.help_outline_rounded),
                              label: const Text('Help me connect'),
                            ),
                          ] else ...[
                            const SizedBox(height: 22),
                            signalStatus,
                          ],
                        ],
                      ),
                    ),
                  ),
                  if (m.recording) _highlightButton(context, m),
                  if (voiceTrial) VoicePanel(m.discordVoice),
                  if (widget.feedback.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    ...widget.feedback,
                  ],
                  if (lowStorage && (storage != null || remaining != null)) ...[
                    const SizedBox(height: 14),
                    Text(
                      remaining == null
                          ? '${_bytes(storage!)} free on this iPad.'
                          : remaining < 60
                          ? 'Less than a minute of recording space left.'
                          : 'About ${(remaining / 60).floor()} minutes of recording space left.',
                      style: theme.textTheme.bodyLarge?.copyWith(
                        color: colors.error,
                      ),
                    ),
                  ],
                  if (_showPreview) ...[
                    const SizedBox(height: 16),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(18),
                      child: AspectRatio(
                        aspectRatio: 16 / 9,
                        child: ColoredBox(
                          color: const Color(0xff101116),
                          child: CapturePreview(model: m),
                        ),
                      ),
                    ),
                  ],
                  if (controls.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    Material(
                      color: colors.surfaceContainerLow.withValues(alpha: .9),
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(24),
                        side: BorderSide(
                          color: colors.outlineVariant.withValues(alpha: .5),
                        ),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: Column(
                        children: [
                          for (final (index, control) in controls.indexed) ...[
                            if (index > 0)
                              const Divider(indent: 20, endIndent: 20),
                            control,
                          ],
                        ],
                      ),
                    ),
                  ],
                  if (m.audioNames['game'] case final name?)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text('Capture audio · $name'),
                          if (m.audioMeters
                                  .where((a) => a['slot'] == 'game')
                                  .firstOrNull
                              case final audio?)
                            LinearProgressIndicator(
                              value: (audio['peak'] as num).toDouble().clamp(
                                0,
                                1,
                              ),
                              semanticsLabel: 'Capture audio activity',
                            ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  TextStyle? _controlTitle(ThemeData theme) =>
      theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w600);

  Widget _badge(IconData icon) {
    if (Theme.of(context).brightness == Brightness.dark) {
      final color = switch (icon) {
        Icons.high_quality_outlined => const Color(0xffffce62),
        Icons.cloud_upload_outlined => const Color(0xff58e7e0),
        Icons.videocam_outlined => const Color(0xffff7379),
        _ => const Color(0xff87baff),
      };
      return Container(
        width: 44,
        height: 44,
        decoration: BoxDecoration(
          color: Theme.of(context).colorScheme.surfaceContainerHigh,
          shape: BoxShape.circle,
        ),
        child: Icon(icon, color: color, size: 26),
      );
    }
    final tint = switch (icon) {
      Icons.high_quality_outlined => const Color(0xff7253db),
      Icons.cloud_upload_outlined => const Color(0xff007f87),
      Icons.videocam_outlined => const Color(0xff196ce2),
      _ => const Color(0xff446182),
    };
    return Container(
      width: 36,
      height: 36,
      decoration: BoxDecoration(
        color: tint,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Icon(icon, size: 22, color: Colors.white),
    );
  }

  Widget _controlRow({
    required IconData icon,
    required String title,
    String? detail,
    required VoidCallback? onTap,
  }) {
    final theme = Theme.of(context);
    return ListTile(
      minTileHeight: 64,
      contentPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 4),
      leading: Opacity(opacity: onTap == null ? .45 : 1, child: _badge(icon)),
      title: Text(title, style: _controlTitle(theme)),
      subtitle: detail == null ? null : Text(detail),
      trailing: onTap == null ? null : const Icon(Icons.chevron_right),
      onTap: onTap,
    );
  }

  String _uploadStatus(WorkspaceController model, bool autoShare) {
    if (model.waitingForRecording) return 'Uploads resume when you stop';
    final uploads = model.jobs.where(
      (job) => job.direction == TransferDirection.upload,
    );
    if (uploads.any((job) => job.status == TransferStatus.uploading)) {
      return 'Uploading';
    }
    if (uploads.any((job) => !job.terminal)) {
      return 'Uploads waiting';
    }
    return autoShare ? 'Auto-upload on' : 'Auto-upload off';
  }
}
