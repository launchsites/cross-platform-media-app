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

  Future<bool Function()?> markLast(Duration length) async {
    final rec = activeRecordingId == null
        ? null
        : database?.recording(activeRecordingId!);
    if (!recording || rec == null || rec.workspaceId != workspace?.id) {
      throw StateError('Start a recording first.');
    }
    final start = rec.startUtc.microsecondsSinceEpoch;
    final end = start + duration.inMicroseconds;
    if (end <= start) throw StateError('Wait for the first second of video.');
    final key = _marksKey;
    final count = _ownMarks.length;
    await addMoment(Span(math.max(start, end - length.inMicroseconds), end));
    final rows = _ownMarks;
    if (rows.length <= count) return null;
    final id = rows.last.id;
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
    final mark = HighlightMark(
      range.start,
      range.end,
      creatorName,
      title: title.trim(),
    );
    final rows = _ownMarks;
    if (!rows.any((r) => r.id == mark.id)) rows.add(mark);
    database!.writeSetting(_marksKey, rows.map((m) => m.data).toList());
    _updateMoments();
    if (share) await publishMoments(explicit: true);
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
    final marks = _ownMarks.reversed
        .where(
          (m) =>
              m.end > start &&
              m.start <
                  (record.endUtc ?? DateTime.now()).microsecondsSinceEpoch,
        )
        .take(24);
    return marks.isEmpty ? {} : {'studioClips': _batch(marks)};
  }

  Future<void> publishMoments({bool explicit = false}) async {
    final w = workspace;
    if (w == null ||
        database == null ||
        transfers == null ||
        !sharingConfigured(w) ||
        (!explicit && (!w.autoShare || recording))) {
      return;
    }
    final key = _marksKey;
    final marks = _ownMarks;
    if (marks.isEmpty || !_publishingMarks.add(key)) return;
    try {
      final sent = database!.readSetting('sent.$key');
      final cursor = sent is int && sent <= marks.length && sent >= 0
          ? sent
          : 0;
      for (var i = cursor; i < marks.length; i += 48) {
        final end = math.min(marks.length, i + 48);
        final batch = _batch(marks.sublist(math.max(0, i - 8), end));
        final bytes = utf8.encode(jsonEncode(batch));
        final digest = sha256.convert(bytes).toString();
        final id = 'highlights-${w.id}-$digest';
        if (transferDatabase!.get(id) == null) {
          final dir = Directory(p.join(support.path, 'clip-index', digest));
          await dir.create(recursive: true);
          final file = File(p.join(dir.path, 'Highlights.json'));
          await file.writeAsBytes(bytes, flush: true);
          if (workspace?.id != w.id ||
              _marksKey != key ||
              _shuttingDown ||
              (!explicit && !workspace!.autoShare)) {
            return;
          }
          transfers!.enqueueUpload(
            id: id,
            providerId: w.id,
            sourcePath: file.path,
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
        database!.writeSetting('sent.$key', end);
      }
    } finally {
      _publishingMarks.remove(key);
    }
  }
}

class _ViewPart extends Span {
  _ViewPart(super.start, super.end, this.lane, this.name, this.path);
  final String lane, name, path;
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
      final inputs = <_ViewPart>[];
      final foundRecordings = <String>{};
      final foundReplays = <String>{};
      for (final r in library()) {
        if (recordingIds != null && !recordingIds.contains(r.id)) continue;
        final t = r.startUtc.microsecondsSinceEpoch;
        for (final s in database!.segments(r.id)) {
          final part = _ViewPart(
            t + s.startOffsetUs,
            t + s.endOffsetUs,
            r.creatorId ?? 'local:${r.creatorName}',
            r.creatorName,
            s.path,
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
        inputs.add(_ViewPart(t, t + length, 'import:$name', name, path));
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
      final voices = await voicesForMoments(ranges, recordingIds: recordingIds);
      check();
      final lanes = <Map<String, Object>>[];
      for (final lane in inputs.map((p) => p.lane).toSet()) {
        final items = inputs.where((p) => p.lane == lane).toList();
        lanes.add({
          'name': items.first.name,
          'slices': [
            for (final s in timelineSlices(ranges, items))
              {
                'path': s.source == null ? null : items[s.source!].path,
                'offsetUs': s.offset,
                'durationUs': s.length,
              },
          ],
        });
      }
      check();
      if (Platform.isIOS) {
        return (await const MethodChannel(
              'media_workspace/apple',
            ).invokeMethod<String>('renderMoments', {
              'lanes': lanes,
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
