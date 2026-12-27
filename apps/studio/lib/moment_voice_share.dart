part of 'workspace_controller.dart';

extension SharedVoiceMixes on WorkspaceController {
  /// Called only by the individual recording's Share voices action.
  Future<void> shareRecordingVoice(
    String recordId, {
    required Future<bool> Function(String warning) confirm,
  }) async {
    final w = workspace;
    final queue = transfers;
    final rec = database?.recording(recordId);
    final sender = connections?.telegram;
    if (w == null ||
        queue == null ||
        rec == null ||
        identity == null ||
        rec.workspaceId != w.id ||
        rec.deviceId != identity!.deviceId ||
        rec.creatorId != identity!.participantId ||
        !sharingConfigured(w)) {
      throw StateError(
        'Choose your own recording and a sharing destination first.',
      );
    }
    void check() {
      if (_shuttingDown ||
          !identical(transfers, queue) ||
          !identical(workspace, w) ||
          database?.recording(recordId)?.startUtc != rec.startUtc ||
          (w.storageProviderId == 'telegram' &&
              (!identical(sender, connections?.telegram) ||
                  sender?.ready != true))) {
        throw StateError('Check the sharing destination and try again.');
      }
      if (recording ||
          discordVoice.saving ||
          discordVoice.active ||
          rec.status == 'recording') {
        throw StateError('Finish recording and saving voices first.');
      }
    }

    check();
    final source = await localVoiceForSharing(rec);
    final size = await source.length();
    if (size > 1800000000) {
      throw StateError('This call is too large to share in one file.');
    }
    final sum = await sha256File(source);
    final stamp = voiceReference(rec, sum);
    bool duplicate() =>
        jobs.any(
          (j) =>
              j.providerId == w.id &&
              j.direction == TransferDirection.upload &&
              j.status != TransferStatus.cancelled &&
              sameVoiceReference(j.metadata, stamp),
        ) ||
        sharedFiles.any(
          (f) =>
              f.providerId == w.id &&
              f.sha256 == sum &&
              sameVoiceReference(f.metadata, stamp),
        );
    check();
    if (duplicate()) {
      throw StateError('These voices are already shared or in Transfers.');
    }
    final audience = w.storageProviderId == 'telegram'
        ? 'Everyone in this Telegram channel'
        : 'Anyone with access to the shared folder';
    final mb = (size / 1000000).ceil();
    final approved = await confirm(
      'Share the entire Discord conversation saved with this recording ($mb MB) to $sharingDestination? $audience can listen, save or forward it. Only share with everyone’s permission. The separate speaker tracks stay on this device.',
    );
    if (!approved) return;
    check();
    if (duplicate()) return;
    final imports = Directory(p.join(support.path, 'imports'));
    await imports.create(recursive: true);
    if (await FileSystemEntity.type(imports.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw StateError('Couldn’t safely prepare the voice file.');
    }
    final id = const Uuid().v4();
    final dir = await Directory(p.join(imports.path, id)).create();
    final copy = File(p.join(dir.path, 'Voices.wav'));
    var enqueued = false;
    try {
      if ((await localVoiceForSharing(rec)).path != source.path) {
        throw StateError('The saved call changed. Try again.');
      }
      await source.copy(copy.path);
      if (await sha256File(copy) != sum) {
        throw StateError('The saved call changed. Try again.');
      }
      check();
      if (duplicate()) return;
      queue.enqueueUpload(
        providerId: w.id,
        sourcePath: copy.path,
        remoteKey: 'shared-files/$id/Voices.wav',
        metadata: {
          'schemaVersion': 1,
          'kind': 'sharedFile',
          'displayName': 'Voices.wav',
          'creatorName': rec.creatorName,
          'creatorId': rec.creatorId,
          'studioVoice': stamp,
        },
      );
      enqueued = true;
      notifyListeners();
    } finally {
      if (!enqueued) {
        try {
          await copy.delete();
        } on FileSystemException {
          /* No upload was queued. Preserve the original. */
        }
        try {
          await dir.delete();
        } on FileSystemException {
          /* No upload was queued. Preserve the original. */
        }
      }
    }
  }

  Future<List<Map<String, Object?>>> voicesForMoments(
    List<Span> ranges, {
    Set<String>? recordingIds,
    bool previewOnly = false,
    bool includeRemote = false,
    bool playback = false,
  }) async {
    final w = workspace;
    if (w == null || discordVoice.saving) return [];
    final current = library()
        .where((r) => recordingIds == null || recordingIds.contains(r.id))
        .toList();
    if (includeRemote) {
      final known = current.map((r) => r.id).toSet();
      for (final r in remoteRecordings) {
        if (r.creatorId == null ||
            !r.isComplete ||
            r.hasGaps ||
            (recordingIds != null && !recordingIds.contains(r.id)) ||
            r.segments.isEmpty ||
            r.segments.any((s) => s.remoteFile.providerId != w.id) ||
            !known.add(r.id)) {
          continue;
        }
        try {
          current.add(
            RecordingRecord(
              id: r.id,
              workspaceId: w.id,
              startUtc: r.startUtc,
              creatorId: r.creatorId,
              creatorName: r.creatorName,
              sourceName: r.sourceName,
            ),
          );
        } on FormatException {
          continue;
        } on ArgumentError {
          continue;
        }
      }
    }
    final files = sharedFiles.where((f) => f.providerId == w.id).toList();
    final generation = _voiceGeneration;
    final voices = await momentVoices(
      ranges,
      current,
      shared: files,
      previewOnly: previewOnly,
      streamVoice: playback && !previewOnly && w.storageProviderId == 'telegram'
          ? (file) => _streamVoice(file, generation)
          : null,
      download: (file) async {
        if (_shuttingDown || workspace?.id != w.id) {
          throw StateError('Gallery changed.');
        }
        final path = playback
            ? await _fetchSharedFile(file, playback: true)
            : await downloadSharedFile(file);
        final directory = p.join(
          support.path,
          'shared-files',
          w.id,
          sha256.convert(utf8.encode(file.key)).toString(),
        );
        if (!p.equals(p.dirname(path), directory)) {
          throw StateError('Unexpected voice file location.');
        }
        return path;
      },
    );
    if (_shuttingDown || workspace?.id != w.id) {
      throw StateError('Gallery changed.');
    }
    return voices;
  }
}
