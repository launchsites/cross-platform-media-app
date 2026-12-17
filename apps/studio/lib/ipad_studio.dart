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
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Container(
          width: 52,
          height: 52,
          decoration: BoxDecoration(
            color: m.recording
                ? colors.errorContainer
                : colors.primaryContainer,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Icon(
            statusIcon,
            size: 28,
            color: m.recording
                ? colors.onErrorContainer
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
      if (!active && signal != true)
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
            secondary: Icon(Icons.cloud_upload_outlined, color: colors.primary),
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
      ] else if (active)
        _controlRow(
          icon: Icons.cloud_upload_outlined,
          title: 'Transfers',
          detail: _uploadStatus(m, autoShare),
          onTap: widget.openTransfers,
        ),
      if (streaming || m.streamingBusy || streamDestination != null)
        _controlRow(
          icon: Icons.sensors,
          title: m.streamingBusy
              ? 'Connecting…'
              : streaming
              ? 'Stop streaming'
              : 'Go live',
          detail: streaming && (m.broadcastHealth.congestion ?? 0) >= .2
              ? m.sharingPausedForCapture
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
                    color: colors.surfaceContainerLow,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(28),
                      side: BorderSide(color: colors.outlineVariant),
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
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(18),
                              ),
                              textStyle: theme.textTheme.headlineSmall
                                  ?.copyWith(fontWeight: FontWeight.w700),
                              backgroundColor: m.recording
                                  ? colors.error
                                  : null,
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
                              size: 26,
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
                        ],
                      ),
                    ),
                  ),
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
                      color: colors.surfaceContainerLow,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(24),
                        side: BorderSide(color: colors.outlineVariant),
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
      leading: Icon(
        icon,
        color: onTap == null ? null : theme.colorScheme.primary,
      ),
      title: Text(title, style: _controlTitle(theme)),
      subtitle: detail == null ? null : Text(detail),
      trailing: onTap == null ? null : const Icon(Icons.chevron_right),
      onTap: onTap,
    );
  }

  String _uploadStatus(WorkspaceController model, bool autoShare) {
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
