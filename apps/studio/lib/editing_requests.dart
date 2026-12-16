part of 'workspace_controller.dart';

/// Durable user selections above native/FFmpeg child-export checkpoints. This
/// registry changes metadata only; it never creates, moves or removes media.
extension EditingRequestRegistry on WorkspaceController {
  List<Map<String, Object?>> get recoverableEditingRequests {
    final workspaceId = workspace?.id;
    if (workspaceId == null || database == null) return const [];
    final result = _editingRequestRows()
        .where(
          (row) =>
              row['workspaceId'] == workspaceId &&
              row['state'] == 'interrupted',
        )
        .map(_editingRequestSnapshot)
        .toList();
    result.sort(
      (a, b) =>
          (b['createdUtc'] as String).compareTo(a['createdUtc'] as String),
    );
    return List.unmodifiable(result);
  }

  Map<String, Object?> beginEditingRequest(
    Set<String> ids,
    String destination, {
    String? resumeRequestId,
  }) {
    final db = database;
    final workspaceId = workspace?.id;
    if (db == null || workspaceId == null) {
      throw StateError('Open a workspace before preparing an editing export.');
    }
    if (_activeEditingRequestId != null) {
      throw StateError('An editing request is already in progress.');
    }
    final selected = ids.toList()..sort();
    if (selected.isEmpty ||
        selected.length > 1000 ||
        selected.any((id) => !_editingRequestIdentifier(id))) {
      throw ArgumentError('Choose between 1 and 1000 valid recordings.');
    }
    _editingRequestDestination(destination);
    final rows = _editingRequestRows();
    final now = DateTime.now().toUtc().toIso8601String();
    late Map<String, Object?> plan;
    if (resumeRequestId != null) {
      if (!_editingRequestUuid(resumeRequestId)) {
        throw ArgumentError('Choose a saved editing request.');
      }
      final previous = rows
          .where((row) => row['id'] == resumeRequestId)
          .firstOrNull;
      if (previous == null || previous['state'] != 'interrupted') {
        throw StateError(
          'This editing request is unavailable or has already finished.',
        );
      }
      final oldIds = (previous['recordingIds'] as List).cast<String>();
      if (previous['workspaceId'] != workspaceId ||
          previous['destination'] != destination ||
          oldIds.length != selected.length ||
          !List.generate(
            selected.length,
            (index) => oldIds[index] == selected[index],
          ).every((v) => v)) {
        throw StateError(
          'The workspace, recordings or export destination changed. Start a new editing request instead.',
        );
      }
      plan = {...previous, 'state': 'preparing', 'updatedUtc': now};
      rows[rows.indexOf(previous)] = plan;
    } else {
      if (rows.length >= 50) {
        throw StateError(
          'Finish or dismiss an interrupted editing request before adding another. Your saved footage is unchanged.',
        );
      }
      plan = {
        'schemaVersion': 1,
        'id': const Uuid().v4(),
        'workspaceId': workspaceId,
        'recordingIds': selected,
        'destination': destination,
        'createdUtc': now,
        'updatedUtc': now,
        'state': 'preparing',
        'children': <String, String>{},
      };
      rows.add(plan);
    }
    db.writeSetting('editingRequests', rows);
    _activeEditingRequestId = plan['id'] as String;
    _notifyOverlays();
    return _editingRequestSnapshot(plan);
  }

  /// [key] must identify the same child session across retries, rather than a
  /// random UI label. Media checkpoint validation still verifies its input plan.
  String childEditingExportId(String key) {
    if (key.isEmpty ||
        utf8.encode(key).length > 4096 ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(key)) {
      throw ArgumentError('Use a stable child export key.');
    }
    final id = _activeEditingRequestId;
    final rows = _editingRequestRows();
    final plan = rows
        .where(
          (row) =>
              row['id'] == id &&
              row['workspaceId'] == workspace?.id &&
              row['state'] == 'preparing',
        )
        .firstOrNull;
    if (plan == null) {
      throw StateError(
        'Start or resume an editing request before preparing its files.',
      );
    }
    final children = Map<String, String>.from(plan['children'] as Map);
    final saved = children[key];
    if (saved != null) return saved;
    if (children.length >= 100) {
      throw StateError('Choose fewer than 100 separate export sessions.');
    }
    final child = const Uuid().v4();
    children[key] = child;
    plan['children'] = children;
    plan['updatedUtc'] = DateTime.now().toUtc().toIso8601String();
    database!.writeSetting('editingRequests', rows);
    return child;
  }

  void completeEditingRequest(String output) {
    final id = _activeEditingRequestId;
    if (id == null) throw StateError('No editing request is in progress.');
    final rows = _editingRequestRows();
    final plan = rows
        .where(
          (row) =>
              row['id'] == id &&
              row['workspaceId'] == workspace?.id &&
              row['state'] == 'preparing',
        )
        .firstOrNull;
    if (plan == null) {
      throw StateError(
        'The editing request could not be completed. Existing exports have been kept.',
      );
    }
    _editingRequestDestination(output, allowNativeEmpty: false);
    final destination = plan['destination'] as String;
    if (destination.isNotEmpty &&
        !p.equals(destination, output) &&
        !p.isWithin(destination, output)) {
      throw ArgumentError(
        'The completed export must remain in its selected destination.',
      );
    }
    final now = DateTime.now().toUtc().toIso8601String();
    _archiveEditingRequest({
      ...plan,
      'state': 'completed',
      'output': output,
      'completedUtc': now,
      'updatedUtc': now,
    });
    rows.remove(plan);
    database!.writeSetting('editingRequests', rows);
    _activeEditingRequestId = null;
    _notifyOverlays();
  }

  void interruptEditingRequest() {
    final id = _activeEditingRequestId;
    if (id == null || database == null) return;
    final rows = _editingRequestRows();
    final plan = rows.where((row) => row['id'] == id).firstOrNull;
    if (plan != null && plan['state'] == 'preparing') {
      plan['state'] = 'interrupted';
      plan['updatedUtc'] = DateTime.now().toUtc().toIso8601String();
      database!.writeSetting('editingRequests', rows);
    }
    _activeEditingRequestId = null;
    _notifyOverlays();
  }

  /// Startup recovery never touches a native checkpoint or a media file. An
  /// archive written immediately before a crash wins over a stale preparing row.
  void recoverEditingRequests() {
    if (database == null) return;
    final rows = _editingRequestRows();
    var changed = false;
    for (final plan in rows) {
      if (plan['state'] == 'preparing' &&
          plan['id'] != _activeEditingRequestId) {
        plan['state'] = 'interrupted';
        plan['updatedUtc'] = DateTime.now().toUtc().toIso8601String();
        changed = true;
      }
    }
    if (changed) database!.writeSetting('editingRequests', rows);
  }

  Future<String> resumeEditingRequest(String id) async {
    if (!_editingRequestUuid(id)) {
      throw ArgumentError('Choose a saved editing request.');
    }
    final plan = recoverableEditingRequests
        .where((row) => row['id'] == id)
        .firstOrNull;
    if (plan == null) {
      throw StateError(
        'This editing request is unavailable in the current workspace.',
      );
    }
    return prepareSelectionForEditing(
      (plan['recordingIds'] as List).cast<String>().toSet(),
      plan['destination'] as String,
      resumeRequestId: id,
    );
  }

  void dismissEditingRequest(String id) {
    if (!_editingRequestUuid(id)) {
      throw ArgumentError('Choose a saved editing request.');
    }
    if (id == _activeEditingRequestId) {
      throw StateError(
        'Finish or cancel the active export before dismissing its request.',
      );
    }
    final rows = _editingRequestRows();
    final plan = rows
        .where((row) => row['id'] == id && row['workspaceId'] == workspace?.id)
        .firstOrNull;
    if (plan == null) {
      throw StateError(
        'This editing request is unavailable in the current workspace.',
      );
    }
    final now = DateTime.now().toUtc().toIso8601String();
    _archiveEditingRequest({
      ...plan,
      'state': 'cancelled',
      'cancelledUtc': now,
      'updatedUtc': now,
    });
    rows.remove(plan);
    database!.writeSetting('editingRequests', rows);
    _notifyOverlays();
  }

  void _archiveEditingRequest(Map<String, Object?> row) {
    // Write history first. If the process stops before removing the active row,
    // the reader recognizes this durable terminal marker and retires that row.
    database!.writeSetting('editingRequestHistory.${row['id']}', row);
  }

  List<Map<String, Object?>> _editingRequestRows() {
    final db = database;
    if (db == null) return [];
    final raw = db.readSetting('editingRequests');
    if (raw == null) return [];
    final result = <Map<String, Object?>>[];
    var malformed = raw is! List || raw.length > 1000;
    var retired = false;
    if (!malformed) {
      final seen = <String>{};
      for (final value in raw) {
        final row = _parseEditingRequest(value);
        if (row == null || !seen.add(row['id'] as String)) {
          malformed = true;
          continue;
        }
        final archive = _parseEditingRequest(
          db.readSetting('editingRequestHistory.${row['id']}'),
        );
        if (archive != null &&
            _sameEditingRequestIdentity(archive, row) &&
            {'completed', 'cancelled'}.contains(archive['state'])) {
          retired = true;
          continue;
        }
        if ({'completed', 'cancelled'}.contains(row['state'])) {
          _archiveEditingRequest(row);
          retired = true;
          continue;
        }
        if (result.length >= 50) {
          malformed = true;
          continue;
        }
        row['destination'] = resolveLocalMediaPath(
          row['destination'] as String,
        );
        if (row['output'] is String) {
          row['output'] = resolveLocalMediaPath(row['output'] as String);
        }
        result.add(row);
      }
    }
    if (malformed) {
      // Preserve corrupt metadata as metadata. Never interpret its paths as
      // cleanup instructions or let one bad row block other recoverable plans.
      db.writeSetting('editingRequests.quarantined.${const Uuid().v4()}', raw);
      db.writeSetting(
        'editingRequestsRecoveryIssue',
        'Some editing requests could not be restored. Original recordings and existing exports have been kept.',
      );
      notice ??=
          'Some editing requests could not be restored. Original recordings and existing exports have been kept.';
    }
    if (malformed || retired) db.writeSetting('editingRequests', result);
    return result;
  }
}

Map<String, Object?>? _parseEditingRequest(Object? value) {
  if (value is! Map) return null;
  try {
    final row = Map<String, Object?>.from(value);
    if (row['schemaVersion'] != 1 ||
        row['id'] is! String ||
        !_editingRequestUuid(row['id'] as String) ||
        row['workspaceId'] is! String ||
        !_editingRequestIdentifier(row['workspaceId'] as String) ||
        !{
          'preparing',
          'interrupted',
          'completed',
          'cancelled',
        }.contains(row['state'])) {
      return null;
    }
    final ids = row['recordingIds'];
    if (ids is! List ||
        ids.isEmpty ||
        ids.length > 1000 ||
        ids.any((id) => id is! String || !_editingRequestIdentifier(id)) ||
        ids.toSet().length != ids.length) {
      return null;
    }
    row['recordingIds'] = ids.cast<String>().toList()..sort();
    if (row['destination'] is! String) return null;
    _editingRequestDestination(row['destination'] as String);
    for (final key in ['createdUtc', 'updatedUtc']) {
      final raw = row[key];
      if (raw is! String || raw.length > 64) return null;
      final date = DateTime.tryParse(raw);
      if (date == null || !date.isUtc || date.year < 2000 || date.year > 2200) {
        return null;
      }
      row[key] = date.toIso8601String();
    }
    final children = row['children'];
    if (children is! Map || children.length > 100) return null;
    final normalized = <String, String>{};
    for (final entry in children.entries) {
      if (entry.key is! String ||
          (entry.key as String).isEmpty ||
          utf8.encode(entry.key as String).length > 4096 ||
          RegExp(r'[\x00-\x1f\x7f]').hasMatch(entry.key as String) ||
          entry.value is! String ||
          !_editingRequestUuid(entry.value as String)) {
        return null;
      }
      normalized[entry.key as String] = entry.value as String;
    }
    row['children'] = normalized;
    if (normalized.values.toSet().length != normalized.length) return null;
    if (row['state'] == 'completed') {
      if (row['output'] is! String) return null;
      _editingRequestDestination(
        row['output'] as String,
        allowNativeEmpty: false,
      );
      final destination = row['destination'] as String;
      final output = row['output'] as String;
      if (destination.isNotEmpty &&
          !p.equals(destination, output) &&
          !p.isWithin(destination, output)) {
        return null;
      }
    }
    return row;
  } catch (_) {
    return null;
  }
}

bool _editingRequestIdentifier(String value) =>
    value.isNotEmpty &&
    value.length <= 256 &&
    value.trim() == value &&
    !{'.', '..'}.contains(value) &&
    !RegExp(r'[\x00-\x1f\x7f/\\]').hasMatch(value);
bool _editingRequestUuid(String value) => RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
).hasMatch(value);
void _editingRequestDestination(String value, {bool allowNativeEmpty = true}) {
  if (allowNativeEmpty && Platform.isIOS && value.isEmpty) return;
  if (value.isEmpty ||
      value.length > 8192 ||
      RegExp(r'[\x00-\x1f\x7f]').hasMatch(value) ||
      !p.isAbsolute(value) ||
      p.dirname(value) == value ||
      p.split(value).any((part) => part == '.' || part == '..') ||
      RegExp(r'(^|[/\\])\.{1,2}([/\\]|$)').hasMatch(value)) {
    throw ArgumentError(
      'Choose an absolute export folder without parent-directory traversal.',
    );
  }
}

bool _sameEditingRequestIdentity(
  Map<String, Object?> a,
  Map<String, Object?> b,
) =>
    a['id'] == b['id'] &&
    a['workspaceId'] == b['workspaceId'] &&
    a['destination'] == b['destination'] &&
    a['createdUtc'] == b['createdUtc'] &&
    jsonEncode(a['recordingIds']) == jsonEncode(b['recordingIds']);

Map<String, Object?> _editingRequestSnapshot(Map<String, Object?> row) =>
    Map.unmodifiable({
      ...row,
      'recordingIds': List<String>.unmodifiable(
        (row['recordingIds'] as List).cast<String>(),
      ),
      'children': Map<String, String>.unmodifiable(
        Map<String, String>.from(row['children'] as Map),
      ),
    });
