part of 'workspace_controller.dart';

DateTime? importedStart(RemoteFile file) {
  final info = file.metadata['streamImport'];
  if (info is! Map ||
      info['schemaVersion'] != 1 ||
      info['recordedUtc'] is! String) {
    return null;
  }
  final time = DateTime.tryParse(info['recordedUtc'] as String);
  if (time == null || !time.isUtc || time.year < 2000 || time.year > 2100) {
    return null;
  }
  return time;
}

extension SharedMoments on WorkspaceController {
  String get _marksKey => workspaceSettingKey(
    'moments',
    jsonEncode([
      workspace!.id,
      workspace!.storageProviderId,
      workspace!.storageDestinationId,
      workspace!.destinationPath,
    ]),
  );
  List<HighlightMark> get _ownMarks {
    final rows = database?.readSetting(_marksKey);
    if (rows is! List) return [];
    return rows.map(HighlightMark.parse).whereType<HighlightMark>().toList();
  }

  List<Moment> get moments {
    if (workspace == null) return [];
    final marks = _ownMarks;
    for (final f in sharedFiles) {
      if (f.providerId == workspace!.id && f.key.endsWith('/Highlights.json')) {
        marks.addAll(readMarks(f.metadata['studioClips']));
      }
    }
    for (final r in remoteRecordings) {
      for (final s in r.segments) {
        marks.addAll(readMarks(s.remoteFile.metadata['studioClips']));
      }
    }
    return mergeMarks(marks);
  }

  /// Only the live capture's tiny preview buffer or a finalized local part
  /// may supply a frame. Never open the writer's current file or fetch media.
  static final _decoding = Expando<bool>();
  Future<Uint8List?> windowsFrame(
    SegmentRecord part,
    Duration offset,
    bool Function() current,
  ) async {
    bool ready() => !_shuttingDown && !broadcastHealth.active && current();
    if (_decoding[this] == true || !ready()) return null;
    _decoding[this] = true;
    try {
      final file = File(part.path);
      if ((await file.stat()).size != part.sizeBytes) return null;
      return await desktopPreviewFrame(ffmpegPath, file, offset, ready);
    } finally {
      _decoding[this] = false;
    }
  }

  Future<Uint8List?> highlightPreview(
    String recordingId,
    Duration position,
    bool Function() current,
  ) async {
    bool active() =>
        current() &&
        !_shuttingDown &&
        recording &&
        activeRecordingId == recordingId &&
        !_pressureReasons.contains('thermal') &&
        !_pressureReasons.contains('disk');
    if (!active() || position.isNegative || position > duration) return null;
    final recent = !Platform.isIOS
        ? null
        : await AppleRecordingEngine.recentGameFrame(recordingId, position);
    if (!active()) return null;
    if (recent != null) return recent;
    if (broadcastHealth.active) return null;
    final us = position.inMicroseconds;
    final part = database
        ?.segments(recordingId)
        .where((part) => part.startOffsetUs <= us && us < part.endOffsetUs)
        .firstOrNull;
    if (part == null) return null;
    final offset = Duration(microseconds: us - part.startOffsetUs);
    if (recorder?.engine is WindowsRecordingEngine) {
      return windowsFrame(part, offset, active);
    }
    final path = await _thumbnailQueue.run(
      'clip:$recordingId:${part.sequence}:$us',
      () async {
        if (!active() ||
            broadcastHealth.active ||
            await FileSystemEntity.type(part.path, followLinks: false) !=
                FileSystemEntityType.file ||
            await File(part.path).length() != part.sizeBytes ||
            !active()) {
          return null;
        }
        return AppleRecordingEngine.thumbnail(
          part.path,
          position: offset,
          maxWidth: 256,
          maxTimeErrorSeconds: 5,
        ).timeout(const Duration(seconds: 6));
      },
    );
    if (!active() ||
        path == null ||
        await FileSystemEntity.type(path, followLinks: false) !=
            FileSystemEntityType.file ||
        await File(path).length() > 512 * 1024) {
      return null;
    }
    return File(path).readAsBytes();
  }

  Future<bool Function()?> markLast(
    Duration length, {
    ({String recordingId, Duration elapsed})? at,
  }) async {
    if (at != null && at.recordingId != activeRecordingId) {
      throw StateError('That recording has ended.');
    }
    final rec = activeRecordingId == null
        ? null
        : database?.recording(activeRecordingId!);
    if (!recording || rec == null || rec.workspaceId != workspace?.id) {
      throw StateError('Start a recording first.');
    }
    final start = rec.startUtc.microsecondsSinceEpoch;
    final elapsed = at?.elapsed ?? duration;
    if (elapsed > duration) throw StateError('That recording has changed.');
    final end = start + elapsed.inMicroseconds;
    if (end <= start) throw StateError('Wait for the first second of video.');
    final key = _marksKey;
    final id = _saveMoment(
      Span(math.max(start, end - length.inMicroseconds), end),
    );
    if (id == null) return null;
    return () {
      if (_shuttingDown ||
          workspace == null ||
          key != _marksKey ||
          _publishingMarks.contains(key)) {
        return false;
      }
      final current = _ownMarks;
      final sent = database!.readSetting('sent.$key');
      if (current.isEmpty ||
          current.last.id != id ||
          (sent is int && sent >= current.length) ||
          jobs.any(
            (j) => readMarks(j.metadata['studioClips']).any((m) => m.id == id),
          ) ||
          remoteRecordings.any(
            (r) => r.segments.any(
              (s) => readMarks(
                s.remoteFile.metadata['studioClips'],
              ).any((m) => m.id == id),
            ),
          )) {
        return false;
      }
      current.removeLast();
      database!.writeSetting(key, current.map((m) => m.data).toList());
      _updateMoments();
      return true;
    };
  }

  Future<void> addMoment(
    Span range, {
    String title = '',
    bool share = false,
  }) async {
    _saveMoment(range, title: title);
    if (share) await publishMoments(explicit: true);
  }

  // Bind Undo to this tap before another tap can append a different mark.
  String? _saveMoment(Span range, {String title = ''}) {
    final mark = HighlightMark(
      range.start,
      range.end,
      creatorName,
      title: title.trim(),
    );
    final rows = _ownMarks;
    final id = mark.id;
    if (rows.any((r) => r.id == id)) return null;
    rows.add(mark);
    database!.writeSetting(_marksKey, rows.map((m) => m.data).toList());
    _updateMoments();
    return id;
  }

  Map<String, Object> _batch(Iterable<HighlightMark> items) => {
    'version': 1,
    'marks': items.map((m) => m.data).toList(),
  };
  Map<String, Object> _markBackup(RecordingRecord record) {
    if (record.workspaceId != workspace?.id || workspace?.autoShare != true) {
      return {};
    }
    final start = record.startUtc.microsecondsSinceEpoch;
    final own = _ownMarks;
    if (own.isEmpty) return {};
    final withheld = _withheldMarks;
    final marks = own.reversed
        .where(
          (m) =>
              !withheld.contains(m.id) &&
              m.end > start &&
              m.start <
                  (record.endUtc ?? DateTime.now()).microsecondsSinceEpoch,
        )
        .take(24);
    return marks.isEmpty ? {} : {'studioClips': _batch(marks)};
  }

  Iterable<TransferJob> get _clipUploads => jobs.where(
    (job) =>
        job.direction == TransferDirection.upload &&
        job.providerId == workspace!.id &&
        job.id.startsWith('highlights-${workspace!.id}-') &&
        job.remoteKey.endsWith('/Highlights.json'),
  );

  // A cancelled batch must not reappear in a later video's backup metadata.
  Set<String> get _withheldMarks => {
    for (final j in _clipUploads)
      if (j.status == TransferStatus.cancelled ||
          j.status == TransferStatus.paused)
        for (final m in readMarks(j.metadata['studioClips'])) m.id,
  };

  static final _publishing = Expando<Completer<void>>();

  Future<void> publishMoments({bool explicit = false}) async {
    final w = workspace;
    if (w == null ||
        database == null ||
        transfers == null ||
        !sharingConfigured(w) ||
        (!explicit && (!w.autoShare || recording))) {
      if (explicit) {
        throw StateError('Connect your gallery before sharing clips.');
      }
      return;
    }
    final key = _marksKey;
    bool current() =>
        !_shuttingDown &&
        workspace?.id == w.id &&
        _marksKey == key &&
        (explicit || workspace!.autoShare);
    // An editor can extend a clip while the previous batch is being flushed.
    // Serialize snapshots instead of dropping the second share request.
    while (_publishing[this] != null) {
      await _publishing[this]!.future;
      if (!current()) return;
    }
    final marks = _ownMarks;
    if (marks.isEmpty) return;
    final cursor = database!.readSetting('sent.$key');
    if (!explicit && cursor == marks.length) return;
    final gate = _publishing[this] = Completer<void>();
    _publishingMarks.add(key);
    try {
      // A cursor means queued, never delivered. On explicit retry, compare
      // each mark against durable jobs, including batches from older versions.
      final covered = <String>{};
      final withheld = <String>{};
      final failed = <TransferJob>[];
      for (final job in _clipUploads) {
        final ids = readMarks(job.metadata['studioClips']).map((m) => m.id);
        if (job.status == TransferStatus.cancelled ||
            job.status == TransferStatus.paused) {
          withheld.addAll(ids);
        }
        if (explicit && job.status == TransferStatus.cancelled) continue;
        if (explicit && job.status == TransferStatus.failed) {
          failed.add(job);
          continue;
        }
        covered.addAll(ids);
      }

      final ownIds = marks.map((m) => m.id).toSet();
      for (final job in failed) {
        final rows = readMarks(job.metadata['studioClips']);
        if (rows.isEmpty ||
            rows.any((m) => !ownIds.contains(m.id)) ||
            rows.every((m) => covered.contains(m.id))) {
          continue;
        }
        final bytes = utf8.encode(jsonEncode(_batch(rows)));
        final digest = sha256.convert(bytes).toString();
        if (job.remoteKey != 'shared-files/$digest/Highlights.json' ||
            job.localPath != _clipPath(digest)) {
          continue;
        }
        await _writeClips(digest, bytes);
        if (!current()) return;
        final status = transferDatabase!.get(job.id)?.status;
        if (status == TransferStatus.failed) transfers!.resume(job.id);
        if (status != TransferStatus.cancelled && status != null) {
          covered.addAll(rows.map((m) => m.id));
        }
      }
      final pending = marks.where((m) => !covered.contains(m.id)).toList();
      final backup = marks
          .where((m) => covered.contains(m.id) && !withheld.contains(m.id))
          .toList()
          .reversed
          .take(8)
          .toList()
          .reversed
          .toList();
      for (var i = 0; i < pending.length; i += 48) {
        final end = math.min(pending.length, i + 48);
        final batch = _batch([
          if (i == 0) ...backup,
          ...pending.sublist(math.max(0, i - 8), end),
        ]);
        final bytes = utf8.encode(jsonEncode(batch));
        final digest = sha256.convert(bytes).toString();
        final base = 'highlights-${w.id}-$digest';
        await _writeClips(digest, bytes);
        if (!current()) return;
        transfers!.enqueueUpload(
          id: transferDatabase!.get(base) == null
              ? base
              : '$base-${newTransferId()}',
          providerId: w.id,
          sourcePath: _clipPath(digest),
          remoteKey: 'shared-files/$digest/Highlights.json',
          metadata: {
            'schemaVersion': 1,
            'kind': 'sharedFile',
            'displayName': 'Highlights.json',
            'creatorName': creatorName,
            'studioClips': batch,
          },
        );
      }
      database!.writeSetting('sent.$key', marks.length);
    } finally {
      _publishingMarks.remove(key);
      _publishing[this] = null;
      gate.complete();
    }
  }

  String _clipPath(String digest) => p.join(
    support.path,
    'shared-files',
    // iPad restores managed paths only under a UUID and content digest.
    const Uuid().v5('6ba7b810-9dad-11d1-80b4-00c04fd430c8', _marksKey),
    digest,
    'Highlights.json',
  );

  Future<void> _writeClips(String digest, List<int> bytes) async {
    final file = File(_clipPath(digest));
    await file.parent.create(recursive: true);
    if (!p.isWithin(
          await support.resolveSymbolicLinks(),
          await file.parent.resolveSymbolicLinks(),
        ) ||
        await FileSystemEntity.type(file.path, followLinks: false) ==
            FileSystemEntityType.link) {
      throw StateError('Could not safely save the clip list.');
    }
    await file.writeAsBytes(bytes, flush: true);
  }
}

Span? replayPartSpan(RemoteFile f) {
  final start = importedStart(f);
  if (start == null || GiftTag.tryParse(f.metadata['studioGift']) != null) {
    return null;
  }
  final info = f.metadata['streamImport'] as Map;
  final name = info['name'];
  final seconds = info['durationSeconds'];
  final offset = info['offsetUs'] ?? 0;
  final length =
      info['durationUs'] ??
      (seconds is int && seconds > 0 && seconds <= 86400
          ? seconds * 1000000
          : 0);
  if (name is! String ||
      name.trim().isEmpty ||
      name.length > 128 ||
      offset is! int ||
      offset < 0 ||
      offset > 86400000000 ||
      length is! int ||
      length <= 0 ||
      length > 86400000000) {
    return null;
  }
  final t = start.microsecondsSinceEpoch + offset;
  return Span(t, t + length);
}

bool replayMatched(RemoteFile file) {
  final info = file.metadata['streamImport'];
  return info is Map && info['audioMatched'] == true;
}

extension MomentEditing on WorkspaceController {
  Future<void> shareReplay(StreamImport item) async {
    final w = workspace!;
    if (recording || broadcastHealth.active || busy || exportPhase != null) {
      throw StateError(
        'Finish recording or exporting before importing a replay.',
      );
    }
    var time = item.recordedUtc;
    var matched = false;
    if (database!.readSetting('waveformAlignment') != false) {
      busy = true;
      _updateMoments();
      try {
        time = await alignReplay(
          item,
          library(),
          database!.segments,
          MediaToolchain(ffmpegPath: ffmpegPath, ffprobePath: ffprobePath),
          onMatch: (value) => matched = value,
          workspaceId: w.id,
          replayJobs: jobs,
          support: support,
        );
      } finally {
        busy = false;
        if (!_shuttingDown) _updateMoments();
      }
    }
    if (_shuttingDown ||
        workspace?.id != w.id ||
        workspace?.storageDestinationId != w.storageDestinationId ||
        workspace?.destinationPath != w.destinationPath) {
      throw StateError('Gallery changed. Open the recording again.');
    }
    await shareFile(
      item.path,
      streamImport: StreamImport(
        item.path,
        item.name,
        time,
        item.sha256,
        item.source,
        item.durationSeconds,
        audioMatched: matched,
      ),
    );
  }

  Map<String, String> get galleryDayLabels {
    final spans = <String, Span>{};
    for (final r in remoteRecordings) {
      final start = r.startUtc.microsecondsSinceEpoch;
      spans[r.id] = Span(start, start + r.duration.inMicroseconds);
    }
    for (final r in library()) {
      final start = r.startUtc.microsecondsSinceEpoch;
      spans.putIfAbsent(
        r.id,
        () => Span(start, (r.endUtc ?? r.startUtc).microsecondsSinceEpoch),
      );
    }
    return galleryDays(spans, dateLabel);
  }

  Future<String> editMoments(
    List<Span> requested,
    Directory? parent, {
    Set<String>? recordingIds,
    Set<String>? replayKeys,
    bool separate = false,
  }) async {
    final fullSelection =
        recordingIds != null && replayKeys != null && requested.isEmpty;
    if (busy ||
        recording ||
        broadcastHealth.active ||
        streamingBusy ||
        exportPhase != null ||
        (requested.isEmpty && !fullSelection)) {
      throw StateError('Finish recording or streaming first.');
    }
    final w = workspace!;
    final destination = _marksKey;
    void check() {
      if (_shuttingDown || workspace?.id != w.id || _marksKey != destination) {
        throw StateError('The gallery changed. Choose the clips again.');
      }
    }

    busy = true;
    _updateMoments();
    try {
      if (sharingConfigured(w) && !indexing) await synchronizeLibrary();
      check();
      final selectedRanges = fullSelection
          ? requested
          : withReplayHandles(
              requested,
              sharedFiles
                  .where((f) => f.providerId == w.id && !replayMatched(f))
                  .map(replayPartSpan)
                  .whereType<Span>(),
            );
      bool wanted(Span s) =>
          fullSelection || selectedRanges.any((r) => s.intersect(r) != null);
      final ids = <String>[];
      for (final recording in remoteRecordings.toList()) {
        if (recordingIds != null && !recordingIds.contains(recording.id)) {
          continue;
        }
        final start = recording.startUtc.microsecondsSinceEpoch;
        final parts = {
          for (final part in recording.segments)
            if (wanted(
              Span(start + part.startOffsetUs, start + part.endOffsetUs),
            ))
              part.sequence,
        };
        if (parts.isEmpty) continue;
        ids.addAll(await downloadRecording(recording, onlyParts: parts));
        check();
      }
      if (ids.isNotEmpty) {
        await transfers!.awaitCompleted(ids);
        await reconcileDownloads();
        check();
      }
      final inputs = <MomentSource>[];
      final foundRecordings = <String>{};
      final foundReplays = <String>{};
      for (final r in library()) {
        if (recordingIds != null && !recordingIds.contains(r.id)) continue;
        final t = r.startUtc.microsecondsSinceEpoch;
        for (final s in database!.segments(r.id)) {
          final part = MomentSource(
            t + s.startOffsetUs,
            t + s.endOffsetUs,
            r.creatorId ?? 'local:${r.creatorName}',
            r.creatorName,
            s.path,
            r.id,
          );
          if (!wanted(part)) continue;
          if (await FileSystemEntity.type(s.path, followLinks: false) !=
                  FileSystemEntityType.file ||
              await sha256File(File(s.path)) != s.sha256) {
            throw StateError(
              'A selected video part is missing or damaged. Refresh Gallery and retry.',
            );
          }
          foundRecordings.add(r.id);
          inputs.add(part);
        }
      }
      for (final f in sharedFiles.toList()) {
        if (replayKeys != null && !replayKeys.contains(f.key)) continue;
        if (f.providerId != w.id) continue;
        final part = replayPartSpan(f);
        if (part == null || !wanted(part)) continue;
        final name = (f.metadata['streamImport'] as Map)['name'] as String;
        final t = part.start;
        final length = part.length;
        final path = await downloadSharedFile(f);
        check();
        foundReplays.add(f.key);
        final collection = f.metadata['mediaCollection'];
        final group = collection is Map ? collection['id'] : null;
        final sourceId = group is String && group.isNotEmpty
            ? jsonEncode([
                group,
                (f.metadata['streamImport'] as Map)['sha256'],
                importedStart(f)?.toIso8601String(),
                name,
              ])
            : f.key;
        inputs.add(
          MomentSource(
            t,
            t + length,
            'import:$name',
            name,
            path,
            'import:$sourceId',
          ),
        );
      }
      if (fullSelection &&
          (!foundRecordings.containsAll(recordingIds) ||
              !foundReplays.containsAll(replayKeys))) {
        throw StateError(
          'Some selected footage is unavailable. Refresh the gallery and check your selection.',
        );
      }
      if (inputs.isEmpty) {
        throw StateError(
          'No footage for this clip yet. Refresh after the videos have been shared.',
        );
      }
      inputs.sort((a, b) => a.start.compareTo(b.start));

      final ranges = coveredRanges(
        fullSelection
            ? [
                Span(
                  inputs.first.start,
                  inputs.map((i) => i.end).reduce((a, b) => a > b ? a : b),
                ),
              ]
            : selectedRanges,
        inputs,
      );
      final lanes = momentOutputs(
        inputs,
        fullSelection ? ranges : selectedRanges,
        independent: separate,
        full: fullSelection,
      );
      final voices = separate
          ? <Map<String, Object?>>[]
          : await voicesForMoments(ranges, recordingIds: recordingIds);
      check();
      if (Platform.isIOS) {
        return (await const MethodChannel(
              'media_workspace/apple',
            ).invokeMethod<String>('renderMoments', {
              'lanes': lanes,
              if (separate) 'independent': true,
              if (voices.isNotEmpty) 'voices': voices,
            })) ??
            (throw StateError('Could not prepare clips.'));
      }
      return await renderDesktopMoments(
        parent!,
        lanes,
        MediaToolchain(ffmpegPath: ffmpegPath, ffprobePath: ffprobePath),
        voices: voices,
      );
    } finally {
      busy = false;
      if (!_shuttingDown) _updateMoments();
    }
  }
}

List<List<RemoteFile>> groupGalleryFiles(List<RemoteFile> files) {
  final groups = <String, List<RemoteFile>>{};
  for (final f in files) {
    final collection = f.metadata['mediaCollection'];
    final info = f.metadata['streamImport'];
    final id = collection is Map ? collection['id'] : null;
    final key =
        id is String && id.isNotEmpty && importedStart(f) != null && info is Map
        ? jsonEncode([
            f.providerId,
            id,
            info['sha256'],
            info['recordedUtc'],
            info['name'],
          ])
        : f.key;
    (groups[key] ??= []).add(f);
  }
  int offset(RemoteFile f) {
    final info = f.metadata['streamImport'];
    return info is Map && info['offsetUs'] is int ? info['offsetUs'] as int : 0;
  }

  for (final parts in groups.values) {
    parts.sort((a, b) => offset(a).compareTo(offset(b)));
  }
  return groups.values.toList();
}
