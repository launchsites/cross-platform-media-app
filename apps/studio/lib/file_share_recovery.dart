part of 'workspace_controller.dart';

extension SharedVideoRecovery on WorkspaceController {
  List<Map<String, Object?>> _sharedVideoRows() {
    final raw = database?.readSetting('sharedVideoPreparations');
    if (raw == null) return [];
    if (raw is! List || raw.length > 32) {
      throw const FormatException('Invalid unfinished sharing metadata.');
    }
    return [for (final value in raw) _sharedVideoRow(value)];
  }

  Map<String, Object?> _sharedVideoRow(Object? value) {
    if (value is! Map) {
      throw const FormatException('Invalid unfinished sharing metadata.');
    }
    final row = Map<String, Object?>.from(value);
    if (row['schemaVersion'] != 1 ||
        row['id'] is! String ||
        !RegExp(r'^[a-f0-9-]{36}$').hasMatch(row['id'] as String) ||
        row['workspaceId'] is! String ||
        row['path'] is! String ||
        !p.isAbsolute(row['path'] as String) ||
        (row['path'] as String).contains('\u0000') ||
        row['maximumBytes'] is! int ||
        (row['maximumBytes'] as int) < 65536 ||
        (row['maximumBytes'] as int) > 1800000000 ||
        row['bytes'] is! int ||
        row['modifiedUtc'] is! String ||
        (row['sha256'] != null &&
            (row['sha256'] is! String ||
                !RegExp(
                  r'^[a-f0-9]{64}$',
                ).hasMatch(row['sha256'] as String)))) {
      throw const FormatException('Invalid unfinished sharing metadata.');
    }
    return row;
  }

  void recoverSharedVideoPreparations() {
    try {
      final rows = _sharedVideoRows();
      for (final row in rows) {
        row['state'] = 'interrupted';
      }
      rows.removeWhere(
        (r) => database!.readSetting('sharedVideoQueued.${r['id']}') == true,
      );
      database!.writeSetting('sharedVideoPreparations', rows);
    } catch (_) {
      database!.writeSetting(
        'sharedVideoPreparations.quarantined.${const Uuid().v4()}',
        database!.readSetting('sharedVideoPreparations'),
      );
      database!.writeSetting('sharedVideoPreparations', []);
      notice =
          'Unfinished sharing metadata could not be read. Your original files were preserved; choose them again to share.';
    }
  }

  List<Map<String, Object?>> get recoverableSharedVideos {
    if (database == null || workspace == null) return [];
    return _sharedVideoRows()
        .where((r) => r['workspaceId'] == workspace!.id)
        .map(
          (row) => <String, Object?>{
            ...row,
            'path': resolveLocalMediaPath(row['path'] as String),
          },
        )
        .toList();
  }

  Future<Map<String, Object?>> _prepareSharedVideoPlan(
    String path,
    int maximum, {
    StreamImport? streamImport,
    String? resumeId,
  }) async {
    final rows = _sharedVideoRows();
    final w = workspace!;
    path = _managedSandboxPaths?.forIO(path) ?? path;
    final stat = await File(path).stat();
    final previous = rows.where((r) => r['id'] == resumeId).firstOrNull;
    if (resumeId != null &&
        (previous == null ||
            previous['workspaceId'] != w.id ||
            resolveLocalMediaPath(previous['path'] as String) != path ||
            previous['maximumBytes'] != maximum ||
            previous['storageProviderId'] != w.storageProviderId ||
            previous['storageDestinationId'] != w.storageDestinationId ||
            previous['destinationPath'] != w.destinationPath ||
            previous['bytes'] != stat.size ||
            previous['modifiedUtc'] !=
                stat.modified.toUtc().toIso8601String())) {
      throw StateError(
        'This file or sharing destination changed. Choose the file again; existing footage was preserved.',
      );
    }
    if (previous == null && rows.length >= 32) {
      throw StateError(
        'Finish or dismiss unfinished video sharing before adding another large video.',
      );
    }
    final plan =
        previous ??
        <String, Object?>{
          'schemaVersion': 1,
          'id': const Uuid().v4(),
          'workspaceId': w.id,
          'storageProviderId': w.storageProviderId,
          'storageDestinationId': w.storageDestinationId,
          'destinationPath': w.destinationPath,
          'path': path,
          'maximumBytes': maximum,
          if (streamImport != null) 'streamImport': streamImport.toJson(),
          'bytes': stat.size,
          'modifiedUtc': stat.modified.toUtc().toIso8601String(),
          'createdUtc': DateTime.now().toUtc().toIso8601String(),
          'sha256': null,
          'state': 'preparing',
        };
    if (previous != null &&
        previous['path'] != path &&
        previous['sha256'] == null) {
      throw StateError(
        'Choose this moved video again before sharing. The original and unfinished preparation were kept.',
      );
    }
    plan['state'] = 'preparing';
    if (previous == null) rows.add(plan);
    database!.writeSetting('sharedVideoPreparations', rows);
    final digest = await sha256File(File(path));
    final after = await File(path).stat();
    if (after.size != stat.size ||
        after.modified != stat.modified ||
        (plan['sha256'] != null && plan['sha256'] != digest)) {
      throw StateError(
        'The original video changed while checking it. Choose it again before sharing.',
      );
    }
    plan['sha256'] = digest;
    database!.writeSetting('sharedVideoPreparations', rows);
    return plan;
  }

  void _interruptSharedVideoPreparation() {
    if (database == null) return;
    final rows = _sharedVideoRows();
    for (final row in rows) {
      if (row['state'] == 'preparing') row['state'] = 'interrupted';
    }
    database!.writeSetting('sharedVideoPreparations', rows);
    _notifyOverlays();
  }

  void _sharedVideoQueued(String id) {
    database!.writeSetting('sharedVideoQueued.$id', true);
    final rows = _sharedVideoRows()..removeWhere((r) => r['id'] == id);
    database!.writeSetting('sharedVideoPreparations', rows);
  }

  Future<void> resumeSharedVideo(String id) {
    final row = _sharedVideoRows()
        .where((r) => r['workspaceId'] == workspace?.id && r['id'] == id)
        .firstOrNull;
    if (row == null) {
      throw StateError('This unfinished sharing request is unavailable.');
    }
    final original = row['path'] as String;
    final current = resolveLocalMediaPath(original);
    if (current != original && row['sha256'] == null) {
      return Future.error(
        StateError(
          'Choose this moved video again before sharing. The original and unfinished preparation were kept.',
        ),
      );
    }
    final item = row['streamImport'];
    if (item != null) {
      if (item is! Map ||
          item['name'] is! String ||
          item['source'] is! String ||
          item['recordedUtc'] is! String ||
          item['sha256'] is! String ||
          item['durationSeconds'] is! int ||
          item['schemaVersion'] != 1) {
        throw StateError('Choose the replay again. Its original is safe.');
      }
      return _startFileShare(
        current,
        resumeId: id,
        streamImport: StreamImport(
          current,
          item['name'],
          DateTime.parse(item['recordedUtc']),
          item['sha256'],
          item['source'],
          item['durationSeconds'],
          audioMatched: item['audioMatched'] == true,
        ),
      );
    }
    return _startFileShare(current, resumeId: id);
  }

  Future<void> _validateSharedVideoResume(String id, String path) async {
    final row = _sharedVideoRows()
        .where((row) => row['id'] == id && row['workspaceId'] == workspace?.id)
        .firstOrNull;
    if (row == null ||
        resolveLocalMediaPath(row['path'] as String) != path ||
        row['storageProviderId'] != workspace?.storageProviderId ||
        row['storageDestinationId'] != workspace?.storageDestinationId ||
        row['destinationPath'] != workspace?.destinationPath) {
      throw StateError(
        'This unfinished sharing source or destination changed. Choose it again; original files were kept.',
      );
    }
    final current = _managedSandboxPaths?.forIO(path) ?? path;
    if (row['path'] != current && row['sha256'] == null) {
      throw StateError(
        'Choose this moved video again before sharing. Its content was not previously checked.',
      );
    }
    final file = File(current);
    final before = await file.stat();
    if (before.size != row['bytes'] ||
        before.modified.toUtc().toIso8601String() != row['modifiedUtc']) {
      throw StateError(
        'This unfinished sharing file changed. Choose it again; original files were kept.',
      );
    }
    if (row['sha256'] != null) {
      final actual = await sha256File(file);
      final after = await file.stat();
      if (actual != row['sha256'] ||
          after.size != before.size ||
          after.modified != before.modified) {
        throw StateError(
          'This unfinished sharing file failed its saved hash. Choose it again; original files were kept.',
        );
      }
    }
  }

  void dismissSharedVideo(String id) {
    if (_fileShareWork != null) {
      throw StateError('Finish the current sharing preparation first.');
    }
    final rows = _sharedVideoRows()
      ..removeWhere((r) => r['id'] == id && r['workspaceId'] == workspace?.id);
    database!.writeSetting('sharedVideoPreparations', rows);
    _notifyOverlays(); // No files, local originals or remote messages are removed.
  }
}
