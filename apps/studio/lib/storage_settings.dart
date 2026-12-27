part of 'main.dart';

extension _StorageSettings on _WorkspaceShellState {
  Future<void> _startWithStorage() async {
    if (m.recording || m.busy) return;
    bool approved = false;
    final policy = m.storagePolicy;
    if (policy.gigabytes > 0) {
      final usage = await m.indexedMediaBytes();
      if (!mounted) return;
      if (policy.aboveTarget(usage + m.forecastRetainedBytes)) {
        final proceed = await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: const Text('Go over your storage target?'),
            content: Text(
              'You have ${_bytes(usage)} of recordings on this device. The next part and its working files could take you over ${policy.gigabytes} GB. Studio will keep your unsent footage safe.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('Record anyway'),
              ),
            ],
          ),
        );
        if (proceed != true || !mounted) return;
        approved = true;
      }
    }
    await m.start();
    if (mounted && approved && m.recording) m.keepRecordingAboveTarget();
  }

  Widget _storageWarning() => Padding(
    padding: const EdgeInsets.all(12),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Still recording. The next part could take you over your ${m.storagePolicy.gigabytes} GB target. Your original footage stays safe.',
        ),
        Wrap(
          spacing: 8,
          children: [
            FilledButton(
              onPressed: m.keepRecordingAboveTarget,
              child: const Text('Keep recording'),
            ),
            OutlinedButton(
              onPressed: m.busy
                  ? null
                  : () =>
                        run(() => m.stopAndNameRecording(_chooseRecordingName)),
              child: const Text('Stop and save'),
            ),
          ],
        ),
      ],
    ),
  );

  Future<bool> _confirmSpace(String title, String body, String action) async {
    if (!mounted) return false;
    return await showDialog<bool>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(title),
            content: Text(body),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(action),
              ),
            ],
          ),
        ) ??
        false;
  }

  Widget _spaceActions() => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      ValueListenableBuilder<(String, double?)?>(
        valueListenable: m.cleanupProgress,
        builder: (context, progress, _) {
          if (progress == null) {
            return m.clearingDownloads
                ? const LinearProgressIndicator()
                : const SizedBox.shrink();
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(progress.$1),
              const SizedBox(height: 8),
              LinearProgressIndicator(
                value: progress.$2,
                semanticsLabel: progress.$1,
              ),
              const SizedBox(height: 12),
            ],
          );
        },
      ),
      OutlinedButton.icon(
        icon: const Icon(Icons.cleaning_services_outlined),
        label: const Text('Clear Telegram cache'),
        onPressed: !m.canCleanMedia
            ? null
            : () => run(() async {
                if (!await _confirmSpace(
                  'Clear cached media?',
                  'Remove temporary videos and documents stored by Telegram in Studio. You can download them again while they are in the channel. Your recordings, exports, voice tracks and thumbnails stay here.',
                  'Clear cache',
                )) {
                  return;
                }
                final bytes = await m.clearTelegramMedia();
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        'Cleared ${_bytes(bytes)} of cached media.',
                      ),
                    ),
                  );
                }
              }),
      ),
      if (Platform.isIOS || Platform.isWindows) ...[
        const SizedBox(height: 8),
        OutlinedButton.icon(
          icon: const Icon(Icons.cloud_done_outlined),
          label: const Text('Free up space from uploaded recordings'),
          onPressed: !m.canCleanMedia
              ? null
              : () => run(() async {
                  final keep = await showDialog<bool>(
                    context: context,
                    builder: (ctx) => SimpleDialog(
                      title: const Text('After uploading'),
                      children: [
                        ListTile(
                          leading: const Icon(Icons.movie_outlined),
                          title: const Text('Keep videos for editing'),
                          subtitle: const Text(
                            'Only remove recovery copies. You can still watch and edit offline.',
                          ),
                          onTap: () => Navigator.pop(ctx, true),
                        ),
                        ListTile(
                          leading: const Icon(Icons.cloud_outlined),
                          title: const Text('Keep videos in Telegram'),
                          subtitle: const Text(
                            'Remove both local copies. You’ll need internet to watch again.',
                          ),
                          onTap: () => Navigator.pop(ctx, false),
                        ),
                        TextButton(
                          onPressed: () => Navigator.pop(ctx),
                          child: const Text('Cancel'),
                        ),
                      ],
                    ),
                  );
                  if (keep == null || !mounted) return;
                  var cancelled = false;
                  final bytes = await m.clearBackedUpCaptures(
                    keepPlayable: keep,
                    confirm: (count, size) async {
                      cancelled = !await _confirmSpace(
                        'Free up ${_bytes(size)}?',
                        keep
                            ? 'Remove recovery copies for $count fully uploaded recordings? The playable videos stay here. Raw recovery files can’t be restored.'
                            : 'Remove $count fully uploaded ${count == 1 ? "recording" : "recordings"} and their recovery copies from this device. The finished videos stay in Telegram. Raw recovery files can’t be restored. Unfinished uploads, voices and exports stay here.',
                        keep ? 'Remove recovery copies' : 'Remove local copies',
                      );
                      return !cancelled;
                    },
                  );
                  if (mounted && !cancelled) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(
                          bytes > 0
                              ? 'Freed ${_bytes(bytes)}.'
                              : 'No complete uploads could be verified for removal.',
                        ),
                      ),
                    );
                  }
                }),
        ),
        Text(
          m.clearingDownloads && m.preparingMedia
              ? 'Checking saved video parts before cleanup…'
              : m.cleanupBlocker ??
                    (m.connections?.telegram?.ready == true
                        ? 'Studio checks complete recordings against Telegram. Pending uploads stay on this device.'
                        : 'Studio will try to reconnect to Telegram when you clear storage.'),
        ),
      ],
      const SizedBox(height: 16),
    ],
  );

  Widget _storageSettings() {
    final policy = m.storagePolicy;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!Platform.isIOS) _MediaUsage(m, key: ValueKey(m.storageRevision)),
        if (Platform.isIOS || Platform.isWindows) ...[
          _CacheUsage(m, key: ValueKey('cache-${m.storageRevision}')),
          _spaceActions(),
        ],
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('Next recording part'),
          subtitle: Text(
            Platform.isIOS
                ? 'About ${_bytes(m.forecastPartBytes)} of video plus a similar recovery copy every ${_duration(Duration(seconds: m.segmentSeconds))}. Allow ${_bytes(m.forecastSpaceNeeded)} free to finish safely.'
                : 'About ${_bytes(m.forecastPartBytes)} for ${_duration(Duration(seconds: m.segmentSeconds))}. Allow ${_bytes(m.forecastSpaceNeeded)} free to finish saving safely.',
          ),
        ),
        DropdownButtonFormField<int>(
          isExpanded: true,
          initialValue: policy.days,
          decoration: const InputDecoration(labelText: 'Keep downloads for'),
          items: [
            for (final n in StudioStoragePolicy.ageOptions)
              DropdownMenuItem(
                value: n,
                child: Text(
                  n == 0
                      ? 'No age limit'
                      : n == 1
                      ? '1 day'
                      : '$n days',
                ),
              ),
          ],
          onChanged: (n) {
            if (n != null) {
              m.updateStoragePolicy(
                StudioStoragePolicy(days: n, gigabytes: policy.gigabytes),
              );
            }
          },
        ),
        const SizedBox(height: 16),
        DropdownButtonFormField<int>(
          isExpanded: true,
          initialValue: policy.gigabytes,
          decoration: const InputDecoration(
            labelText: 'Recording storage target',
          ),
          items: [
            for (final n in StudioStoragePolicy.sizeOptions)
              DropdownMenuItem(
                value: n,
                child: Text(n == 0 ? 'No target' : '$n GB'),
              ),
          ],
          onChanged: (n) {
            if (n != null) {
              m.updateStoragePolicy(
                StudioStoragePolicy(days: policy.days, gigabytes: n),
              );
            }
          },
        ),
        const Padding(
          padding: EdgeInsets.symmetric(vertical: 12),
          child: Text(
            'When you refresh this Telegram gallery, Studio can remove the oldest downloads after checking the shared copies. Original recordings and unfinished uploads stay here, even above your target.',
          ),
        ),
        if (Platform.isWindows && policy.gigabytes > 0)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.download_rounded),
            title: const Text('Download recent recordings'),
            subtitle: Text(
              'Save the newest whole recordings that fit your ${policy.gigabytes} GB target.',
            ),
            onTap: !m.storageIdle || m.indexing
                ? null
                : () => run(
                    () => m.saveRecentDownloads(
                      confirm: (count, bytes) async {
                        if (!mounted) return false;
                        return await showDialog<bool>(
                              context: context,
                              builder: (c) => AlertDialog(
                                title: Text('Download ${_bytes(bytes)}?'),
                                content: Text(
                                  count == 1
                                      ? 'One new recording will be saved on this PC.'
                                      : '$count new recordings will be saved on this PC.',
                                ),
                                actions: [
                                  TextButton(
                                    onPressed: () => Navigator.pop(c, false),
                                    child: const Text('Cancel'),
                                  ),
                                  FilledButton(
                                    onPressed: () => Navigator.pop(c, true),
                                    child: const Text('Download'),
                                  ),
                                ],
                              ),
                            ) ??
                            false;
                      },
                    ),
                  ),
          ),
        OutlinedButton.icon(
          icon: const Icon(Icons.cleaning_services_rounded),
          label: Text(
            m.clearingDownloads
                ? 'Checking downloads…'
                : 'Clear downloaded recordings',
          ),
          onPressed: m.storageIdle && !m.clearingDownloads
              ? () => run(() async {
                  final selected = m.workspace;
                  final yes = await showDialog<bool>(
                    context: context,
                    builder: (ctx) => AlertDialog(
                      title: const Text('Clear downloads from this gallery?'),
                      content: const Text(
                        'Only verified downloads still available in Telegram will be removed. You’ll need internet to download them again. Your own recordings and exports stay here.',
                      ),
                      actions: [
                        TextButton(
                          onPressed: () => Navigator.pop(ctx, false),
                          child: const Text('Cancel'),
                        ),
                        FilledButton(
                          onPressed: () => Navigator.pop(ctx, true),
                          child: const Text('Clear downloads'),
                        ),
                      ],
                    ),
                  );
                  if (yes != true || !mounted) return;
                  if (selected?.id != m.workspace?.id ||
                      selected?.storageDestinationId !=
                          m.workspace?.storageDestinationId) {
                    throw StateError(
                      'The gallery changed. Check your selection and try again.',
                    );
                  }
                  final freed = await m.clearRecordingCache();
                  if (mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(
                          freed == 0
                              ? 'No verified downloads to clear.'
                              : 'Freed ${_bytes(freed)}.',
                        ),
                      ),
                    );
                  }
                })
              : null,
        ),
      ],
    );
  }
}

class _MediaUsage extends StatefulWidget {
  const _MediaUsage(this.model, {super.key});
  final WorkspaceController model;
  @override
  State<_MediaUsage> createState() => _MediaUsageState();
}

class _MediaUsageState extends State<_MediaUsage> {
  late Future<int> total = widget.model.indexedMediaBytes();
  @override
  void didUpdateWidget(_MediaUsage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.model != widget.model) {
      total = widget.model.indexedMediaBytes();
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<int>(
    future: total,
    builder: (_, snapshot) => ListTile(
      contentPadding: EdgeInsets.zero,
      title: const Text('Recordings on this device'),
      subtitle: Text(
        snapshot.hasData
            ? _bytes(snapshot.data!)
            : snapshot.hasError
            ? 'Couldn’t check storage'
            : 'Checking…',
      ),
      trailing: IconButton(
        tooltip: 'Check again',
        icon: const Icon(Icons.refresh),
        onPressed: () =>
            setState(() => total = widget.model.indexedMediaBytes()),
      ),
    ),
  );
}

class _CacheUsage extends StatefulWidget {
  const _CacheUsage(this.model, {super.key});
  final WorkspaceController model;
  @override
  State<_CacheUsage> createState() => _CacheUsageState();
}

class _CacheUsageState extends State<_CacheUsage> {
  late Future<Map<String, int>> usage = widget.model.cacheBreakdown();
  @override
  Widget build(BuildContext context) => FutureBuilder<Map<String, int>>(
    future: usage,
    builder: (_, snapshot) => Column(
      children: [
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(
            Platform.isWindows ? 'Studio app folder' : 'Documents and data',
          ),
          subtitle: Text(
            snapshot.hasError
                ? 'Couldn’t check storage'
                : snapshot.connectionState != ConnectionState.done
                ? 'Checking…'
                : _bytes(snapshot.data!.values.fold<int>(0, (a, b) => a + b)),
          ),
          trailing: IconButton(
            tooltip: 'Check again',
            icon: const Icon(Icons.refresh),
            onPressed: snapshot.connectionState == ConnectionState.waiting
                ? null
                : () => setState(() => usage = widget.model.cacheBreakdown()),
          ),
        ),
        for (final entry
            in snapshot.data?.entries ?? const <MapEntry<String, int>>[])
          if (entry.value > 0)
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(entry.key),
              trailing: Text(_bytes(entry.value)),
            ),
      ],
    ),
  );
}
