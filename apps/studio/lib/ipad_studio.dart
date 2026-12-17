part of 'main.dart';

class _IpadStudioNavigation extends StatelessWidget {
  const _IpadStudioNavigation({
    required this.selectedIndex,
    required this.onSelected,
  });

  final int selectedIndex;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final highContrast = MediaQuery.highContrastOf(context);
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    const radius = BorderRadius.all(Radius.circular(28));
    final shape = RoundedRectangleBorder(
      borderRadius: radius,
      side: BorderSide(
        color: highContrast ? colors.outline : colors.outlineVariant,
      ),
    );
    const destinations = [
      (Icons.fiber_manual_record_outlined, 'Record'),
      (Icons.video_library_outlined, 'Gallery'),
      (Icons.settings_outlined, 'Settings'),
    ];
    return SafeArea(
      top: false,
      minimum: const EdgeInsets.fromLTRB(16, 6, 16, 12),
      child: Align(
        alignment: Alignment.bottomCenter,
        heightFactor: 1,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: DecoratedBox(
            key: const ValueKey('ipad-studio-navigation'),
            decoration: BoxDecoration(
              borderRadius: radius,
              boxShadow: [
                if (!highContrast)
                  BoxShadow(
                    color: colors.shadow.withValues(alpha: .13),
                    blurRadius: 20,
                    offset: const Offset(0, 5),
                  ),
              ],
            ),
            child: Material(
              color: colors.surfaceContainerHigh,
              shape: shape,
              clipBehavior: Clip.antiAlias,
              child: Padding(
                padding: const EdgeInsets.all(6),
                child: Row(
                  children: [
                    for (final (index, (icon, label)) in destinations.indexed)
                      Expanded(
                        child: Semantics(
                          button: true,
                          selected: selectedIndex == index,
                          child: Ink(
                            decoration: BoxDecoration(
                              color: selectedIndex == index
                                  ? colors.secondaryContainer
                                  : null,
                              borderRadius: BorderRadius.circular(22),
                            ),
                            child: InkWell(
                              borderRadius: BorderRadius.circular(22),
                              splashFactory: reduceMotion
                                  ? NoSplash.splashFactory
                                  : null,
                              onTap: () => onSelected(index),
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 4,
                                  vertical: 8,
                                ),
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      icon,
                                      color: selectedIndex == index
                                          ? colors.onSecondaryContainer
                                          : colors.onSurfaceVariant,
                                    ),
                                    const SizedBox(height: 3),
                                    Text(
                                      label,
                                      textAlign: TextAlign.center,
                                      style: theme.textTheme.labelLarge
                                          ?.copyWith(
                                            color: selectedIndex == index
                                                ? colors.onSecondaryContainer
                                                : colors.onSurfaceVariant,
                                          ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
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
    );
  }
}

class _IpadRecordPage extends StatefulWidget {
  const _IpadRecordPage({
    required this.model,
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
  final VoidCallback start, stop, chooseSource, reconnect, chooseQuality;
  final VoidCallback chooseSharing, openTransfers, toggleStreaming;
  final ValueChanged<bool> setAutoShare;

  @override
  State<_IpadRecordPage> createState() => _IpadRecordPageState();
}

class _IpadRecordPageState extends State<_IpadRecordPage> {
  Timer? _previewTimer;
  bool _showPreview = false;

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
    final previewAvailable = signal == true || _showPreview;
    final (status, detail) = switch ((m.recording, signal)) {
      _ when saving => ('Saving recording…', null),
      _ when starting => ('Starting recording…', null),
      (true, false) => (
        'Video signal lost',
        'Check your console and the cable in HDMI IN. Open Gallery to see completed footage.',
      ),
      (true, _) => ('Recording · ${_duration(m.duration)}', null),
      (_, true) => (
        'Video connected',
        m.canRecord ? 'Check the picture before you start.' : m.captureStatus,
      ),
      _
          when m.phase == CapturePhase.disconnected ||
              (m.recorder?.source == null && m.sources.isEmpty) =>
        ('Connect your capture card', 'Plug the capture card into your iPad.'),
      _ when m.recorder?.source == null => (
        'Choose a video source',
        'Select your capture card to check its video signal.',
      ),
      _ => (
        'Waiting for video signal',
        'Turn on your console and check that the HDMI cable is plugged into HDMI IN.',
      ),
    };
    final workspace = m.workspace;
    final sharingConfigured =
        workspace != null && m.sharingConfigured(workspace);
    final autoShare = workspace?.autoShare == true;
    final remaining = m.estimatedCapacitySeconds;
    final storage = m.availableBytes;
    final lowStorage =
        (storage != null && storage < 3600000000) ||
        (remaining != null && remaining <= 600);
    final signalStatus = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(status, style: theme.textTheme.headlineSmall),
        if (detail != null) ...[
          const SizedBox(height: 6),
          Text(detail, style: theme.textTheme.bodyLarge),
        ],
      ],
    );

    return LayoutBuilder(
      builder: (context, viewport) => SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(20, 8, 20, 24),
        child: Center(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: 720,
              minHeight: awaitingEquipment
                  ? math.max(0, viewport.maxHeight - 32)
                  : 0,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisAlignment: awaitingEquipment
                  ? MainAxisAlignment.center
                  : MainAxisAlignment.start,
              children: [
                Material(
                  color: colors.surfaceContainerLow,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(26),
                    side: BorderSide(color: colors.outlineVariant),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(20),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (awaitingEquipment) ...[
                          signalStatus,
                          const SizedBox(height: 18),
                        ],
                        FilledButton.icon(
                          key: const ValueKey('ipad-record-action'),
                          style: FilledButton.styleFrom(
                            minimumSize: const Size(48, 76),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 16,
                            ),
                            textStyle: theme.textTheme.titleLarge?.copyWith(
                              fontWeight: FontWeight.w600,
                            ),
                            backgroundColor: m.recording ? colors.error : null,
                            foregroundColor: m.recording
                                ? colors.onError
                                : null,
                          ),
                          onPressed: m.busy || starting || saving
                              ? null
                              : m.recording
                              ? widget.stop
                              : m.canRecord
                              ? widget.start
                              : null,
                          icon: Icon(
                            m.recording
                                ? Icons.stop_rounded
                                : Icons.fiber_manual_record,
                          ),
                          label: Text(
                            saving
                                ? 'Saving recording…'
                                : starting
                                ? 'Starting recording…'
                                : m.recording
                                ? 'Stop recording'
                                : 'Start recording',
                            textAlign: TextAlign.center,
                          ),
                        ),
                        if (!awaitingEquipment) ...[
                          const SizedBox(height: 22),
                          signalStatus,
                        ],
                        if (m.recording && signal == false) ...[
                          const SizedBox(height: 6),
                          Text('Elapsed · ${_duration(m.duration)}'),
                        ],
                        if (previewAvailable || !active) ...[
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 8,
                            runSpacing: 6,
                            children: [
                              if (previewAvailable)
                                TextButton.icon(
                                  onPressed: _togglePreview,
                                  icon: Icon(
                                    _showPreview
                                        ? Icons.visibility_off_outlined
                                        : Icons.visibility_outlined,
                                  ),
                                  label: Text(
                                    _showPreview
                                        ? 'Hide picture'
                                        : 'Check picture',
                                  ),
                                ),
                              if (!active && signal != true)
                                TextButton.icon(
                                  onPressed: m.busy || streaming
                                      ? null
                                      : widget.reconnect,
                                  icon: const Icon(Icons.refresh),
                                  label: const Text('Reconnect'),
                                ),
                              if (!active)
                                TextButton.icon(
                                  onPressed: m.busy || streaming
                                      ? null
                                      : widget.chooseSource,
                                  icon: const Icon(Icons.videocam_outlined),
                                  label: const Text('Video source'),
                                ),
                            ],
                          ),
                        ],
                        if (_showPreview) ...[
                          const SizedBox(height: 10),
                          ClipRRect(
                            borderRadius: BorderRadius.circular(14),
                            child: AspectRatio(
                              aspectRatio: 16 / 9,
                              child: ColoredBox(
                                color: const Color(0xff101116),
                                child: CapturePreview(model: m),
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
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
                if (!active && ready) ...[
                  const SizedBox(height: 14),
                  ListTile(
                    leading: const Icon(Icons.high_quality_outlined),
                    title: const Text('Quality'),
                    subtitle: Text(switch (m.recordingQuality) {
                      'standard' => 'Smaller files',
                      'best' => 'Best',
                      _ => 'Good',
                    }),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: m.busy || streaming ? null : widget.chooseQuality,
                  ),
                  SwitchListTile.adaptive(
                    secondary: const Icon(Icons.cloud_upload_outlined),
                    title: const Text('Auto-upload'),
                    subtitle: Text(
                      sharingConfigured
                          ? 'Destination · ${m.sharingDestination}'
                          : 'Choose a destination in Settings.',
                    ),
                    value: autoShare,
                    onChanged: sharingConfigured && !m.busy && !streaming
                        ? widget.setAutoShare
                        : null,
                  ),
                  if (!sharingConfigured)
                    Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: TextButton(
                        onPressed: widget.chooseSharing,
                        child: const Text('Sharing settings'),
                      ),
                    ),
                ] else if (active)
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: TextButton.icon(
                      onPressed: widget.openTransfers,
                      icon: const Icon(Icons.cloud_upload_outlined),
                      label: Text(_uploadStatus(m, autoShare)),
                    ),
                  ),
                if (m.audioNames['game'] case final name?)
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      vertical: 8,
                      horizontal: 16,
                    ),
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
                if (streaming || m.streamingBusy || streamDestination != null)
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: TextButton.icon(
                      onPressed: m.streamingBusy || (m.busy && !streaming)
                          ? null
                          : widget.toggleStreaming,
                      icon: const Icon(Icons.sensors),
                      label: Text(
                        m.streamingBusy
                            ? 'Connecting…'
                            : streaming
                            ? 'Stop streaming'
                            : 'Go live',
                      ),
                    ),
                  ),
                if (streaming && streamDestination != null)
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: Text(
                      '$streamDestination · ${m.broadcastHealth.phase}',
                    ),
                  ),
                if (streaming && (m.broadcastHealth.congestion ?? 0) >= .2)
                  const Padding(
                    padding: EdgeInsets.symmetric(horizontal: 16),
                    child: Text(
                      'Stream connection is unstable. Sharing is paused.',
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  String _uploadStatus(WorkspaceController model, bool autoShare) {
    final uploads = model.jobs.where(
      (job) => job.direction == TransferDirection.upload,
    );
    if (uploads.any((job) => job.status == TransferStatus.uploading)) {
      return 'Uploading · Transfers';
    }
    if (uploads.any((job) => !job.terminal)) {
      return 'Uploads waiting · Transfers';
    }
    return autoShare
        ? 'Auto-upload on · Transfers'
        : 'Auto-upload off · Transfers';
  }
}
