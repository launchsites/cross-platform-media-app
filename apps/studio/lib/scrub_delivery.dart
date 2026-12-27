part of 'workspace_controller.dart';

extension _ScrubDelivery on WorkspaceController {
  // Only newly queued parts opt in. Never scan old recordings for publishing.
  void _notePreviewJobs(List<TransferJob> before, List<TransferJob> after) {
    if (!_previewPlatform || _shuttingDown || database == null) return;
    final w = workspace;
    if (w == null ||
        w.storageProviderId != 'telegram' ||
        w.storageDestinationId == null) {
      return;
    }
    final previous = {for (final j in before) j.id};
    for (final j in after) {
      if (previous.contains(j.id) ||
          j.terminal ||
          j.direction != TransferDirection.upload ||
          j.providerId != w.id ||
          j.metadata['segment'] is! Map ||
          !j.localPath.toLowerCase().endsWith('.mp4')) {
        continue;
      }
      try {
        final part = ExpectedRemoteSegment.fromJson(
          Map<String, Object?>.from(j.metadata['segment'] as Map),
        );
        database!.writeSetting(_previewKey(j), [
          w.storageDestinationId,
          part.sha256,
        ]);
      } catch (_) {
        // Malformed optional metadata must not block the original transfer.
      }
    }
  }

  String _previewKey(TransferJob job) =>
      'preview.pending.${sha256.convert(utf8.encode(jsonEncode([job.providerId, job.id])))}';

  bool get _previewPlatform => Platform.isIOS || Platform.isWindows;

  bool get _canPreparePreviews =>
      !_shuttingDown &&
      appForeground &&
      (!recording || Platform.isIOS) &&
      !broadcastHealth.active &&
      !streamingBusy &&
      !sharingPausedForCapture &&
      !_queueRebuilding &&
      !indexing &&
      _scrubPlayer == null &&
      (availableBytes == null || availableBytes! > 3600000000);

  bool get _canPostPreviews =>
      _canPreparePreviews &&
      !recording &&
      !_sharingSnapshot.any((j) => !j.terminal);

  void _schedulePreviews() {
    if (!_previewPlatform || _shuttingDown) return;
    // Settings changes also update pacing before the first gallery is linked.
    // No delivery can run without a Telegram destination and queued media.
    if (!_canPreparePreviews ||
        workspace?.storageProviderId != 'telegram' ||
        workspace?.storageDestinationId == null ||
        _sharingSnapshot.isEmpty) {
      _scrubTimer?.cancel();
      _scrubTimer = null;
      _scrubUpload?.cancel();
      return;
    }
    if (_scrubUpload != null || _scrubTimer != null) return;
    _scrubTimer = Timer(const Duration(seconds: 3), () {
      _scrubTimer = null;
      if (_canPreparePreviews) _track(_deliverPreviews());
    });
  }

  Future<File?> _prepareScrubFile(
    TransferJob job,
    ExpectedRemoteSegment part,
    Directory dir,
    CancellationToken cancel,
    bool Function() invalid,
  ) async {
    final file = File(job.localPath);
    final hash = part.sha256;
    final cached = File(p.join(dir.path, '$hash.bin'));
    final proof = 'preview.digest.$hash';
    if (await cached.exists() &&
        await ScrubPack.read(cached) != null &&
        database!.readSetting(proof) ==
            await sha256File(cached, cancellation: cancel)) {
      return cached;
    }
    final duration = Duration(
      microseconds: part.endOffsetUs - part.startOffsetUs,
    );
    if (invalid() ||
        duration > const Duration(minutes: 10) ||
        await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file) {
      return null;
    }
    final before = await file.stat();
    if (before.size != part.sizeBytes ||
        await sha256File(file, cancellation: cancel) != hash ||
        invalid()) {
      return null;
    }
    final tmp = File('${cached.path}.partial');
    try {
      if (await tmp.exists()) await tmp.delete();
      await generateScrubPack(
        file,
        tmp,
        duration,
        invalid,
        recording: () => recording,
        ffmpegPath: Platform.isWindows ? ffmpegPath : null,
      );
      final after = await file.stat();
      if (invalid() ||
          before.changed != after.changed ||
          before.modified != after.modified ||
          before.size != after.size) {
        return null;
      }
      final pack = await ScrubPack.read(tmp);
      if (pack == null || invalid()) return null;
      final digest = await sha256File(tmp, cancellation: cancel);
      await tmp.rename(cached.path);
      database!.writeSetting(proof, digest);
      previewFrames.install(hash, pack);
      return cached;
    } finally {
      if (await tmp.exists()) await tmp.delete();
    }
  }

  Future<void> _deliverPreviews() async {
    final w = workspace;
    final account = connections?.telegram;
    if (!_canPreparePreviews ||
        _scrubUpload != null ||
        w == null ||
        w.storageProviderId != 'telegram' ||
        w.storageDestinationId == null ||
        account == null ||
        !account.ready) {
      return;
    }
    final cancel = _scrubUpload = CancellationToken();
    final snapshot = _sharingSnapshot;
    bool invalid() =>
        cancel.isCancelled ||
        !_canPreparePreviews ||
        !identical(account, connections?.telegram) ||
        !account.ready ||
        workspace?.id != w.id ||
        workspace?.storageDestinationId != w.storageDestinationId;
    bool retry = false;
    try {
      final provider = _galleryProvider(w);
      if (provider is! TelegramStorageProvider) return;
      final jobs = {
        for (final job in snapshot)
          if (job.providerId == w.id &&
              job.direction == TransferDirection.upload)
            job.id: job,
      };
      final prepared = <String, File>{};
      final records = <String>{};
      final scope = sha256.convert(
        utf8.encode(jsonEncode([w.id, w.storageDestinationId])),
      );
      final dir = Directory(
        p.join(support.path, 'preview-outbox', scope.toString()),
      );
      for (final job in jobs.values) {
        if (invalid()) return;
        if (job.metadata['segment'] is! Map ||
            job.status == TransferStatus.cancelled ||
            job.status == TransferStatus.failed) {
          continue;
        }
        final pending = database!.readSetting(_previewKey(job));
        if (pending is! List ||
            pending.length != 2 ||
            pending.first != w.storageDestinationId) {
          continue;
        }
        try {
          final part = ExpectedRemoteSegment.fromJson(
            Map<String, Object?>.from(job.metadata['segment'] as Map),
          );
          if (pending.last != part.sha256 || job.id != part.id) continue;
          records.add(part.recordingId);
          await dir.create(recursive: true);
          final pack = await _prepareScrubFile(job, part, dir, cancel, invalid);
          if (pack != null) prepared[part.sha256] = pack;
        } catch (_) {
          // Leave this part missing rather than substitute a different scene.
        }
      }
      for (final id in records) {
        if (invalid() || !_canPostPreviews) return;
        final job = jobs['manifest-$id'];
        if (job == null || job.status != TransferStatus.completed) continue;
        Directory? temp;
        Timer? guard;
        try {
          final manifest = RecordingFinalManifest.fromJson(job.metadata);
          final expected = manifest.expectedSegments;
          if (!manifest.captureComplete ||
              expected.isEmpty ||
              expected.length > 1000 ||
              expected.any(
                (s) =>
                    s.recordingId != id ||
                    jobs[s.id]?.status != TransferStatus.completed ||
                    jobs[s.id]?.remoteFile?.sha256 != s.sha256,
              )) {
            continue;
          }
          final parts = {
            for (final s in expected) s.sha256: prepared[s.sha256],
          };
          if (parts.values.every((file) => file == null)) continue;
          temp = await Directory.systemTemp.createTemp('studio-archive-');
          final out = File(p.join(temp.path, 'previews.bin'));
          await ScrubArchive.write(out, parts);
          if (invalid() || !_canPostPreviews) return;
          guard = Timer.periodic(const Duration(milliseconds: 250), (_) {
            if (invalid() || !_canPostPreviews) cancel.cancel();
          });
          await provider.sendScrubPack(expected.first.sha256, out, cancel);
          if (invalid()) return;
          for (final s in expected) {
            database!.writeSetting(_previewKey(jobs[s.id]!), null);
          }
          for (final file in parts.values.whereType<File>()) {
            if (await file.exists()) await file.delete();
          }
        } catch (_) {
          retry = true;
        } finally {
          guard?.cancel();
          await temp?.delete(recursive: true);
        }
      }
    } catch (_) {
      // Optional previews must never affect recording or the main queue.
    } finally {
      _scrubUpload = null;
      if (!_shuttingDown &&
          (cancel.isCancelled || !identical(snapshot, _sharingSnapshot))) {
        _schedulePreviews();
      } else if (!_shuttingDown && retry) {
        _scrubTimer = Timer(const Duration(minutes: 2), () {
          _scrubTimer = null;
          _schedulePreviews();
        });
      }
    }
  }
}
