part of 'workspace_controller.dart';

extension StudioStorage on WorkspaceController {
  static final _progress = Expando<ValueNotifier<(String, double?)?>>();
  ValueNotifier<(String, double?)?> get cleanupProgress =>
      _progress[this] ??= ValueNotifier<(String, double?)?>(null);
  static final _clearing = Expando<bool>();
  static final _usageRevision = Expando<int>();
  bool get clearingDownloads => _clearing[this] == true;
  int get storageRevision => _usageRevision[this] ?? 0;

  StudioStoragePolicy get storagePolicy =>
      StudioStoragePolicy.read(database?.readSetting('storage.policy.v1'));
  void updateStoragePolicy(StudioStoragePolicy policy) {
    database!.writeSetting('storage.policy.v1', policy.toJson());
    _storageWarningId = _storageApprovedId = null;
    final id = activeRecordingId;
    if (recording && id != null && policy.gigabytes > 0) {
      _track(checkStorageTarget(id));
    }
    notifyListeners();
  }

  bool get showStorageTargetWarning =>
      recording &&
      activeRecordingId != null &&
      _storageWarningId == activeRecordingId &&
      _storageApprovedId != activeRecordingId;

  void keepRecordingAboveTarget() {
    _storageApprovedId = activeRecordingId;
    _storageWarningId = null;
    notifyListeners();
  }

  Future<void> checkStorageTarget(String id) async {
    if (_shuttingDown ||
        !recording ||
        activeRecordingId != id ||
        _storageApprovedId == id) {
      return;
    }
    final used = await indexedMediaBytes();
    if (_shuttingDown ||
        !recording ||
        activeRecordingId != id ||
        _storageApprovedId == id) {
      return;
    }
    if (storagePolicy.aboveTarget(used + forecastRetainedBytes)) {
      _storageWarningId = id;
      notifyListeners();
    }
  }

  int get forecastPartBytes => StudioStoragePolicy.nextPartBytes(
    segmentSeconds,
    videoBitsPerSecond: recorder?.engine is AppleRecordingEngine
        ? (recorder!.engine as AppleRecordingEngine)
                  .diagnostics['targetVideoBitrate']
              as num?
        : null,
  );

  int get forecastRetainedBytes => forecastPartBytes * (Platform.isIOS ? 2 : 1);

  int get forecastSpaceNeeded {
    final destination = workspace?.destinationPath;
    return StudioStoragePolicy.neededFreeBytes(
      forecastPartBytes,
      ios: Platform.isIOS,
      sameDriveShare:
          Platform.isWindows &&
          workspace?.autoShare == true &&
          destination != null &&
          p.rootPrefix(destination).toLowerCase() ==
              p.rootPrefix(recordingRoot.path).toLowerCase(),
    );
  }

  // Measure indexed media only. This excludes private account and app files,
  // temporary exports and incomplete parts. Never scan unrelated directories.
  Future<int> indexedMediaBytes() async {
    final paths = <String>{};
    for (final r in database!.recordings()) {
      for (final s in database!.segments(r.id)) {
        final path = resolveLocalMediaPath(s.path);
        paths.add(path);
        if (Platform.isIOS &&
            p.dirname(p.dirname(path)) == p.join(support.path, 'Capture') &&
            path.endsWith('.mp4')) {
          paths.add(p.setExtension(path, '.fragmented.mp4'));
        }
      }
      final saved = database!.readSetting(
        'originals.${sha256.convert(utf8.encode(r.id))}',
      );
      if (saved is List) {
        for (final row in saved.whereType<Map>()) {
          if (row['path'] is String) paths.add(row['path'] as String);
        }
      }
    }
    var total = 0;
    for (final path in paths) {
      final stat = await File(path).stat();
      if (stat.type == FileSystemEntityType.file) total += stat.size;
    }
    return total;
  }

  bool get _mediaIdle =>
      !_shuttingDown &&
      !busy &&
      !recording &&
      !streamingBusy &&
      !broadcastHealth.active &&
      !finalizingCapture &&
      !preparingMedia &&
      _fileShareWork == null &&
      exportPhase == null;

  bool get storageIdle => _mediaIdle && !jobs.any((j) => !j.terminal);

  Future<Map<String, int>> cacheBreakdown() async {
    if (Platform.isWindows) {
      // Never scan the user's Documents directory or an external capture drive.
      return measureStudioFolders({'Library/Application Support': support});
    }
    final docs = await getApplicationDocumentsDirectory();
    // Only iOS app-container roots. Library already includes Application Support.
    return measureStudioFolders({
      'Documents': docs,
      'Library': support.parent,
      'tmp': Directory(p.join(docs.parent.path, 'tmp')),
    });
  }

  String? get cleanupBlocker {
    if (_shuttingDown || loading || connections == null) {
      return 'Studio is starting up.';
    }
    if (clearingDownloads) return 'Checking storage…';
    if (recording || finalizingCapture) {
      return 'Finish recording and saving first.';
    }
    if (discordVoice.active || discordVoice.saving) {
      return 'Finish saving Discord voices first.';
    }
    if (streamingBusy || broadcastHealth.active) return 'Stop streaming first.';
    if (exportPhase != null || _fileShareWork != null) {
      return 'Finish preparing or exporting the video first.';
    }
    if (busy) return 'Studio is busy. Try again in a moment.';
    return null;
  }

  bool get canCleanMedia => cleanupBlocker == null;

  Future<void> _connectForCleanup() async {
    if (!canCleanMedia) throw StateError(cleanupBlocker!);
    final accounts = connections!;
    if (accounts.telegram?.ready != true &&
        database?.readSetting('connected.telegram') == true) {
      await accounts.connectTelegram();
      for (
        var i = 0;
        i < 40 &&
            accounts.telegram?.ready != true &&
            identical(accounts, connections);
        i++
      ) {
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
    }
    if (!canCleanMedia ||
        !identical(accounts, connections) ||
        accounts.telegram?.ready != true) {
      throw StateError(
        cleanupBlocker ??
            'Open Telegram in Studio settings and reconnect, then try again.',
      );
    }
  }

  Future<int> clearTelegramMedia({int? retainBytes}) async {
    await _connectForCleanup();
    final account = connections!.telegram!;
    // The partial download directory is also managed by TDLib. Do not
    // reclaim it during transfers or while a download could be resumed.
    final tempSafe = !jobs.any(
      (j) =>
          j.direction == TransferDirection.download && !j.terminal ||
          {
            TransferStatus.uploading,
            TransferStatus.preparing,
            TransferStatus.verifying,
          }.contains(j.status),
    );
    _clearing[this] = true;
    notifyListeners();
    try {
      final stats = await account.request('optimizeStorage', {
        'size': retainBytes ?? 0,
        'ttl': retainBytes == null ? 0 : 2147483647,
        'count': retainBytes == null ? 0 : 2147483647,
        'immunity_delay': 60,
        'chat_ids': <int>[],
        'exclude_chat_ids': <int>[],
        'file_types': [
          {'@type': 'fileTypeVideo'},
          {'@type': 'fileTypeDocument'},
          if (tempSafe && retainBytes == null) {'@type': 'fileTypeUnknown'},
        ],
        'return_deleted_file_statistics': true,
        'chat_limit': 0,
      }, const Duration(minutes: 2));
      return (stats['size'] as int?) ?? 0;
    } finally {
      _clearing[this] = null;
      _usageRevision[this] = storageRevision + 1;
      if (!_shuttingDown) notifyListeners();
    }
  }

  // Raw recovery copies require confirmation, including during imports.
  Future<int> clearBackedUpCaptures({
    bool keepPlayable = false,
    int? needed,
    Future<bool> Function()? stopWhen,
    bool Function()? active,
    required Future<bool> Function(int count, int bytes) confirm,
  }) async {
    if (cleanupProgress.value != null) {
      throw StateError('Cleanup is already running.');
    }
    cleanupProgress.value = ('Connecting to Telegram…', null);
    try {
      await _connectForCleanup();
      return await _clearVerified(
        confirm,
        keepPlayable,
        needed,
        stopWhen,
        active,
      );
    } finally {
      cleanupProgress.value = null;
    }
  }

  Future<int> _clearVerified(
    Future<bool> Function(int, int) confirm,
    bool keepPlayable,
    int? needed,
    Future<bool> Function()? stopWhen,
    bool Function()? active,
  ) async {
    void report(String text, [double? value]) {
      cleanupProgress.value = (text, value);
    }

    report('Checking saved parts…');
    final w = workspace;
    if (!canCleanMedia || w == null || w.storageProviderId != 'telegram') {
      throw StateError(
        'Finish recording and refresh your Telegram gallery first.',
      );
    }
    final account = connections!.telegram!;
    final db = database!;
    final desktop = Platform.isWindows;
    final root = desktop
        ? recordingRoot
        : Directory(p.join(support.path, 'Capture'));
    if (desktop && needed != null && !p.isWithin(support.path, root.path)) {
      return 0;
    }
    bool current() =>
        (active?.call() ?? true) &&
        (!desktop ||
            (storageIdle && p.equals(root.path, recordingRoot.path))) &&
        _mediaIdle &&
        !discordVoice.active &&
        !discordVoice.saving &&
        identical(account, connections?.telegram) &&
        account.ready &&
        identical(db, database) &&
        workspace?.id == w.id &&
        workspace?.storageDestinationId == w.storageDestinationId &&
        workspace?.storageProviderId == 'telegram';
    Future<void> online() async {
      if (!current() ||
          !StudioStoragePolicy.telegramReady(
            await account.request('getCurrentState'),
          ) ||
          !current()) {
        throw StateError('Reconnect Telegram and try again.');
      }
    }

    bool safe(String id) =>
        current() &&
        !jobs.any(
          (j) =>
              j.status != TransferStatus.completed &&
              j.status != TransferStatus.cancelled &&
              (j.remoteKey.startsWith('$id/') ||
                  p.basename(p.dirname(j.localPath)).toLowerCase() ==
                      id.toLowerCase()),
        );
    _clearing[this] = true;
    notifyListeners();
    try {
      // Relaunch can replay segmentReady for every closed iPad fragment.
      // Queue the request behind those checks without disabling the cache.
      var initial = _pendingMediaWork;
      for (var i = 0; preparingMedia && i < 600; i++) {
        if (_pendingMediaWork > initial) initial = _pendingMediaWork;
        report(
          'Checking saved parts · $_pendingMediaWork remaining',
          1 - _pendingMediaWork / initial,
        );
        if (_shuttingDown ||
            recording ||
            !identical(account, connections?.telegram)) {
          return 0;
        }
        await Future<void>.delayed(const Duration(seconds: 1));
      }
      if (preparingMedia) {
        throw StateError(
          'Studio is still checking video files. Please try again shortly.',
        );
      }
      await online();
      report("Checking uploads in Telegram…");
      final scan = await RemoteRecordingIndex(_providerFor(w)).scan();
      if (!current() || !scan.destinationAvailable || scan.truncated) {
        throw StateError(
          'Couldn’t verify your Telegram gallery. Please refresh it.',
        );
      }
      final candidates = <String, List<LocalMediaFile>>{};
      var scanned = 0;
      var planned = 0;
      final ordered = scan.recordings.toList();
      bool cleared(String id) =>
          db.readSetting(
            'recoveryRemoved.${sha256.convert(utf8.encode(id))}',
          ) ==
          true;
      if (needed != null) {
        ordered.sort(
          (a, b) => cleared(a.id) == cleared(b.id)
              ? a.startUtc.compareTo(b.startUtc)
              : cleared(a.id)
              ? -1
              : 1,
        );
      }
      for (final remote in ordered) {
        if (!current() || needed != null && planned >= needed) break;
        scanned++;
        final id = remote.id;
        if (!safe(id)) continue;
        final local = db.recording(id);
        if (local == null ||
            local.workspaceId != w.id ||
            localCopyRemoved(id) ||
            local.deviceId == null ||
            local.deviceId != identity?.deviceId ||
            local.deviceId != remote.deviceId ||
            local.creatorId != remote.creatorId ||
            !local.captureComplete ||
            !db.recordingMediaComplete(id) ||
            db.readSetting(
                  'captureIncident.${sha256.convert(utf8.encode(id))}',
                ) !=
                null) {
          continue;
        }
        final parts = db.segments(id);
        if (!verifiedUpload(
          remote: remote,
          parts: parts,
          jobs: jobs,
          provider: w.id,
        )) {
          continue;
        }
        final marker = 'recoveryRemoved.${sha256.convert(utf8.encode(id))}';
        final alreadyCleared = db.readSetting(marker) == true;
        if (alreadyCleared && keepPlayable) continue;
        final files = <LocalMediaFile>[];
        if (desktop) {
          final originals = obsRecoveryFiles(
            root,
            db.readSetting('originals.${sha256.convert(utf8.encode(id))}'),
            parts.length,
          );
          if (originals == null) continue;
          if (!alreadyCleared) files.addAll(originals);
        }
        var checked = 0;
        try {
          for (final s in parts) {
            final path = _managedSandboxPaths?.forIO(s.path) ?? s.path;
            if (p.dirname(p.dirname(path)) != root.path ||
                p.basename(p.dirname(path)).toLowerCase() != id.toLowerCase() ||
                await File(path).length() != s.sizeBytes) {
              break;
            }
            final source = desktop ? null : await recoveryCopy(path, s);
            if (!desktop &&
                source == null &&
                (!alreadyCleared ||
                    await FileSystemEntity.type(
                          p.setExtension(path, '.fragmented.mp4'),
                          followLinks: false,
                        ) !=
                        FileSystemEntityType.notFound)) {
              break;
            }
            report(
              'Checking recording $scanned of ${scan.recordings.length} · part ${checked + 1} of ${parts.length}',
              (scanned - 1 + checked / parts.length) / scan.recordings.length,
            );
            if (source != null) {
              final originalStat = await source.stat();
              files.add(
                LocalMediaFile(
                  path: source.path,
                  sizeBytes: originalStat.size,
                  sha256: await cleanupDigest(source),
                ),
              );
            }
            checked++;
            files.add(
              LocalMediaFile(
                path: path,
                retain: keepPlayable,
                verifiedStat: await uploadedPartSnapshot(
                  part: s,
                  path: path,
                  provider: w.id,
                  jobs: jobs,
                ),
                sizeBytes: s.sizeBytes,
                sha256: s.sha256,
              ),
            );
          }
        } on FileSystemException {
          continue;
        } on FormatException {
          continue;
        }
        if (checked == parts.length && files.isNotEmpty && safe(id)) {
          candidates[id] = files;
          planned += files.fold<int>(0, (n, f) => n + f.sizeBytes);
        }
      }
      if (candidates.isEmpty || !current()) return 0;
      final bytes = candidates.values
          .expand((f) => f)
          .where((f) => !f.retain)
          .fold<int>(0, (n, f) => n + f.sizeBytes);
      report("Ready to free space", 1);
      if (stopWhen != null && await stopWhen()) return 0;
      final raw = candidates.values
          .expand((f) => f)
          .any(
            (f) =>
                f.kind == LocalMediaFileKind.recordedOriginal ||
                f.path.endsWith('.fragmented.mp4'),
          );
      if ((needed == null || raw) && !await confirm(candidates.length, bytes)) {
        return 0;
      }
      await online();
      report("Rechecking Telegram before removal…");
      final fresh = await RemoteRecordingIndex(_providerFor(w)).scan();
      if (!current() || !fresh.destinationAvailable || fresh.truncated) {
        return 0;
      }
      final remover = LocalMediaRemoval(
        recordingsRoot: root,
        protectedRoots: [
          for (final other in db.workspaces)
            if (other.destinationPath != null)
              Directory(other.destinationPath!),
        ],
      );
      var freed = 0;
      var index = 0;
      for (final entry in candidates.entries) {
        if (stopWhen != null && await stopWhen()) break;
        index++;
        var checks = 0;
        final total = entry.value.length * 2;
        void onCheck() {
          report(
            'Verifying recording $index of ${candidates.length} · check ${checks + 1} of $total',
            (index - 1 + checks / total) / candidates.length,
          );
          checks++;
        }

        final id = entry.key;
        if (!safe(id)) continue;
        final remote = fresh.recordings.where((r) => r.id == id).singleOrNull;
        if (remote == null ||
            remote.deviceId != identity?.deviceId ||
            remote.creatorId != db.recording(id)?.creatorId ||
            !verifiedUpload(
              remote: remote,
              parts: db.segments(id),
              jobs: jobs,
              provider: w.id,
            )) {
          continue;
        }
        final plan = await remover.validate(
          recordingId: id,
          files: entry.value,
          onCheck: onCheck,
        );
        if (!plan.canRemove || plan.missingPaths.isNotEmpty || !safe(id)) {
          continue;
        }
        if (!StudioStoragePolicy.telegramReady(
              await account.request('getCurrentState'),
            ) ||
            !safe(id)) {
          break;
        }
        final result = await remover.remove(
          plan,
          stillSafe: () => safe(id),
          onCheck: onCheck,
        );
        if (!result.completed || result.missingPaths.isNotEmpty) {
          throw StateError(
            'Cleanup stopped. Some files changed or could not be removed. Check your gallery.',
          );
        }
        db.writeSetting(
          '${keepPlayable ? 'recoveryRemoved' : 'removed'}.${sha256.convert(utf8.encode(id))}',
          true,
        );
        freed += plan.bytes;
      }
      return freed;
    } finally {
      _clearing[this] = null;
      _usageRevision[this] = storageRevision + 1;
      if (!_shuttingDown) notifyListeners();
    }
  }

  Future<void> saveRecentDownloads({
    required Future<bool> Function(int count, int bytes) confirm,
  }) async {
    final w = workspace;
    final target = storagePolicy.gigabytes;
    if (!Platform.isWindows ||
        w == null ||
        target == 0 ||
        !storageIdle ||
        indexing ||
        !sharingConfigured(w)) {
      throw StateError(
        'Set a storage target and finish any active transfers first.',
      );
    }
    final key = _marksKey;
    await synchronizeLibrary();
    if (workspace == null || key != _marksKey || sharedIndexOffline) {
      throw StateError('Refresh this gallery online and try again.');
    }
    final refreshed = workspace;
    void check() {
      if (!identical(workspace, refreshed) ||
          !storageIdle ||
          indexing ||
          target != storagePolicy.gigabytes) {
        throw StateError('The gallery or storage changed. Try again.');
      }
    }

    check();
    final disk = WindowsRecordingDiskProbe();
    final used = await indexedMediaBytes();
    final free = (await disk.capacity(recordingRoot)).availableBytes;
    final budget = recentDownloadBudget(
      used: used,
      target: target * studioGigabyte,
      free: free,
      reserve: forecastSpaceNeeded,
    );
    final candidates =
        remoteRecordings
            .where(
              (r) =>
                  r.isComplete &&
                  !r.hasGaps &&
                  database!.recording(r.id) == null,
            )
            .toList()
          ..sort((a, b) => b.startUtc.compareTo(a.startUtc));
    int size(RemoteRecording r) =>
        r.segments.fold<int>(0, (n, s) => n + s.sizeBytes);
    final batch = newestWholeRecordings(candidates, budget, size);
    if (batch.isEmpty) {
      throw StateError(
        candidates.isEmpty
            ? 'No new complete recordings to download.'
            : 'The next recording won’t fit. Free up space or raise your storage target.',
      );
    }
    final bytes = batch.fold<int>(0, (n, r) => n + size(r));
    check();
    if (!await confirm(batch.length, bytes)) return;
    check();
    final remaining = (await disk.capacity(recordingRoot)).availableBytes;
    check();
    if (remaining < forecastSpaceNeeded + bytes * 2) {
      throw StateError('Free up space and try again.');
    }
    for (final r in batch) {
      if (_shuttingDown ||
          !identical(workspace, refreshed) ||
          recording ||
          busy ||
          broadcastHealth.active ||
          indexing) {
        throw StateError(
          'Download queue paused. Check Transfers before trying again.',
        );
      }
      await downloadRecording(r);
    }
  }

  Future<int> clearRecordingCache({
    bool manual = true,
    List<RemoteRecording>? live,
    Future<bool> Function()? enough,
    bool Function()? active,
  }) async {
    if (clearingDownloads) {
      if (manual) {
        throw StateError('Studio is already checking your downloads.');
      }
      return 0;
    }
    _clearing[this] = true;
    try {
      if (manual) notifyListeners();
      return await _clearCheckedCache(
        manual: manual,
        live: live,
        enough: enough,
        active: active,
      );
    } finally {
      _clearing[this] = null;
      if (manual && !_shuttingDown) notifyListeners();
    }
  }

  Future<int> _clearCheckedCache({
    required bool manual,
    List<RemoteRecording>? live,
    Future<bool> Function()? enough,
    bool Function()? active,
  }) async {
    final selected = workspace;
    if (live != null && (manual || !identical(live, remoteRecordings))) {
      return 0;
    }
    if (selected == null ||
        selected.storageProviderId != 'telegram' ||
        connections?.telegram?.ready != true ||
        sharedIndexOffline) {
      if (manual) {
        throw StateError(
          'Reconnect Telegram and refresh the gallery to check your saved copies.',
        );
      }
      return 0;
    }
    if (!storageIdle) {
      if (manual) {
        throw StateError(
          'Finish recording, sharing and editing before clearing downloads.',
        );
      }
      return 0;
    }
    final policy = storagePolicy;
    if (!manual && !policy.automatic && enough == null) return 0;
    final directory = recordingRoot.path;
    final account = connections!.telegram!;
    bool current() =>
        (active?.call() ?? true) &&
        storageIdle &&
        !sharedIndexOffline &&
        recordingRoot.path == directory &&
        (manual ||
            (storagePolicy.days == policy.days &&
                storagePolicy.gigabytes == policy.gigabytes)) &&
        identical(account, connections?.telegram) &&
        account.ready &&
        workspace?.id == selected.id &&
        workspace?.storageDestinationId == selected.storageDestinationId;
    var sharedFreed = 0;
    // A complete provider listing is required, never a restored library snapshot.
    if (live == null) {
      final result = await RemoteRecordingIndex(_providerFor(selected)).scan();
      if (!result.destinationAvailable ||
          result.truncated ||
          result.issues.isNotEmpty) {
        throw StateError(
          'Some shared files could not be checked. Your downloads have been kept.',
        );
      }
      live = result.recordings;
      if (enough != null &&
          current() &&
          StudioStoragePolicy.telegramReady(
            await account.request('getCurrentState'),
          )) {
        sharedFreed = await _releaseSharedDownloads(
          result.sharedFiles,
          selected.id,
          current,
          enough,
        );
        if (await enough()) return sharedFreed;
      }
    }
    if (!current()) return sharedFreed;
    final byPath = <String, TransferJob>{};
    final protect = <String>{};
    for (final job in jobs) {
      if (job.direction == TransferDirection.download &&
          job.status == TransferStatus.completed &&
          job.providerId == selected.id &&
          database!.readSetting(importMarker(job.id)) == true) {
        byPath[job.localPath] = job;
      } else if (job.direction == TransferDirection.upload ||
          job.status == TransferStatus.failed) {
        protect.add(job.localPath);
      }
    }
    final candidates = <StudioCacheItem>[];
    final files = <String, List<LocalMediaFile>>{};
    for (final remote in live) {
      final id = remote.id;
      if (!remote.isComplete ||
          remote.hasGaps ||
          remote.segments.isEmpty ||
          localCopyRemoved(id)) {
        continue;
      }
      final local = database!.recording(id);
      if (local == null ||
          local.workspaceId != selected.id ||
          !local.captureComplete ||
          local.deviceId != null && local.deviceId == identity?.deviceId ||
          !database!.recordingMediaComplete(id) ||
          database!.readSetting(
                'originals.${sha256.convert(utf8.encode(id))}',
              ) !=
              null) {
        continue;
      }
      final parts = database!.segments(id);
      if (parts.length != remote.segments.length) continue;
      final indexed = {for (final s in remote.segments) s.id: s};
      DateTime? newest;
      final copies = <LocalMediaFile>[];
      for (final s in parts) {
        final path = resolveLocalMediaPath(s.path);
        // Imports are staged under support. Clearing another drive cannot help.
        if (enough != null &&
            Platform.isWindows &&
            !p.isWithin(support.path, p.normalize(path))) {
          break;
        }
        final job = byPath[path];
        final part = indexed[s.id];
        if (job == null ||
            part == null ||
            protect.contains(path) ||
            part.sequence != s.sequence ||
            job.remoteKey != part.remoteFile.key ||
            part.remoteFile.providerId != selected.id ||
            job.remoteFile?.sha256 != s.sha256 ||
            part.sha256 != s.sha256 ||
            part.sizeBytes != s.sizeBytes ||
            part.remoteFile.sha256 != s.sha256 ||
            part.remoteFile.bytes != s.sizeBytes) {
          break;
        }
        if (newest == null || job.updatedUtc.isAfter(newest)) {
          newest = job.updatedUtc;
        }
        copies.add(
          LocalMediaFile(path: path, sizeBytes: s.sizeBytes, sha256: s.sha256),
        );
      }
      if (newest != null && copies.length == parts.length) {
        candidates.add(StudioCacheItem(id, remote.sizeBytes, newest));
        files[id] = copies;
      }
    }
    if (candidates.isEmpty) return sharedFreed;
    final used = await indexedMediaBytes();
    if (!current()) return sharedFreed;
    final chosen = policy.select(
      replaceable: candidates,
      now: DateTime.now().toUtc(),
      totalBytes: used,
      clearAll: manual || enough != null,
    );
    if (chosen.isEmpty || !current()) return sharedFreed;
    // A signed-in TDLib account can still serve a cached history offline.
    // Check the native connection only when actual removals are planned.
    final state = await account.request('getCurrentState');
    if (!StudioStoragePolicy.telegramReady(state) || !current()) {
      if (manual) {
        throw StateError(
          'Wait for Telegram to reconnect. No downloads were cleared.',
        );
      }
      return sharedFreed;
    }
    final remover = LocalMediaRemoval(
      recordingsRoot: recordingRoot,
      protectedRoots: [
        for (final w in database!.workspaces)
          if (w.destinationPath != null) Directory(w.destinationPath!),
      ],
    );
    var freed = sharedFreed;
    for (final id in chosen) {
      if (enough != null && await enough()) break;
      if (!current()) break;
      final plan = await remover.validate(recordingId: id, files: files[id]!);
      if (!plan.canRemove || plan.missingPaths.isNotEmpty || !current()) {
        continue;
      }
      if (enough != null && await enough()) break;
      final removed = await remover.remove(plan, stillSafe: current);
      if (_shuttingDown) break;
      if (removed.completed && removed.missingPaths.isEmpty) {
        database!.writeSetting(
          'removed.${sha256.convert(utf8.encode(id))}',
          true,
        );
        freed += plan.bytes;
      }
    }
    if (!_shuttingDown && freed > 0) {
      _usageRevision[this] = storageRevision + 1;
      notifyListeners();
    }
    return freed;
  }
}

// Logical file sizes. Never traverse links or include the installed bundle.
Future<Map<String, int>> measureStudioFolders(
  Map<String, Directory> roots,
) async {
  final totals = <String, int>{};
  for (final root in roots.entries) {
    if (await FileSystemEntity.type(root.value.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      continue;
    }
    await for (final file
        in root.value
            .list(recursive: true, followLinks: false)
            .handleError(
              (Object e) {},
              test: (e) => e is FileSystemException,
            )) {
      if (file is! File) continue;
      final path =
          '${root.key}/${p.split(p.relative(file.path, from: root.value.path)).join('/')}';
      final category = switch (path) {
        _ when path.startsWith('Library/Application Support/recordings/') =>
          'Recordings and downloads',
        _ when path.startsWith('Library/Application Support/stream-imports/') =>
          'Stream downloads',
        _ when path.startsWith('Library/Application Support/shared-media/') =>
          'Prepared uploads',
        _ when path.startsWith('Library/Application Support/thumbnails-v2/') =>
          'Thumbnails',
        _ when path.startsWith('Library/Application Support/Capture/') =>
          path.endsWith('.fragmented.mp4')
              ? 'Recording recovery copies'
              : path.endsWith('.mp4') && !path.contains('.pending-')
              ? 'Recordings'
              : 'Capture data and unfinished parts',
        _
            when path.startsWith('Documents/Exports/') &&
                p.basename(path).contains('.mp4.sb-') =>
          'Export working files',
        _ when path.startsWith('Documents/Exports/') => 'Exports',
        _
            when path.startsWith('Documents/Discord Voice/') &&
                p.basename(path).startsWith('Speaker-') =>
          'Individual speakers',
        _ when path.startsWith('Documents/Discord Voice/') => 'Discord voices',
        _ when path.startsWith('Library/Application Support/shared-files/') =>
          'Shared files',
        _
            when path.startsWith(
              'Library/Application Support/telegram-account/files/',
            ) =>
          'Telegram cache',
        _ when path.startsWith('Library/Application Support/preview-outbox/') =>
          'Previews',
        _ when path.startsWith('tmp/') || path.startsWith('Library/Caches/') =>
          'Temporary files',
        _ => 'Other app data',
      };
      final stat = await file.stat();
      if (stat.type == FileSystemEntityType.file) {
        totals[category] = (totals[category] ?? 0) + stat.size;
      }
    }
  }
  return Map.fromEntries(
    totals.entries.toList()..sort((a, b) => b.value.compareTo(a.value)),
  );
}
