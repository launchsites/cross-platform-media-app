part of 'workspace_controller.dart';

extension StudioStorage on WorkspaceController {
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
    if (storagePolicy.aboveTarget(used + forecastPartBytes)) {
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
        paths.add(resolveLocalMediaPath(s.path));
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

  bool get storageIdle =>
      !_shuttingDown &&
      !busy &&
      !recording &&
      !streamingBusy &&
      !broadcastHealth.active &&
      !finalizingCapture &&
      !preparingMedia &&
      _fileShareWork == null &&
      exportPhase == null &&
      !jobs.any((j) => !j.terminal);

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
      return await _clearCheckedCache(manual: manual, live: live);
    } finally {
      _clearing[this] = null;
      if (manual && !_shuttingDown) notifyListeners();
    }
  }

  Future<int> _clearCheckedCache({
    required bool manual,
    List<RemoteRecording>? live,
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
    if (!manual && !policy.automatic) return 0;
    final directory = recordingRoot.path;
    final account = connections!.telegram!;
    bool current() =>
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
    }
    if (!current()) return 0;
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
    if (candidates.isEmpty) return 0;
    final used = await indexedMediaBytes();
    if (!current()) return 0;
    final chosen = policy.select(
      replaceable: candidates,
      now: DateTime.now().toUtc(),
      totalBytes: used,
      clearAll: manual,
    );
    if (chosen.isEmpty || !current()) return 0;
    // A signed-in TDLib account can still serve a cached history offline.
    // Check the native connection only when actual removals are planned.
    final state = await account.request('getCurrentState');
    if (!StudioStoragePolicy.telegramReady(state) || !current()) {
      if (manual) {
        throw StateError(
          'Wait for Telegram to reconnect. No downloads were cleared.',
        );
      }
      return 0;
    }
    final remover = LocalMediaRemoval(
      recordingsRoot: recordingRoot,
      protectedRoots: [
        for (final w in database!.workspaces)
          if (w.destinationPath != null) Directory(w.destinationPath!),
      ],
    );
    var freed = 0;
    for (final id in chosen) {
      if (!current()) break;
      final plan = await remover.validate(recordingId: id, files: files[id]!);
      if (!plan.canRemove || plan.missingPaths.isNotEmpty || !current()) {
        continue;
      }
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
