part of 'main.dart';

Widget _highlightButton(
  BuildContext context,
  WorkspaceController m,
) => TextButton.icon(
  icon: const Icon(Icons.star_rounded),
  label: const Text('Highlight'),
  onPressed: () async {
    final messenger = ScaffoldMessenger.of(context);
    final id = m.activeRecordingId;
    final elapsed = m.duration;
    if (id == null || elapsed.inSeconds < 1) {
      messenger.showSnackBar(
        const SnackBar(content: Text('Wait for the first second of video.')),
      );
      return;
    }
    final length = await showDialog<Duration>(
      context: context,
      builder: (_) => HighlightPicker(
        elapsed: elapsed,
        preview: Platform.isIOS || Platform.isWindows
            ? (time, current) => m.highlightPreview(id, time, current)
            : null,
      ),
    );
    if (length == null || !context.mounted || !messenger.mounted) return;
    try {
      final undo = await m.markLast(
        length,
        at: (recordingId: id, elapsed: elapsed),
      );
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
);

/// The offset is captured at the tap, even if the recording continues while
/// the player adjusts the length. Previews are optional and never gate saving.
class HighlightPicker extends StatefulWidget {
  const HighlightPicker({super.key, required this.elapsed, this.preview});
  final Duration elapsed;
  final Future<Uint8List?> Function(Duration, bool Function())? preview;

  @override
  State<HighlightPicker> createState() => _HighlightPickerState();
}

class _HighlightPickerState extends State<HighlightPicker> {
  // A single shared mark can span up to six hours.
  late final int limit = math.min(widget.elapsed.inSeconds, 21600);
  late int seconds = math.min(60, limit);
  bool custom = false, loading = false, busy = false;
  Timer? timer;
  Uint8List? frame;
  int revision = 0;
  Duration get length => seconds == limit && widget.elapsed.inHours < 6
      ? widget.elapsed
      : Duration(seconds: seconds);
  Duration get start => widget.elapsed - length;

  final _presets = <int, Uint8List>{};
  static const _choices = [30, 60, 180, 300];
  Timer? _presetTimer;
  @override
  void initState() {
    super.initState();
    if (widget.preview != null && limit >= 30) {
      _presetTimer = Timer(const Duration(milliseconds: 450), _loadPresets);
    }
  }

  Future<void> _loadPresets() async {
    bool current() => mounted && !custom;
    busy = true;
    try {
      for (final n in _choices) {
        if (!current() || n > limit) break;
        try {
          final data = await widget.preview!(
            widget.elapsed - Duration(seconds: n),
            current,
          );
          if (current() && data != null) setState(() => _presets[n] = data);
        } catch (_) {
          // A missing frame should never disable the corresponding action.
        }
      }
    } finally {
      busy = false;
      if (mounted && custom && loading && timer == null) schedule();
    }
  }

  Widget _presetLabel(int n) {
    final label = Text(n == 30 ? '30s' : '${n ~/ 60}m');
    if (widget.preview == null || limit < 30) return label;
    final data = _presets[n];
    const fallback = Center(child: Icon(Icons.movie_outlined));
    return SizedBox(
      width: 132,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(9),
            child: AspectRatio(
              aspectRatio: 16 / 9,
              child: ColoredBox(
                color: Theme.of(context).colorScheme.surfaceContainerHighest,
                child: data == null
                    ? fallback
                    : Image.memory(
                        data,
                        fit: BoxFit.contain,
                        errorBuilder: (_, _, _) => fallback,
                      ),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 5),
            child: label,
          ),
        ],
      ),
    );
  }

  void choose(int value) {
    _presetTimer?.cancel();
    if (custom && value == seconds) return;
    setState(() {
      custom = true;
      seconds = value;
      frame = null;
      loading = widget.preview != null;
      revision++;
    });
    // At most one outstanding thumbnail, plus the latest requested position.
    if (loading && !busy && timer == null) schedule();
  }

  void schedule() {
    timer = Timer(const Duration(milliseconds: 220), () async {
      timer = null;
      busy = true;
      final request = revision;
      bool current() => mounted && request == revision;
      Uint8List? image;
      try {
        image = await widget.preview!(start, current);
      } catch (_) {
        // A recording can have no local copy of the requested frame.
      } finally {
        busy = false;
        if (current()) {
          setState(() {
            frame = image;
            loading = false;
          });
        } else if (mounted) {
          schedule();
        }
      }
    });
  }

  @override
  void dispose() {
    timer?.cancel();
    _presetTimer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final nav = Navigator.of(context);
    final theme = Theme.of(context);
    const unavailable = Center(child: Text('Preview unavailable'));
    return AlertDialog(
      scrollable: true,
      title: const Text('Save a highlight'),
      content: SizedBox(
        width: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text('Ends at ${_duration(widget.elapsed)} · Recording continues'),
            const SizedBox(height: 16),
            if (!custom) ...[
              Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.center,
                children: [
                  for (final n in _choices)
                    OutlinedButton(
                      onPressed: n <= limit
                          ? () => nav.pop(Duration(seconds: n))
                          : null,
                      style: OutlinedButton.styleFrom(
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(16),
                        ),
                      ),
                      child: _presetLabel(n),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              TextButton(
                onPressed: () => choose(seconds),
                child: Text(
                  limit < 30 ? 'Choose up to ${limit}s' : 'Custom length',
                ),
              ),
            ] else ...[
              if (widget.preview != null)
                ClipRRect(
                  borderRadius: BorderRadius.circular(16),
                  child: ColoredBox(
                    color: theme.colorScheme.surfaceContainerHighest,
                    child: AspectRatio(
                      aspectRatio: 16 / 9,
                      child: frame == null
                          ? (loading
                                ? const Center(
                                    child: Icon(Icons.movie_outlined),
                                  )
                                : unavailable)
                          : Image.memory(
                              frame!,
                              fit: BoxFit.contain,
                              semanticLabel:
                                  'Preview near the start of your highlight',
                              errorBuilder: (_, _, _) => unavailable,
                            ),
                    ),
                  ),
                ),
              const SizedBox(height: 12),
              Text('Starts at ${_duration(start)}'),
              Text(
                'Last ${_duration(length)}',
                style: theme.textTheme.titleLarge,
              ),
              if (limit > 1)
                Row(
                  children: [
                    IconButton(
                      tooltip: 'Shorten by 5 seconds',
                      onPressed: seconds > 1
                          ? () => choose(math.max(1, seconds - 5))
                          : null,
                      icon: const Icon(Icons.remove),
                    ),
                    Expanded(
                      child: Slider(
                        min: 1,
                        max: limit.toDouble(),
                        value: seconds.toDouble(),
                        onChanged: (value) => choose(value.round()),
                        semanticFormatterCallback: (value) =>
                            _duration(Duration(seconds: value.round())),
                      ),
                    ),
                    IconButton(
                      tooltip: 'Extend by 5 seconds',
                      onPressed: seconds < limit
                          ? () => choose(math.min(limit, seconds + 5))
                          : null,
                      icon: const Icon(Icons.add),
                    ),
                  ],
                ),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(onPressed: () => nav.pop(), child: const Text('Cancel')),
        if (custom)
          FilledButton(
            onPressed: () => nav.pop(length),
            child: const Text('Save highlight'),
          ),
      ],
    );
  }
}

enum _VideoExport { separate, capCut, originals, advanced }

extension _MomentsUI on _WorkspaceShellState {
  Future<_VideoExport?> _chooseVideoExport({
    bool highlights = false,
    bool hasReplays = false,
    bool hasOtherFiles = false,
    bool advanced = false,
  }) => showDialog<_VideoExport>(
    context: context,
    builder: (ctx) {
      Widget option(
        _VideoExport mode,
        IconData icon,
        String title,
        String hint,
      ) => ListTile(
        leading: Icon(icon),
        title: Text(title),
        subtitle: Text(hint),
        onTap: () => Navigator.pop(ctx, mode),
      );
      return SimpleDialog(
        title: const Text('How do you want to save?'),
        children: [
          if (hasOtherFiles)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 24, vertical: 8),
              child: Text(
                'Videos without a recording time will download separately as originals.',
              ),
            ),
          option(
            _VideoExport.separate,
            Icons.video_library_outlined,
            'Separate videos',
            highlights
                ? 'Save each highlight from each available viewpoint with game audio.'
                : 'One video per recording or replay with game audio. No black gaps added.',
          ),
          option(
            _VideoExport.capCut,
            Icons.layers_outlined,
            'Prepare for CapCut',
            'Line up the views on one timeline. Gaps appear black. Get a separate Voices track when available.',
          ),
          if (hasReplays)
            option(
              _VideoExport.originals,
              Icons.download_outlined,
              'Download originals',
              'Keep the original replay parts. Selected recordings save as separate videos.',
            ),
          if (advanced)
            option(
              _VideoExport.advanced,
              Icons.tune,
              'Advanced export',
              'Group recordings by session with separate audio tracks when available.',
            ),
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('Cancel'),
          ),
        ],
      );
    },
  );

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
    if (m.workspace?.storageProviderId == 'telegram') {
      return _watch('Replay', parts, times, start: importedStart(parts.first));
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
            voices: _voiceLoader(
              importedStart(parts.first),
              Duration(microseconds: end),
            ),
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
        if (!_showMoments || _ipadGalleryHeader)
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
                      makeRoom: !Platform.isIOS && !Platform.isWindows
                          ? null
                          : (bytes, status, active) => m.makeReplayRoom(
                              bytes: bytes,
                              status: status,
                              active: () =>
                                  mounted &&
                                  active() &&
                                  workspace.id == m.workspace?.id &&
                                  workspace.storageDestinationId ==
                                      m.workspace?.storageDestinationId,
                              approveOriginals: _approveReplayCleanup,
                            ),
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
                        if (Platform.isIOS || Platform.isWindows) {
                          final bytes = await File(item.path).length();
                          await m.makeReplayRoom(
                            bytes:
                                bytes *
                                (Platform.isWindows ||
                                        p.isWithin(m.support.path, item.path)
                                    ? 1
                                    : 2),
                            status: (message) {
                              if (mounted) m.notice = message;
                            },
                            active: () =>
                                mounted &&
                                workspace.id == m.workspace?.id &&
                                workspace.storageDestinationId ==
                                    m.workspace?.storageDestinationId,
                            approveOriginals: _approveReplayCleanup,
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
  Future<bool> _approveReplayCleanup(int count, int bytes) => _confirmSpace(
    'Free up ${_bytes(bytes)} for this import?',
    'Studio checked $count uploaded recordings in Telegram. Removing local copies also removes their raw recovery files permanently. You can download the finished videos again. Photos and unsent footage stay safe.',
    'Free up space',
  );
  Future<void> _watchMoment(Moment clip) async {
    if (_galleryPlayerOpen) return;
    final choices = <String, ({String name, Future<void> Function() play})>{};
    for (final r in m.remoteRecordings.where(_canWatch)) {
      final at = r.startUtc.microsecondsSinceEpoch;
      final range = clip.intersect(Span(at, at + r.duration.inMicroseconds));
      if (range != null) {
        choices[r.id] = (
          name: r.creatorName,
          play: () => _watchRecording(r, clip: range),
        );
      }
    }
    for (final r in m.library()) {
      final at = r.startUtc.microsecondsSinceEpoch;
      if (at >= clip.end ||
          (r.endUtc?.microsecondsSinceEpoch ?? at) <= clip.start) {
        continue;
      }
      final segments = m.database!.segments(r.id);
      if (segments.isEmpty ||
          _inspectGalleryParts(
                segments,
                expectedCount: r.expectedSegmentCount,
              ).problem !=
              null) {
        continue;
      }
      final range = clip.intersect(Span(at, at + segments.last.endOffsetUs));
      if (range != null) {
        choices[r.id] = (
          name: r.creatorName,
          play: () => _play(r, clip: range),
        );
      }
    }
    if (choices.isEmpty) {
      throw StateError(
        'This clip’s footage isn’t ready yet. Refresh the Gallery after sharing finishes.',
      );
    }
    if (choices.length == 1) return choices.values.single.play();
    final pick = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: [
            const ListTile(title: Text('Whose view?')),
            for (final entry in choices.entries)
              ListTile(
                leading: const Icon(Icons.play_circle_outline),
                title: Text(entry.value.name),
                onTap: () => Navigator.pop(ctx, entry.key),
              ),
          ],
        ),
      ),
    );
    if (mounted && pick != null) await choices[pick]?.play();
  }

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
        if (!_ipadGalleryHeader) _galleryTabs(),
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
                      final date? => galleryDate(
                        date,
                        compact: MediaQuery.sizeOf(context).width < 560,
                      ),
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
                            ? 'Unselect day'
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
                            : Stack(
                                alignment: Alignment.center,
                                children: [
                                  _momentCover(clip),
                                  IconButton.filledTonal(
                                    tooltip: 'Play clip',
                                    onPressed: () =>
                                        run(() => _watchMoment(clip)),
                                    icon: const Icon(Icons.play_arrow_rounded),
                                  ),
                                ],
                              ),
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
    bool? separate,
  }) async {
    if (exporting) return;
    final w = m.workspace?.id;
    if (separate == null) {
      final mode = await _chooseVideoExport(highlights: true);
      if (!mounted || w != m.workspace?.id || mode == null || exporting) return;
      separate = mode == _VideoExport.separate;
    }
    _clipState(() => exporting = true);
    try {
      final path = Platform.isIOS
          ? null
          : await getDirectoryPath(confirmButtonText: 'Save videos here');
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
        separate: separate,
      );
      if (!mounted || w != m.workspace?.id) return;
      if (Platform.isIOS) {
        await _offerEditingFiles(
          folder,
          mode: separate ? _VideoExport.separate : _VideoExport.capCut,
        );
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
