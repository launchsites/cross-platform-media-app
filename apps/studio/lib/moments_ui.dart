part of 'main.dart';

Widget _highlightButton(
  BuildContext context,
  WorkspaceController m,
) => PopupMenuButton<int>(
  tooltip: 'Save a highlight',
  onSelected: (seconds) async {
    final messenger = ScaffoldMessenger.of(context);
    try {
      final undo = await m.markLast(Duration(seconds: seconds));
      if (!messenger.mounted) return;
      messenger.showSnackBar(
        SnackBar(
          content: const Text('Saved to Gallery → Clips'),
          action: undo == null
              ? null
              : SnackBarAction(
                  label: 'Undo',
                  onPressed: () {
                    final removed = undo();
                    if (messenger.mounted) {
                      messenger.showSnackBar(
                        SnackBar(
                          content: Text(
                            removed
                                ? 'Highlight removed'
                                : 'This highlight has changed or is already being shared.',
                          ),
                        ),
                      );
                    }
                  },
                ),
        ),
      );
    } catch (e) {
      messenger.showSnackBar(
        SnackBar(content: Text(WorkspaceController.messageFor(e))),
      );
    }
  },
  itemBuilder: (_) => [
    for (final seconds in [30, 60, 120, 180, 300, 600])
      PopupMenuItem(
        value: seconds,
        child: Text(
          seconds == 30
              ? 'Last 30 seconds'
              : seconds == 60
              ? 'Last minute'
              : 'Last ${seconds ~/ 60} minutes',
        ),
      ),
  ],
  child: const Padding(
    padding: EdgeInsets.all(14),
    child: Row(
      mainAxisSize: MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        Icon(Icons.star_rounded),
        SizedBox(width: 8),
        Text('Highlight'),
      ],
    ),
  ),
);

extension _MomentsUI on _WorkspaceShellState {
  Future<void> _playReplay(List<RemoteFile> parts) async {
    if (_galleryPlayerOpen) return;
    if (m.recording || m.broadcastHealth.active) {
      throw StateError('Finish recording or streaming first.');
    }
    final selectedWorkspace = m.workspace?.id;
    final times = <Duration>[];
    var end = 0;
    for (final f in parts) {
      final info = f.metadata['streamImport'] as Map;
      final collection = f.metadata['mediaCollection'];
      final length =
          info['durationUs'] ??
          (info['durationSeconds'] is int
              ? (info['durationSeconds'] as int) * 1000000
              : 0);
      if ((collection is Map && collection['expectedParts'] != parts.length) ||
          length is! int ||
          length <= 0 ||
          length > 86400000000 ||
          (info['offsetUs'] ?? 0) != end) {
        throw StateError(
          'One part of this replay is missing. Refresh after sharing finishes.',
        );
      }
      times.add(Duration(microseconds: length));
      end += length;
    }
    _galleryPlayerOpen = true;
    final files = <PlaybackPart>[];
    final bar = ScaffoldMessenger.of(context);
    bar.showSnackBar(
      const SnackBar(
        content: Text('Getting your replay ready. See Transfers for progress.'),
      ),
    );
    try {
      for (var i = 0; i < parts.length; i++) {
        if (!mounted || selectedWorkspace != m.workspace?.id) return;
        files.add(PlaybackPart(await m.downloadSharedFile(parts[i]), times[i]));
      }
      if (!mounted || selectedWorkspace != m.workspace?.id) return;
      bar.hideCurrentSnackBar();
      await Navigator.push<void>(
        context,
        MaterialPageRoute<void>(
          builder: (_) => PlaybackPage(
            title: 'Replay',
            parts: files,
            prepare: (_) async => null,
          ),
        ),
      );
    } finally {
      _galleryPlayerOpen = false;
    }
  }

  Widget _galleryTabs() => Padding(
    padding: const EdgeInsets.fromLTRB(12, 4, 12, 6),
    child: Wrap(
      spacing: 12,
      alignment: WrapAlignment.center,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        SegmentedButton<bool>(
          segments: const [
            ButtonSegment(value: false, label: Text('Recordings')),
            ButtonSegment(value: true, label: Text('Clips')),
          ],
          selected: {_showMoments},
          showSelectedIcon: false,
          onSelectionChanged: (s) => _clipState(() => _showMoments = s.single),
        ),
        if (Platform.isWindows)
          IconButton(
            tooltip: 'Send a saved export or retry',
            icon: const Icon(Icons.send_to_mobile),
            onPressed: m.recording || m.busy || exporting
                ? null
                : () => run(() async {
                    final path = await getDirectoryPath(
                      confirmButtonText: 'Choose a Studio export',
                    );
                    if (path != null && mounted) await _sendExport(path);
                  }),
          ),
        if (!_showMoments)
          TextButton.icon(
            icon: const Icon(Icons.add_link),
            label: const Text('Import stream'),
            onPressed: m.workspace == null || m.recording || m.busy
                ? null
                : () => run(() async {
                    final workspace = m.workspace!;
                    await importStream(
                      context,
                      support: m.support,
                      workspaceId: workspace.id,
                      ffmpegPath: Platform.isWindows ? m.ffmpegPath : null,
                      publish: (item) async {
                        if (workspace.id != m.workspace?.id ||
                            workspace.storageDestinationId !=
                                m.workspace?.storageDestinationId ||
                            workspace.destinationPath !=
                                m.workspace?.destinationPath) {
                          throw StateError(
                            'Gallery changed. Open the recording again.',
                          );
                        }
                        if (m.sharedFiles.any(
                          (f) =>
                              f.sha256 == item.sha256 ||
                              (f.metadata['streamImport'] is Map &&
                                  (f.metadata['streamImport']
                                          as Map)['sha256'] ==
                                      item.sha256),
                        )) {
                          throw StateError(
                            'That video is already in this gallery.',
                          );
                        }
                        await m.shareReplay(item);
                      },
                    );
                  }),
          ),
        if (_showMoments)
          IconButton(
            tooltip: 'Refresh clips',
            onPressed: m.indexing ? null : () => run(m.synchronizeLibrary),
            icon: const Icon(Icons.refresh),
          ),
      ],
    ),
  );
  Widget _momentCover(Moment clip) {
    final local = m
        .library()
        .where(
          (r) =>
              r.startUtc.microsecondsSinceEpoch < clip.end &&
              (r.endUtc?.microsecondsSinceEpoch ??
                      r.startUtc.microsecondsSinceEpoch) >
                  clip.start,
        )
        .firstOrNull;
    final remote = m.remoteRecordings
        .where(
          (r) =>
              clip.intersect(
                Span(
                  r.startUtc.microsecondsSinceEpoch,
                  r.startUtc.microsecondsSinceEpoch + r.duration.inMicroseconds,
                ),
              ) !=
              null,
        )
        .firstOrNull
        ?.segments
        .firstOrNull
        ?.remoteFile;
    return SizedBox(
      width: 82,
      height: 48,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(9),
        child: GalleryThumbnail(
          key: ValueKey((clip.id, local?.id, remote?.sha256)),
          fallback: const Center(child: Icon(Icons.star_rounded)),
          load: local != null
              ? () => m.thumbnailFor(local)
              : remote == null
              ? null
              : () => m.sharedThumbnail(remote),
          preview: remote == null ? null : () => telegramVideoThumbnail(remote),
        ),
      ),
    );
  }

  Widget _clipsPage() {
    final clips = m.moments.reversed.toList();
    final selected = clips.where((c) => _chosenMoments.contains(c.id)).toList();
    final days = <String, List<Moment>>{};
    for (final c in clips) {
      (days[m.dateLabel(c.utc)] ??= []).add(c);
    }
    return Column(
      children: [
        _galleryTabs(),
        if (clips.isEmpty)
          const Expanded(
            child: Center(
              child: Text(
                'Tap Highlight while recording to save a moment here.',
                textAlign: TextAlign.center,
              ),
            ),
          )
        else ...[
          Expanded(
            child: ListView(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              children: [
                for (final day in days.entries) ...[
                  ListTile(
                    title: Text(switch (DateTime.tryParse(day.key)) {
                      final date? =>
                        MediaQuery.sizeOf(context).width < 560
                            ? MaterialLocalizations.of(
                                context,
                              ).formatShortDate(date)
                            : MaterialLocalizations.of(
                                context,
                              ).formatFullDate(date),
                      null => day.key,
                    }, style: Theme.of(context).textTheme.titleLarge),
                    trailing: TextButton(
                      onPressed: () => _clipState(() {
                        final ids = day.value.map((c) => c.id).toSet();
                        if (_chosenMoments.containsAll(ids)) {
                          _chosenMoments.removeAll(ids);
                        } else {
                          _chosenMoments.addAll(ids);
                        }
                      }),
                      child: Text(
                        day.value.every((c) => _chosenMoments.contains(c.id))
                            ? 'Clear day'
                            : 'Select day',
                      ),
                    ),
                  ),
                  for (final clip in day.value)
                    Card(
                      child: ListTile(
                        selected: _chosenMoments.contains(clip.id),
                        leading: _chosenMoments.contains(clip.id)
                            ? const Icon(Icons.check_circle)
                            : _momentCover(clip),
                        title: Text(
                          '${clip.label} · ${TimeOfDay.fromDateTime(clip.utc.toLocal()).format(context)}',
                        ),
                        subtitle: Text(
                          '${_duration(Duration(microseconds: clip.length))} · ${clip.authors}',
                        ),
                        onTap: () => _toggleClip(clip.id),
                        trailing: IconButton(
                          tooltip: 'Extend clip',
                          icon: const Icon(Icons.more_horiz),
                          onPressed: exporting
                              ? null
                              : () => run(() => _extend(clip)),
                        ),
                      ),
                    ),
                ],
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.all(12),
            child: Wrap(
              spacing: 8,
              children: [
                if (m.workspace != null && m.sharingConfigured(m.workspace!))
                  TextButton.icon(
                    onPressed: exporting
                        ? null
                        : () => run(() async {
                            await m.publishMoments(explicit: true);
                            if (mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(
                                  content: Text(
                                    'Sharing is up to date or queued in Transfers.',
                                  ),
                                ),
                              );
                            }
                          }),
                    icon: const Icon(Icons.cloud_upload_outlined),
                    label: const Text('Share my clips'),
                  ),
                FilledButton.icon(
                  onPressed:
                      exporting ||
                          selected.isEmpty ||
                          m.recording ||
                          m.broadcastHealth.active
                      ? null
                      : () => run(() => _prepareMoments(selected)),
                  icon: exporting
                      ? const SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.download),
                  label: Text(
                    exporting
                        ? 'Preparing clips…'
                        : 'Prepare for editing (${selected.length})',
                  ),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  void _toggleClip(String id) => _clipState(() {
    if (!_chosenMoments.remove(id)) _chosenMoments.add(id);
  });

  Future<void> _extend(Moment clip) async {
    final origin = m.workspace?.id;
    var before = 0, after = 0;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, update) {
          Widget step(String label, int n, void Function(int) set) => Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Expanded(child: Text(label)),
              IconButton(
                tooltip: 'Less $label',
                onPressed: n == 0 ? null : () => update(() => set(n - 1)),
                icon: const Icon(Icons.remove_circle_outline),
              ),
              Text('$n min'),
              IconButton(
                tooltip: 'More $label',
                onPressed: n >= 30 ? null : () => update(() => set(n + 1)),
                icon: const Icon(Icons.add_circle_outline),
              ),
            ],
          );
          return AlertDialog(
            title: const Text('Extend clip'),
            content: SizedBox(
              width: 320,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  step('Before', before, (n) => before = n),
                  step('After', after, (n) => after = n),
                  Text(
                    m.workspace?.autoShare == true
                        ? 'Everyone will see the longer clip.'
                        : 'Saved on this device until you share your clips.',
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: before + after == 0
                    ? null
                    : () => Navigator.pop(ctx, true),
                child: const Text('Save'),
              ),
            ],
          );
        },
      ),
    );
    if (!mounted || ok != true || origin != m.workspace?.id) return;
    final range = Span(
      clip.start - Duration(minutes: before).inMicroseconds,
      clip.end + Duration(minutes: after).inMicroseconds,
    );
    await m.addMoment(
      range,
      title: clip.label,
      share: m.workspace?.autoShare == true,
    );
    if (!mounted || m.recording || m.broadcastHealth.active) return;
    final choice = await showDialog<int>(
      context: context,
      builder: (ctx) => SimpleDialog(
        title: const Text('Clip extended'),
        children: [
          for (final item in {
            1: 'Get just the extra footage',
            2: 'Get the longer clip',
            3: 'Done',
          }.entries)
            SimpleDialogOption(
              onPressed: () => Navigator.pop(ctx, item.key),
              child: Text(item.value),
            ),
        ],
      ),
    );
    if (!mounted || origin != m.workspace?.id) return;
    if (choice == 1) {
      await _prepareMoments([
        if (before > 0) Span(range.start, clip.start),
        if (after > 0) Span(clip.end, range.end),
      ]);
    }
    if (choice == 2) await _prepareMoments([range]);
  }

  Future<void> _prepareMoments(
    List<Span> ranges, {
    Set<String>? recordingIds,
    Set<String>? replayKeys,
  }) async {
    if (exporting) return;
    final w = m.workspace?.id;
    _clipState(() => exporting = true);
    try {
      final path = Platform.isIOS
          ? null
          : await getDirectoryPath(confirmButtonText: 'Save clips here');
      if (!mounted ||
          w != m.workspace?.id ||
          (!Platform.isIOS && path == null)) {
        return;
      }
      final folder = await m.editMoments(
        ranges,
        path == null ? null : Directory(path),
        recordingIds: recordingIds,
        replayKeys: replayKeys,
      );
      if (!mounted) return;
      if (Platform.isIOS) {
        await _offerEditingFiles(folder);
      } else {
        await _desktopHandoff(folder);
      }
    } finally {
      if (mounted) _clipState(() => exporting = false);
    }
  }

  Future<void> _desktopHandoff(String folder) async {
    if (!mounted) return;
    final action = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Your videos are ready'),
        content: Text(
          Platform.isWindows
              ? 'Want to send these files to another device over Wi-Fi? They’ll stay on this PC too.'
              : 'Your editing files are ready.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Done'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, 'folder'),
            child: const Text('Open folder'),
          ),
          if (Platform.isWindows)
            FilledButton.icon(
              onPressed: () => Navigator.pop(ctx, 'send'),
              icon: const Icon(Icons.send_to_mobile),
              label: const Text('Send to another device'),
            ),
        ],
      ),
    );
    if (!mounted) return;
    if (action == 'folder') await launchUrl(Uri.directory(folder));
    if (action == 'send') await _sendExport(folder);
  }

  Future<void> _sendExport(String folder) async {
    final db = m.database;
    if (db == null) return;
    final external = await showDialog<bool>(
      context: context,
      barrierDismissible: false,
      builder: (_) => _TransferDialog(
        folder: folder,
        read: db.readSetting,
        write: db.writeSetting,
      ),
    );
    if (external == true && mounted) await _nearby(folder);
  }

  Future<void> _nearby(String folder) async {
    final handoff = await NearbySend.prepare(folder);
    if (!mounted) return;
    if (handoff != null) {
      final open = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: const Text('Send to iPad'),
          content: Text(
            'Open LocalSend on your iPad on the same Wi-Fi. Check the ${handoff.files.length} files on this PC, pick your iPad and accept there.',
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('Cancel'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('Open LocalSend'),
            ),
          ],
        ),
      );
      if (open != true || await handoff.open() || !mounted) return;
    }
    final ready = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Send over Wi-Fi'),
        content: const Text(
          'Open LocalSend on both devices on the same Wi-Fi. Drag your videos from the folder into LocalSend, choose the iPad and accept there. Save the videos to Photos for CapCut.',
        ),
        actions: [
          TextButton(
            onPressed: () {
              Navigator.pop(ctx, false);
            },
            child: const Text('Get LocalSend'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Open folder'),
          ),
        ],
      ),
    );
    if (ready == null) return;
    await launchUrl(
      ready ? Uri.directory(folder) : Uri.https('localsend.org', '/download'),
    );
  }
}
