/// Durable application metadata. Media bytes always remain outside SQLite.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'src/manifest_read.dart';
import 'package:studio_core/studio_core.dart';
export 'package:studio_core/studio_core.dart'
    show
        AudioTrackDescription,
        CaptureTiming,
        MediaTimestamp,
        RemoteMediaReference;
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

part 'src/recoverable_database.dart';

void _identifier(String value, String name) {
  if (!RegExp(r'^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$').hasMatch(value)) {
    throw FormatException('Invalid $name.');
  }
}

void _label(String value, String name) {
  if (value.trim().isEmpty || value.length > 512 || value.contains('\u0000')) {
    throw FormatException('Invalid $name.');
  }
}

void _utc(DateTime time) {
  if (!time.isUtc) throw ArgumentError('Recording timestamps must be UTC.');
}

DateTime _metadataTime(Object? value) {
  if (value is! String || value.length > 64)
    throw const FormatException('Invalid UTC timestamp.');
  final match = RegExp(
    r'^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.\d{1,9})?(Z|[+-]\d{2}:\d{2})$',
  ).firstMatch(value);
  if (match == null)
    throw const FormatException('An explicit timestamp timezone is required.');
  final year = int.parse(match[1]!);
  final month = int.parse(match[2]!);
  final day = int.parse(match[3]!);
  if (month < 1 ||
      month > 12 ||
      day < 1 ||
      day > DateTime.utc(year, month + 1, 0).day ||
      int.parse(match[4]!) > 23 ||
      int.parse(match[5]!) > 59 ||
      int.parse(match[6]!) > 59)
    throw const FormatException('Invalid calendar timestamp.');
  final result = DateTime.tryParse(value);
  if (result == null) throw const FormatException('Invalid UTC timestamp.');
  return result.toUtc();
}

final class WorkspaceAppearance {
  WorkspaceAppearance({this.accentArgb = 0xff5865e8, this.icon = 'circle'}) {
    if (accentArgb < 0 ||
        accentArgb > 0xffffffff ||
        !RegExp(r'^[A-Za-z0-9_-]{1,32}$').hasMatch(icon))
      throw const FormatException('Invalid workspace appearance.');
  }
  final int accentArgb;
  final String icon;
  Map<String, Object?> toJson() => {'accentArgb': accentArgb, 'icon': icon};
  factory WorkspaceAppearance.fromJson(Object? value) {
    final map = metadataObject(value);
    return WorkspaceAppearance(
      accentArgb: map['accentArgb'] as int? ?? 0xff5865e8,
      icon: map['icon'] as String? ?? 'circle',
    );
  }
}

final class ParticipantRecord {
  ParticipantRecord({required this.id, required this.displayName}) {
    _uuid(id);
    _label(displayName, 'participant name');
  }
  final String id, displayName;
  Map<String, Object?> toJson() => {'id': id, 'displayName': displayName};
}

final class DeviceRecord {
  DeviceRecord({
    required this.id,
    required this.participantId,
    required this.name,
    required this.platform,
  }) {
    _uuid(id);
    _uuid(participantId);
    _label(name, 'device name');
    if (!{'windows', 'ipados', 'test', 'unknown'}.contains(platform))
      throw const FormatException('Invalid device platform.');
  }
  final String id, participantId, name, platform;
  Map<String, Object?> toJson() => {
    'id': id,
    'participantId': participantId,
    'name': name,
    'platform': platform,
  };
}

final class LocalIdentity {
  const LocalIdentity(this.participant, this.device);
  final ParticipantRecord participant;
  final DeviceRecord device;
  String get participantId => participant.id;
  String get deviceId => device.id;
}

void _uuid(String value) {
  if (!RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
  ).hasMatch(value))
    throw const FormatException('Invalid stable identity UUID.');
}

void _codec(String value) {
  if (!RegExp(r'^[A-Za-z0-9_.-]{1,32}$').hasMatch(value))
    throw const FormatException('Invalid codec.');
}

void _tracks(List<AudioTrackDescription> values) {
  if (values.length > 32 ||
      values.map((v) => v.index).toSet().length != values.length)
    throw const FormatException('Invalid audio track list.');
}

void _references(List<RemoteMediaReference> values) {
  if (values.length > 64)
    throw const FormatException('Too many remote references.');
}

final class WorkspaceRecord {
  WorkspaceRecord({
    required this.id,
    required this.name,
    this.destinationPath,
    this.autoShare = false,
    this.timeZone = 'UTC',
    this.storageProviderId = 'localFolder',
    this.storageDestinationId,
    WorkspaceAppearance? appearance,
    List<String> participantIds = const [],
  }) : appearance = appearance ?? WorkspaceAppearance(),
       participantIds = List.unmodifiable(participantIds) {
    _identifier(id, 'workspace identifier');
    _label(name, 'workspace name');
    if (timeZone.isEmpty ||
        timeZone.length > 128 ||
        timeZone.codeUnits.any((c) => c < 32))
      throw const FormatException('Invalid timezone.');
    if (destinationPath != null &&
        (!p.isAbsolute(destinationPath!) ||
            destinationPath!.contains('\u0000')))
      throw const FormatException(
        'Workspace destination must be an absolute path.',
      );
    if (!RegExp(r'^[a-z][A-Za-z0-9_.-]{0,63}$').hasMatch(storageProviderId) ||
        (storageDestinationId != null &&
            (storageDestinationId!.isEmpty ||
                storageDestinationId!.length > 512 ||
                storageDestinationId!.codeUnits.any(
                  (c) => c < 32 || c == 127,
                ))))
      throw const FormatException('Invalid storage destination reference.');
    if (storageProviderId != 'localFolder' && destinationPath != null)
      throw ArgumentError(
        'Native or remote destinations use an opaque reference, not a local path.',
      );
    if (autoShare &&
        (storageProviderId == 'localFolder'
            ? destinationPath == null
            : storageDestinationId == null))
      throw ArgumentError('Automatic sharing requires a destination.');
    if (participantIds.length > 256 ||
        participantIds.toSet().length != participantIds.length)
      throw const FormatException('Invalid workspace participants.');
    for (final id in participantIds) {
      _uuid(id);
    }
  }
  final String id, name, timeZone, storageProviderId;
  final String? storageDestinationId;
  final String? destinationPath;
  final bool autoShare;
  final WorkspaceAppearance appearance;
  final List<String> participantIds;
  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'destinationPath': destinationPath,
    'autoShare': autoShare,
    'timeZone': timeZone,
    'appearance': appearance.toJson(),
    'participantIds': participantIds,
    'storageProviderId': storageProviderId,
    'storageDestinationId': storageDestinationId,
  };
  WorkspaceRecord copyWith({
    String? name,
    String? destinationPath,
    bool clearDestinationPath = false,
    bool? autoShare,
    String? timeZone,
    String? storageProviderId,
    String? storageDestinationId,
    bool clearStorageDestination = false,
    WorkspaceAppearance? appearance,
    List<String>? participantIds,
  }) => WorkspaceRecord(
    id: id,
    name: name ?? this.name,
    destinationPath: clearDestinationPath
        ? null
        : destinationPath ?? this.destinationPath,
    autoShare: autoShare ?? this.autoShare,
    timeZone: timeZone ?? this.timeZone,
    storageProviderId: storageProviderId ?? this.storageProviderId,
    storageDestinationId: clearStorageDestination
        ? null
        : storageDestinationId ?? this.storageDestinationId,
    appearance: appearance ?? this.appearance,
    participantIds: participantIds ?? this.participantIds,
  );
}

final class RecordingRecord {
  RecordingRecord({
    required this.id,
    required this.workspaceId,
    required this.creatorName,
    required this.sourceName,
    required this.startUtc,
    this.title,
    this.endUtc,
    this.status = 'recording',
    this.width = 1920,
    this.height = 1080,
    this.fps = 60,
    this.creatorId,
    this.deviceId,
    this.videoCodec = 'unknown',
    List<AudioTrackDescription> audioTracks = const [],
    CaptureTiming? timing,
    List<RemoteMediaReference> remoteReferences = const [],
    List<String> tags = const [],
    this.expectedSegmentCount,
    this.captureComplete = false,
  }) : audioTracks = List.unmodifiable(audioTracks),
       timing = timing ?? CaptureTiming(),
       remoteReferences = List.unmodifiable(remoteReferences),
       tags = List.unmodifiable(tags) {
    _identifier(id, 'recording identifier');
    _identifier(workspaceId, 'workspace identifier');
    _label(creatorName, 'creator');
    _label(sourceName, 'source');
    if (title != null) {
      _label(title!, 'recording name');
      if (title!.codeUnits.any((c) => c < 32 || c == 127)) {
        throw const FormatException('Invalid recording name.');
      }
    }
    _utc(startUtc);
    if (creatorId != null) _uuid(creatorId!);
    if (deviceId != null) _uuid(deviceId!);
    _codec(videoCodec);
    _tracks(audioTracks);
    _references(remoteReferences);
    if (endUtc != null) {
      _utc(endUtc!);
      if (endUtc!.isBefore(startUtc))
        throw ArgumentError('Recording ends before its start.');
    }
    if (!{'recording', 'completed', 'interrupted', 'failed'}.contains(status))
      throw ArgumentError('Invalid recording status.');
    if (width < 1 ||
        height < 1 ||
        width > 16384 ||
        height > 16384 ||
        !fps.isFinite ||
        fps <= 0 ||
        fps > 1000)
      throw ArgumentError('Invalid media format.');
    if (tags.length > 32 ||
        tags.toSet().length != tags.length ||
        tags.any(
          (v) => v.isEmpty || v.length > 128 || v.codeUnits.any((c) => c < 32),
        ))
      throw const FormatException('Invalid recording tags.');
    if (expectedSegmentCount != null &&
        (expectedSegmentCount! < 0 || expectedSegmentCount! > 10000))
      throw const FormatException('Invalid expected segment count.');
    if (captureComplete && expectedSegmentCount == null)
      throw const FormatException(
        'Capture completion needs an expected segment count.',
      );
  }
  final String id, workspaceId, creatorName, sourceName, status, videoCodec;
  final String? creatorId, deviceId, title;
  String get displayTitle => title ?? sourceName;
  final DateTime startUtc;
  final DateTime? endUtc;
  final int width, height;
  final double fps;
  final List<AudioTrackDescription> audioTracks;
  final CaptureTiming timing;
  final List<RemoteMediaReference> remoteReferences;
  final List<String> tags;
  final int? expectedSegmentCount;
  final bool captureComplete;
  Map<String, Object?> get mediaMetadata => {
    if (title != null) 'title': title,
    'creatorId': creatorId,
    'deviceId': deviceId,
    'videoCodec': videoCodec,
    'audioTracks': audioTracks.map((v) => v.toJson()).toList(),
    'timing': timing.toJson(),
    'remoteReferences': remoteReferences.map((v) => v.toJson()).toList(),
    'tags': tags,
    'expectedSegmentCount': expectedSegmentCount,
    'captureComplete': captureComplete,
  };
  Map<String, Object?> toJson() => {
    'id': id,
    'workspaceId': workspaceId,
    'creatorName': creatorName,
    'sourceName': sourceName,
    'startUtc': startUtc.toIso8601String(),
    'endUtc': endUtc?.toIso8601String(),
    'status': status,
    'width': width,
    'height': height,
    'fps': fps,
    ...mediaMetadata,
  };
  factory RecordingRecord.fromJson(Object? value) {
    final m = metadataObject(value);
    return RecordingRecord(
      id: m['id'] as String,
      workspaceId: m['workspaceId'] as String,
      creatorName: m['creatorName'] as String,
      sourceName: m['sourceName'] as String,
      title: m['title'] as String?,
      startUtc: _metadataTime(m['startUtc']),
      endUtc: m['endUtc'] == null ? null : _metadataTime(m['endUtc']),
      status: m['status'] as String? ?? 'interrupted',
      width: m['width'] as int,
      height: m['height'] as int,
      fps: (m['fps'] as num).toDouble(),
      creatorId: m['creatorId'] as String?,
      deviceId: m['deviceId'] as String?,
      videoCodec: m['videoCodec'] as String? ?? 'unknown',
      audioTracks: (m['audioTracks'] as List? ?? [])
          .map(AudioTrackDescription.fromJson)
          .toList(),
      timing: m['timing'] == null ? null : CaptureTiming.fromJson(m['timing']),
      remoteReferences: (m['remoteReferences'] as List? ?? [])
          .map(RemoteMediaReference.fromJson)
          .toList(),
      tags: (m['tags'] as List? ?? []).cast<String>(),
      expectedSegmentCount: m['expectedSegmentCount'] as int?,
      captureComplete: m['captureComplete'] as bool? ?? false,
    );
  }
  RecordingRecord copyWith({
    String? title,
    DateTime? startUtc,
    DateTime? endUtc,
    String? status,
    int? width,
    int? height,
    double? fps,
    String? creatorId,
    String? deviceId,
    String? videoCodec,
    List<AudioTrackDescription>? audioTracks,
    CaptureTiming? timing,
    List<RemoteMediaReference>? remoteReferences,
    List<String>? tags,
    int? expectedSegmentCount,
    bool? captureComplete,
  }) => RecordingRecord(
    id: id,
    workspaceId: workspaceId,
    creatorName: creatorName,
    sourceName: sourceName,
    title: title ?? this.title,
    startUtc: startUtc ?? this.startUtc,
    endUtc: endUtc ?? this.endUtc,
    status: status ?? this.status,
    width: width ?? this.width,
    height: height ?? this.height,
    fps: fps ?? this.fps,
    creatorId: creatorId ?? this.creatorId,
    deviceId: deviceId ?? this.deviceId,
    videoCodec: videoCodec ?? this.videoCodec,
    audioTracks: audioTracks ?? this.audioTracks,
    timing: timing ?? this.timing,
    remoteReferences: remoteReferences ?? this.remoteReferences,
    tags: tags ?? this.tags,
    expectedSegmentCount: expectedSegmentCount ?? this.expectedSegmentCount,
    captureComplete: captureComplete ?? this.captureComplete,
  );
}

final class SegmentRecord {
  SegmentRecord({
    required this.id,
    required this.recordingId,
    required this.sequence,
    required this.path,
    required this.startOffsetUs,
    required this.endOffsetUs,
    required this.sizeBytes,
    required this.sha256,
    this.sourceStart,
    this.sourceEnd,
    this.videoCodec = 'unknown',
    List<AudioTrackDescription> audioTracks = const [],
    List<RemoteMediaReference> remoteReferences = const [],
  }) : audioTracks = List.unmodifiable(audioTracks),
       remoteReferences = List.unmodifiable(remoteReferences) {
    _identifier(id, 'segment identifier');
    _identifier(recordingId, 'recording identifier');
    _codec(videoCodec);
    _tracks(audioTracks);
    _references(remoteReferences);
    if (sequence < 0 ||
        sequence >= 10000 ||
        startOffsetUs < 0 ||
        endOffsetUs <= startOffsetUs ||
        endOffsetUs > 315576000000000 ||
        sizeBytes <= 0 ||
        sizeBytes > 0x7fffffffffffffff)
      throw ArgumentError('Invalid segment timing or size.');
    if (!p.isAbsolute(path) ||
        path.contains('\u0000') ||
        p.extension(path).toLowerCase() != '.mp4')
      throw const FormatException(
        'A segment must be a final absolute MP4 path.',
      );
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(sha256))
      throw const FormatException('Invalid SHA256 digest.');
    if (sourceStart != null &&
        sourceEnd != null &&
        sourceStart!.timescale == sourceEnd!.timescale &&
        sourceEnd!.value <= sourceStart!.value)
      throw const FormatException('Invalid source sample range.');
  }
  final String id, recordingId, path, sha256, videoCodec;
  final int sequence, startOffsetUs, endOffsetUs, sizeBytes;
  final MediaTimestamp? sourceStart, sourceEnd;
  final List<AudioTrackDescription> audioTracks;
  final List<RemoteMediaReference> remoteReferences;
  Map<String, Object?> get mediaMetadata => {
    'videoCodec': videoCodec,
    'audioTracks': audioTracks.map((v) => v.toJson()).toList(),
    'sourceStart': sourceStart?.toJson(),
    'sourceEnd': sourceEnd?.toJson(),
    'remoteReferences': remoteReferences.map((v) => v.toJson()).toList(),
  };
  Map<String, Object?> toJson({bool basenameOnly = false}) => {
    'id': id,
    'recordingId': recordingId,
    'sequence': sequence,
    'path': basenameOnly ? p.basename(path) : path,
    'startOffsetUs': startOffsetUs,
    'endOffsetUs': endOffsetUs,
    'sizeBytes': sizeBytes,
    'sha256': sha256,
    ...mediaMetadata,
  };
  factory SegmentRecord.fromJson(Object? value, {required String localPath}) {
    final m = metadataObject(value);
    return SegmentRecord(
      id: m['id'] as String,
      recordingId: m['recordingId'] as String,
      sequence: m['sequence'] as int,
      path: localPath,
      startOffsetUs: m['startOffsetUs'] as int,
      endOffsetUs: m['endOffsetUs'] as int,
      sizeBytes: m['sizeBytes'] as int,
      sha256: m['sha256'] as String,
      videoCodec: m['videoCodec'] as String? ?? 'unknown',
      sourceStart: m['sourceStart'] == null
          ? null
          : MediaTimestamp.fromJson(m['sourceStart']),
      sourceEnd: m['sourceEnd'] == null
          ? null
          : MediaTimestamp.fromJson(m['sourceEnd']),
      audioTracks: (m['audioTracks'] as List? ?? [])
          .map(AudioTrackDescription.fromJson)
          .toList(),
      remoteReferences: (m['remoteReferences'] as List? ?? [])
          .map(RemoteMediaReference.fromJson)
          .toList(),
    );
  }
}

final class ManifestRecoveryIssue {
  const ManifestRecoveryIssue(this.path, this.message);
  final String path, message;
}

final class ManifestRecoveryReport {
  const ManifestRecoveryReport({
    required this.recoveredRecordings,
    required this.issues,
    required this.truncated,
  });
  final List<String> recoveredRecordings;
  final List<ManifestRecoveryIssue> issues;
  final bool truncated;
}

final class StudioDatabase {
  StudioDatabase._(this._db);
  String Function(String)? _localPathResolver;

  /// Configure before reading local media. No stored or remote fields are rewritten.
  void useLocalPathResolver(String Function(String) resolver) {
    if (_localPathResolver != null)
      throw StateError('Local path resolver already configured.');
    _localPathResolver = resolver;
  }

  factory StudioDatabase.open(String path) {
    final db = sqlite3.open(path);
    try {
      // Future schemas must be rejected before any journal/header mutation.
      final version =
          db.select('PRAGMA user_version').first.values.first as int;
      if (version > 3)
        throw StateError('This database requires a newer application.');
      db.execute('PRAGMA foreign_keys = ON');
      db.execute('PRAGMA journal_mode = WAL');
      db.execute('PRAGMA synchronous = FULL');
      db.execute('PRAGMA busy_timeout = 5000');
      db.execute('BEGIN IMMEDIATE');
      try {
        if (version < 1) {
          db.execute(
            '''CREATE TABLE workspaces (
            id TEXT PRIMARY KEY, name TEXT NOT NULL, destination_path TEXT,
            auto_share INTEGER NOT NULL DEFAULT 0 CHECK(auto_share IN(0,1)),
            time_zone TEXT NOT NULL DEFAULT 'UTC', CHECK(auto_share = 0 OR destination_path IS NOT NULL))''',
          );
          db.execute(
            '''CREATE TABLE settings (key TEXT PRIMARY KEY, value_json TEXT NOT NULL)''',
          );
          db.execute('''CREATE TABLE recordings (
            id TEXT PRIMARY KEY, workspace_id TEXT NOT NULL REFERENCES workspaces(id),
            creator_name TEXT NOT NULL, source_name TEXT NOT NULL, start_utc TEXT NOT NULL,
            end_utc TEXT, status TEXT NOT NULL CHECK(status IN('recording','completed','interrupted','failed')),
            width INTEGER NOT NULL CHECK(width > 0), height INTEGER NOT NULL CHECK(height > 0),
            fps REAL NOT NULL CHECK(fps > 0))''');
          db.execute(
            '''CREATE TABLE segments (
            id TEXT PRIMARY KEY, recording_id TEXT NOT NULL REFERENCES recordings(id),
            sequence INTEGER NOT NULL CHECK(sequence >= 0), path TEXT NOT NULL UNIQUE,
            start_offset_us INTEGER NOT NULL CHECK(start_offset_us >= 0),
            end_offset_us INTEGER NOT NULL, size_bytes INTEGER NOT NULL CHECK(size_bytes > 0),
            sha256 TEXT NOT NULL, UNIQUE(recording_id,sequence), CHECK(end_offset_us > start_offset_us))''',
          );
        }
        if (version < 2) {
          db.execute(
            'CREATE INDEX recordings_workspace_start ON recordings(workspace_id,start_utc)',
          );
          db.execute('''CREATE TABLE export_history (
            id TEXT PRIMARY KEY, created_utc TEXT NOT NULL, destination_path TEXT NOT NULL,
            manifest_json TEXT NOT NULL)''');
        }
        if (version < 3) {
          db.execute(
            "ALTER TABLE workspaces ADD COLUMN appearance_json TEXT NOT NULL DEFAULT '{}'",
          );
          db.execute(
            "ALTER TABLE recordings ADD COLUMN media_json TEXT NOT NULL DEFAULT '{}'",
          );
          db.execute(
            "ALTER TABLE segments ADD COLUMN media_json TEXT NOT NULL DEFAULT '{}'",
          );
          db.execute(
            'CREATE TABLE participants(id TEXT PRIMARY KEY,display_name TEXT NOT NULL)',
          );
          db.execute(
            'CREATE TABLE devices(id TEXT PRIMARY KEY,participant_id TEXT NOT NULL REFERENCES participants(id),name TEXT NOT NULL,platform TEXT NOT NULL)',
          );
          db.execute(
            'CREATE TABLE workspace_participants(workspace_id TEXT NOT NULL REFERENCES workspaces(id),participant_id TEXT NOT NULL REFERENCES participants(id),PRIMARY KEY(workspace_id,participant_id))',
          );
        }
        if (version < 3) {
          db.execute(
            'CREATE TABLE workspace_providers(workspace_id TEXT PRIMARY KEY REFERENCES workspaces(id),provider_id TEXT NOT NULL,destination_id TEXT,auto_share INTEGER NOT NULL CHECK(auto_share IN(0,1)))',
          );
        }
        db.execute('PRAGMA user_version = 3');
        db.execute('COMMIT');
      } catch (_) {
        db.execute('ROLLBACK');
        rethrow;
      }
      return StudioDatabase._(db);
    } catch (_) {
      db.close();
      rethrow;
    }
  }
  final Database _db;
  bool _closed = false;
  int get schemaVersion =>
      _db.select('PRAGMA user_version').first.values.first as int;
  void close() {
    if (!_closed) {
      _db.close();
      _closed = true;
    }
  }

  List<WorkspaceRecord> get workspaces => _db
      .select('SELECT * FROM workspaces ORDER BY name COLLATE NOCASE,id')
      .map(_workspace)
      .toList(growable: false);
  WorkspaceRecord _workspace(Row r) {
    final links = _db.select(
      'SELECT * FROM workspace_providers WHERE workspace_id=?',
      [r['id']],
    );
    final link = links.isEmpty ? null : links.first;
    return WorkspaceRecord(
      id: r['id'] as String,
      name: r['name'] as String,
      destinationPath: r['destination_path'] as String?,
      autoShare: link == null ? r['auto_share'] == 1 : link['auto_share'] == 1,
      storageProviderId: link?['provider_id'] as String? ?? 'localFolder',
      storageDestinationId: link?['destination_id'] as String?,
      timeZone: r['time_zone'] as String,
      appearance: WorkspaceAppearance.fromJson(
        jsonDecode(r['appearance_json'] as String),
      ),
      participantIds: _db
          .select(
            'SELECT participant_id FROM workspace_participants WHERE workspace_id=? ORDER BY participant_id',
            [r['id']],
          )
          .map((v) => v['participant_id'] as String)
          .toList(),
    );
  }

  void saveWorkspace(WorkspaceRecord value) =>
      _transaction(() => _saveWorkspace(value));
  void _saveWorkspace(WorkspaceRecord value) {
    _db.execute(
      '''INSERT INTO workspaces(id,name,destination_path,auto_share,time_zone,appearance_json)
      VALUES(?,?,?,?,?,?) ON CONFLICT(id) DO UPDATE SET name=excluded.name,destination_path=excluded.destination_path,
      auto_share=excluded.auto_share,time_zone=excluded.time_zone,appearance_json=excluded.appearance_json''',
      [
        value.id,
        value.name,
        value.destinationPath,
        value.storageProviderId == 'localFolder' && value.autoShare ? 1 : 0,
        value.timeZone,
        jsonEncode(value.appearance.toJson()),
      ],
    );
    _db.execute(
      'INSERT INTO workspace_providers(workspace_id,provider_id,destination_id,auto_share) VALUES(?,?,?,?) ON CONFLICT(workspace_id) DO UPDATE SET provider_id=excluded.provider_id,destination_id=excluded.destination_id,auto_share=excluded.auto_share',
      [
        value.id,
        value.storageProviderId,
        value.storageDestinationId,
        value.autoShare ? 1 : 0,
      ],
    );
    _db.execute('DELETE FROM workspace_participants WHERE workspace_id=?', [
      value.id,
    ]);
    for (final id in value.participantIds) {
      _db.execute(
        'INSERT INTO workspace_participants(workspace_id,participant_id) VALUES(?,?)',
        [value.id, id],
      );
    }
  }

  List<ParticipantRecord> get participants => _db
      .select('SELECT * FROM participants ORDER BY id')
      .map(
        (r) => ParticipantRecord(
          id: r['id'] as String,
          displayName: r['display_name'] as String,
        ),
      )
      .toList();
  List<DeviceRecord> get devices => _db
      .select('SELECT * FROM devices ORDER BY id')
      .map(
        (r) => DeviceRecord(
          id: r['id'] as String,
          participantId: r['participant_id'] as String,
          name: r['name'] as String,
          platform: r['platform'] as String,
        ),
      )
      .toList();
  void saveParticipant(ParticipantRecord value) => _db.execute(
    'INSERT INTO participants(id,display_name) VALUES(?,?) ON CONFLICT(id) DO UPDATE SET display_name=excluded.display_name',
    [value.id, value.displayName],
  );
  void saveDevice(DeviceRecord value) {
    final existing = _db.select(
      'SELECT participant_id FROM devices WHERE id=?',
      [value.id],
    );
    if (existing.isNotEmpty &&
        existing.first['participant_id'] != value.participantId)
      throw StateError('A device already belongs to another participant.');
    _db.execute(
      'INSERT INTO devices(id,participant_id,name,platform) VALUES(?,?,?,?) ON CONFLICT(id) DO UPDATE SET name=excluded.name,platform=excluded.platform',
      [value.id, value.participantId, value.name, value.platform],
    );
  }

  LocalIdentity ensureLocalIdentity({
    required String displayName,
    String deviceName = 'Recording device',
    String platform = 'unknown',
  }) {
    late LocalIdentity identity;
    _transaction(() {
      final saved = readSetting('identity.local');
      final map = saved == null ? null : metadataObject(saved);
      final participant = ParticipantRecord(
        id: map?['participantId'] as String? ?? _newUuid(),
        displayName: displayName,
      );
      final device = DeviceRecord(
        id: map?['deviceId'] as String? ?? _newUuid(),
        participantId: participant.id,
        name: deviceName,
        platform: platform,
      );
      saveParticipant(participant);
      saveDevice(device);
      writeSetting('identity.local', {
        'participantId': participant.id,
        'deviceId': device.id,
      });
      identity = LocalIdentity(participant, device);
    });
    return identity;
  }

  static String _newUuid() {
    final random = Random.secure();
    final b = List<int>.generate(16, (_) => random.nextInt(256));
    b[6] = (b[6] & 15) | 64;
    b[8] = (b[8] & 63) | 128;
    final h = b.map((v) => v.toRadixString(16).padLeft(2, '0')).join();
    return '${h.substring(0, 8)}-${h.substring(8, 12)}-${h.substring(12, 16)}-${h.substring(16, 20)}-${h.substring(20)}';
  }

  Object? readSetting(String key) {
    final rows = _db.select('SELECT value_json FROM settings WHERE key=?', [
      key,
    ]);
    return rows.isEmpty ? null : jsonDecode(rows.first['value_json'] as String);
  }

  void writeSetting(String key, Object? value) {
    _identifier(key, 'setting key');
    _db.execute(
      'INSERT INTO settings(key,value_json) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value_json=excluded.value_json',
      [key, jsonEncode(value)],
    );
  }

  void beginRecording(RecordingRecord value, {DateTime? defaultTitleDate}) {
    if (value.status != 'recording' || value.endUtc != null)
      throw ArgumentError('New recording must be active.');
    if (defaultTitleDate == null || value.title != null) {
      _insertActiveRecording(value);
      return;
    }
    const weekdays = [
      'Monday',
      'Tuesday',
      'Wednesday',
      'Thursday',
      'Friday',
      'Saturday',
      'Sunday',
    ];
    final date =
        '${defaultTitleDate.year}-${defaultTitleDate.month}-${defaultTitleDate.day}';
    final key =
        'recordingDay.${sha256.convert(utf8.encode('${value.workspaceId}/$date'))}';
    _transaction(() {
      final number = (readSetting(key) as int? ?? 0) + 1;
      final day = weekdays[defaultTitleDate.weekday - 1];
      _insertActiveRecording(value.copyWith(title: '$day recording $number'));
      writeSetting(key, number);
    });
  }

  void _insertActiveRecording(RecordingRecord value) {
    _db.execute(
      '''INSERT INTO recordings(id,workspace_id,creator_name,source_name,start_utc,end_utc,status,width,height,fps,media_json)
      VALUES(?,?,?,?,?,?,?,?,?,?,?)''',
      [
        value.id,
        value.workspaceId,
        value.creatorName,
        value.sourceName,
        value.startUtc.toIso8601String(),
        null,
        value.status,
        value.width,
        value.height,
        value.fps,
        jsonEncode(value.mediaMetadata),
      ],
    );
  }

  RecordingRecord _recording(Row r) => RecordingRecord.fromJson({
    'id': r['id'],
    'workspaceId': r['workspace_id'],
    'creatorName': r['creator_name'],
    'sourceName': r['source_name'],
    'startUtc': r['start_utc'],
    'endUtc': r['end_utc'],
    'status': r['status'],
    'width': r['width'],
    'height': r['height'],
    'fps': r['fps'],
    ...metadataObject(jsonDecode(r['media_json'] as String)),
  });
  RecordingRecord? recording(String id) {
    final rows = _db.select('SELECT * FROM recordings WHERE id=?', [id]);
    return rows.isEmpty ? null : _recording(rows.first);
  }

  void renameRecording(String id, String name) {
    _transaction(() {
      final item = recording(id);
      if (item == null) throw StateError('Recording not found.');
      final updated = item.copyWith(title: name.trim());
      _db.execute('UPDATE recordings SET media_json=? WHERE id=?', [
        jsonEncode(updated.mediaMetadata),
        id,
      ]);
    });
  }

  List<RecordingRecord> recordings({
    String? workspaceId,
    String? query,
    String? creator,
  }) {
    final clauses = <String>[];
    final args = <Object?>[];
    if (workspaceId != null) {
      clauses.add('workspace_id=?');
      args.add(workspaceId);
    }
    if (creator != null) {
      clauses.add('creator_name=?');
      args.add(creator);
    }
    if (query != null && query.trim().isNotEmpty) {
      clauses.add(
        "(instr(lower(source_name),lower(?))>0 OR instr(lower(creator_name),lower(?))>0 OR instr(lower(json_extract(media_json,'\$.title')),lower(?))>0)",
      );
      args.addAll([query, query, query]);
    }
    return _db
        .select(
          'SELECT * FROM recordings${clauses.isEmpty ? '' : ' WHERE ${clauses.join(' AND ')}'} ORDER BY start_utc DESC,id',
          args,
        )
        .map(_recording)
        .toList(growable: false);
  }

  /// Replace the pending UI request timestamp with the first media sample's
  /// actual wall-clock anchor. A native pipeline event must provide this value.
  /// Published segments freeze the anchor to prevent shifting existing media.
  void updateCaptureStart(
    String id, {
    required DateTime startUtc,
    int? width,
    int? height,
    double? fps,
  }) {
    _utc(startUtc);
    _transaction(() {
      final item = recording(id);
      if (item == null) throw StateError('Recording not found.');
      if (item.status != 'recording' || segments(id).isNotEmpty) {
        throw StateError('Capture start is fixed after media publication.');
      }
      final updated = item.copyWith(
        startUtc: startUtc,
        width: width,
        height: height,
        fps: fps,
      );
      _db.execute(
        'UPDATE recordings SET start_utc=?,width=?,height=?,fps=? WHERE id=?',
        [
          updated.startUtc.toIso8601String(),
          updated.width,
          updated.height,
          updated.fps,
          id,
        ],
      );
    });
  }

  void finishRecording(
    String id, {
    required DateTime endUtc,
    String status = 'completed',
  }) {
    _utc(endUtc);
    if (!{'completed', 'interrupted', 'failed'}.contains(status))
      throw ArgumentError('Invalid final recording state.');
    _transaction(() {
      final item = recording(id);
      if (item == null) throw StateError('Recording not found.');
      if (endUtc.isBefore(item.startUtc))
        throw ArgumentError('Recording ends before its start.');
      if (status == 'completed' && segments(id).isEmpty)
        throw StateError('No validated recording segment was saved.');
      if (item.status != 'recording') {
        if (item.status == status && item.endUtc == endUtc) return;
        throw StateError('Recording is already finalised.');
      }
      _db.execute('UPDATE recordings SET end_utc=?,status=? WHERE id=?', [
        endUtc.toIso8601String(),
        status,
        id,
      ]);
    });
  }

  /// Reconcile late-finalised or downloaded media without reopening a finished
  /// capture. Active captures remain active unless the caller explicitly knows
  /// capture has ended (for example a completed remote recording download).
  /// Legacy end time can extend but never shrink. Once the final count and all
  /// validated parts agree, actual media offsets supersede provisional UI time.
  /// Historical failure is retained in a
  /// separate diagnostic setting when usable media is subsequently recovered.
  void reconcileFinalizedMedia(String id, {bool captureEnded = false}) {
    _transaction(() {
      final item = recording(id);
      if (item == null) throw StateError('Recording not found.');
      if (item.status == 'recording' && !captureEnded) return;
      final ready = segments(id);
      if (ready.isEmpty)
        throw StateError('No validated recording segment was saved.');
      final maximumOffset = ready
          .map((s) => s.endOffsetUs)
          .reduce((a, b) => a > b ? a : b);
      final mediaEnd = item.startUtc.add(Duration(microseconds: maximumOffset));
      final previousEnd = item.endUtc;
      final authoritativeComplete =
          item.captureComplete && _mediaComplete(item, ready);
      final reconciledEnd = authoritativeComplete
          ? mediaEnd
          : previousEnd != null && previousEnd.isAfter(mediaEnd)
          ? previousEnd
          : mediaEnd;
      // A declared final count may arrive before the middle export.
      // Don't log a successful recovery while the gap is still open.
      if ((!item.captureComplete || authoritativeComplete) &&
          (item.status == 'failed' || item.status == 'interrupted')) {
        final key = _incidentKey(id);
        if (readSetting(key) == null) {
          writeSetting(key, {
            'recordingId': id,
            'previousStatus': item.status,
            'recoveredUtc': DateTime.now().toUtc().toIso8601String(),
            'message':
                'Validated footage was recovered after an incomplete recording. Review it before editing.',
          });
        }
      }
      _db.execute('UPDATE recordings SET status=?,end_utc=? WHERE id=?', [
        item.captureComplete && !_mediaComplete(item, ready)
            ? 'interrupted'
            : 'completed',
        reconciledEnd.toIso8601String(),
        id,
      ]);
    });
  }

  String _incidentKey(String id) =>
      'incident.${sha256.convert(utf8.encode(id))}';
  Object? recordingIncident(String id) => readSetting(_incidentKey(id));

  /// Marks stale active metadata interrupted, preserving all validated media.
  /// Query native state first: omit the exception only when capture is idle, or
  /// supply its confirmed active recording ID. Unknown/non-active exceptions
  /// fail atomically rather than changing unrelated workspace state.
  int recoverInterruptedRecordings({String? exceptRecordingId}) {
    if (exceptRecordingId != null)
      _identifier(exceptRecordingId, 'active recording identifier');
    var changed = 0;
    _transaction(() {
      if (exceptRecordingId != null) {
        final active = recording(exceptRecordingId);
        if (active == null || active.status != 'recording')
          throw StateError(
            'The active recording has no matching active metadata. Recording recovery was not changed.',
          );
      }
      _db.execute(
        exceptRecordingId == null
            ? "UPDATE recordings SET status='interrupted' WHERE status='recording'"
            : "UPDATE recordings SET status='interrupted' WHERE status='recording' AND id<>?",
        exceptRecordingId == null ? const [] : [exceptRecordingId],
      );
      changed = _db.updatedRows;
    });
    return changed;
  }

  /// Reassociate a surviving native capture after rebuilding a saved prefix.
  /// Only call when RecordingRecoveryEngine.currentRecordingId confirms this ID
  /// and a fresh native snapshot says recording is active. No IDs are inferred.
  /// A final expected count, authoritative completion, failure, or unknown ID
  /// must never be reopened as an active recording.
  RecordingRecord resumeConfirmedRecording(String id) {
    _identifier(id, 'confirmed active recording identifier');
    late RecordingRecord resumed;
    _transaction(() {
      final item = recording(id);
      if (item == null ||
          !{'recording', 'interrupted', 'completed'}.contains(item.status) ||
          item.captureComplete ||
          item.expectedSegmentCount != null) {
        throw StateError(
          'This recording cannot be resumed from the confirmed native capture. Existing metadata was preserved.',
        );
      }
      _db.execute(
        "UPDATE recordings SET status='recording',end_utc=NULL WHERE id=?",
        [id],
      );
      resumed = recording(id)!;
    });
    return resumed;
  }

  SegmentRecord _segment(Row r) => SegmentRecord.fromJson(
    {
      'id': r['id'],
      'recordingId': r['recording_id'],
      'sequence': r['sequence'],
      'startOffsetUs': r['start_offset_us'],
      'endOffsetUs': r['end_offset_us'],
      'sizeBytes': r['size_bytes'],
      'sha256': r['sha256'],
      ...metadataObject(jsonDecode(r['media_json'] as String)),
    },
    localPath:
        _localPathResolver?.call(r['path'] as String) ?? r['path'] as String,
  );
  List<SegmentRecord> segments(String recordingId) => _db
      .select('SELECT * FROM segments WHERE recording_id=? ORDER BY sequence', [
        recordingId,
      ])
      .map(_segment)
      .toList(growable: false);

  /// Media engine must additionally validate decodability and finalisation.
  /// This boundary verifies bytes and identity before making a segment shareable.
  Future<void> addReadySegment(SegmentRecord value) async {
    final file = File(value.path);
    if (FileSystemEntity.typeSync(value.path, followLinks: false) !=
        FileSystemEntityType.file)
      throw StateError('A final segment must be an ordinary file.');
    final before = await file.stat();
    if (before.type != FileSystemEntityType.file ||
        before.size != value.sizeBytes)
      throw StateError('Segment is missing or has changed.');
    final digest = before.size >= 2 * 1024 * 1024
        ? await _largeDigest(file.path)
        : await sha256.bind(file.openRead()).first;
    final after = await file.stat();
    if (after.size != before.size ||
        after.modified != before.modified ||
        digest.toString() != value.sha256)
      throw StateError('Segment integrity validation failed.');
    _transaction(() => _insertSegment(value));
  }

  void _insertSegment(SegmentRecord value) {
    final record = recording(value.recordingId);
    if (record != null &&
        record.captureComplete &&
        value.sequence >= record.expectedSegmentCount!)
      throw StateError('Segment exceeds the declared final count.');
    final existing = _db.select('SELECT * FROM segments WHERE id=?', [
      value.id,
    ]);
    if (existing.isNotEmpty) {
      final previous = _segment(existing.first);
      final oldIdentity = previous.toJson()..remove('remoteReferences');
      final newIdentity = value.toJson()..remove('remoteReferences');
      // Native recovery and manifest import can report different spellings
      // of one sandbox file (e.g. /var and /private/var on iPadOS).
      // Never equate separate copies, even if their payload hashes match.
      if (_localPathResolver != null && previous.path != value.path) {
        final oldFile = File(previous.path);
        final newFile = File(value.path);
        try {
          if (FileSystemEntity.typeSync(oldFile.path, followLinks: false) ==
                  FileSystemEntityType.file &&
              FileSystemEntity.typeSync(newFile.path, followLinks: false) ==
                  FileSystemEntityType.file &&
              oldFile.resolveSymbolicLinksSync() ==
                  newFile.resolveSymbolicLinksSync()) {
            newIdentity['path'] = oldIdentity['path'];
          }
        } on FileSystemException {
          // Keep distinct identities when the current paths cannot be verified.
        }
      }
      if (jsonEncode(oldIdentity) == jsonEncode(newIdentity)) {
        final references = <String, RemoteMediaReference>{};
        for (final item in [
          ...previous.remoteReferences,
          ...value.remoteReferences,
        ]) {
          final key = '${item.providerId}\u0000${item.key}';
          final old = references[key];
          references[key] = RemoteMediaReference(
            providerId: item.providerId,
            key: item.key,
            providerConfirmed:
                item.providerConfirmed || (old?.providerConfirmed ?? false),
            integrityVerified:
                item.integrityVerified || (old?.integrityVerified ?? false),
          );
        }
        if (references.length > 64)
          throw const FormatException('Too many remote references.');
        _db.execute('UPDATE segments SET media_json=? WHERE id=?', [
          jsonEncode({
            ...previous.mediaMetadata,
            'remoteReferences': references.values
                .map((v) => v.toJson())
                .toList(),
          }),
          value.id,
        ]);
        return;
      }
      throw StateError('Segment identity conflicts with existing footage.');
    }
    final previous = segments(value.recordingId);
    if (previous.any(
      (s) =>
          s.sequence == value.sequence ||
          (s.startOffsetUs < value.endOffsetUs &&
              value.startOffsetUs < s.endOffsetUs),
    ))
      throw StateError(
        'Segment overlaps existing footage or duplicates its sequence.',
      );
    _db.execute(
      '''INSERT INTO segments(id,recording_id,sequence,path,start_offset_us,end_offset_us,size_bytes,sha256,media_json)
        VALUES(?,?,?,?,?,?,?,?,?)''',
      [
        value.id,
        value.recordingId,
        value.sequence,
        value.path,
        value.startOffsetUs,
        value.endOffsetUs,
        value.sizeBytes,
        value.sha256,
        jsonEncode(value.mediaMetadata),
      ],
    );
  }

  /// Reattach verified, newly downloaded bytes to an existing segment whose
  /// previous local file is missing, or verified corrupt when the caller opts
  /// into repair. Changes metadata only; never moves, deletes, or overwrites
  /// either file. Existing integrity-valid local copies must be reused.
  Future<void> restoreSegmentFile(
    String segmentId,
    String newPath, {
    bool replaceInvalidExisting = false,
  }) async {
    final rows = _db.select('SELECT * FROM segments WHERE id=?', [segmentId]);
    if (rows.isEmpty) throw StateError('Segment not found.');
    final previous = _segment(rows.first);
    final restored = SegmentRecord(
      id: previous.id,
      recordingId: previous.recordingId,
      sequence: previous.sequence,
      path: newPath,
      startOffsetUs: previous.startOffsetUs,
      endOffsetUs: previous.endOffsetUs,
      sizeBytes: previous.sizeBytes,
      sha256: previous.sha256,
      sourceStart: previous.sourceStart,
      sourceEnd: previous.sourceEnd,
      videoCodec: previous.videoCodec,
      audioTracks: previous.audioTracks,
      remoteReferences: previous.remoteReferences,
    );
    if (p.equals(p.normalize(previous.path), p.normalize(newPath)))
      throw StateError('Choose a separate restored file.');
    FileStat? invalidOriginal;
    final originalKind = FileSystemEntity.typeSync(
      previous.path,
      followLinks: false,
    );
    if (originalKind != FileSystemEntityType.notFound) {
      if (!replaceInvalidExisting ||
          originalKind != FileSystemEntityType.file) {
        throw StateError(
          'The previous local copy still exists. Its metadata was preserved.',
        );
      }
      final old = File(previous.path);
      final beforeOld = await old.stat();
      final oldValid =
          beforeOld.size == previous.sizeBytes &&
          (await sha256.bind(old.openRead()).first).toString() ==
              previous.sha256;
      final afterOld = await old.stat();
      if (FileSystemEntity.typeSync(previous.path, followLinks: false) !=
              FileSystemEntityType.file ||
          beforeOld.size != afterOld.size ||
          beforeOld.modified != afterOld.modified ||
          beforeOld.changed != afterOld.changed) {
        throw StateError('The previous local copy changed during recovery.');
      }
      if (oldValid)
        throw StateError(
          'The existing local copy is valid and should be reused.',
        );
      invalidOriginal = afterOld;
    }
    if (FileSystemEntity.typeSync(restored.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw StateError('Restored footage must be an ordinary local file.');
    }
    final file = File(restored.path);
    final before = await file.stat();
    if (before.size != restored.sizeBytes ||
        (await sha256.bind(file.openRead()).first).toString() !=
            restored.sha256) {
      throw StateError('Restored footage failed integrity validation.');
    }
    final after = await file.stat();
    if (after.size != before.size ||
        after.modified != before.modified ||
        FileSystemEntity.typeSync(restored.path, followLinks: false) !=
            FileSystemEntityType.file) {
      throw StateError('Restored footage changed during validation.');
    }
    _transaction(() {
      final latest = _db.select('SELECT * FROM segments WHERE id=?', [
        segmentId,
      ]);
      if (latest.isEmpty ||
          jsonEncode(_segment(latest.first).toJson()) !=
              jsonEncode(previous.toJson())) {
        throw StateError('Segment metadata changed during recovery.');
      }
      final originalKind = FileSystemEntity.typeSync(
        previous.path,
        followLinks: false,
      );
      if (invalidOriginal == null) {
        if (originalKind != FileSystemEntityType.notFound)
          throw StateError(
            'The previous local copy became available. Its metadata was preserved.',
          );
      } else {
        if (originalKind != FileSystemEntityType.file)
          throw StateError('The previous local copy changed during recovery.');
        final current = File(previous.path).statSync();
        if (current.size != invalidOriginal.size ||
            current.modified != invalidOriginal.modified ||
            current.changed != invalidOriginal.changed) {
          throw StateError('The previous local copy changed during recovery.');
        }
      }
      _db.execute('UPDATE segments SET path=? WHERE id=?', [
        restored.path,
        segmentId,
      ]);
    });
  }

  /// Attach facts measured by the actual capture/decoder pipeline. Callers must
  /// not invent codecs, tracks, clock confidence, or provider confirmation.
  void updateMediaMetadata(
    String id, {
    String? creatorId,
    String? deviceId,
    String? videoCodec,
    List<AudioTrackDescription>? audioTracks,
    CaptureTiming? timing,
    List<RemoteMediaReference>? remoteReferences,
    List<String>? tags,
  }) {
    _transaction(() {
      final item = recording(id);
      if (item == null) throw StateError('Recording not found.');
      if (creatorId != null &&
          item.creatorId != null &&
          item.creatorId != creatorId)
        throw StateError('Creator identity is already fixed.');
      if (deviceId != null &&
          item.deviceId != null &&
          item.deviceId != deviceId)
        throw StateError('Device identity is already fixed.');
      final updated = item.copyWith(
        creatorId: creatorId,
        deviceId: deviceId,
        videoCodec: videoCodec,
        audioTracks: audioTracks,
        timing: timing,
        remoteReferences: remoteReferences,
        tags: tags,
      );
      _db.execute('UPDATE recordings SET media_json=? WHERE id=?', [
        jsonEncode(updated.mediaMetadata),
        id,
      ]);
    });
  }

  /// Signals the encoder's final expected part count; available files may still
  /// be preparing. Completion is independently checked against validated rows.
  void markCaptureComplete(
    String id, {
    required int expectedSegmentCount,
    DateTime? endUtc,
  }) {
    _transaction(() {
      final item = recording(id);
      if (item == null) throw StateError('Recording not found.');
      if (item.captureComplete &&
          item.expectedSegmentCount != expectedSegmentCount)
        throw StateError('The final segment count is already fixed.');
      final ready = segments(id);
      if (ready.any((s) => s.sequence >= expectedSegmentCount))
        throw StateError('Final count conflicts with existing media.');
      final mediaEnd = ready.isEmpty
          ? null
          : item.startUtc.add(
              Duration(
                microseconds: ready
                    .map((s) => s.endOffsetUs)
                    .reduce((a, b) => a > b ? a : b),
              ),
            );
      final declared = item.copyWith(
        expectedSegmentCount: expectedSegmentCount,
        captureComplete: true,
      );
      final authoritativeComplete = _mediaComplete(declared, ready);
      final updated = declared.copyWith(
        endUtc: authoritativeComplete
            ? mediaEnd
            : endUtc ?? item.endUtc ?? mediaEnd,
      );
      final status = expectedSegmentCount > 0 && authoritativeComplete
          ? 'completed'
          : item.status == 'failed'
          ? 'failed'
          : 'interrupted';
      _db.execute(
        'UPDATE recordings SET media_json=?,status=?,end_utc=? WHERE id=?',
        [
          jsonEncode(updated.mediaMetadata),
          status,
          updated.endUtc?.toIso8601String(),
          id,
        ],
      );
    });
  }

  bool recordingMediaComplete(String id) {
    final item = recording(id);
    return item != null && _mediaComplete(item, segments(id));
  }

  bool _mediaComplete(RecordingRecord item, List<SegmentRecord> ready) {
    final expected = item.expectedSegmentCount;
    if (!item.captureComplete ||
        expected == null ||
        expected < 1 ||
        ready.length != expected)
      return false;
    var end = 0;
    for (var index = 0; index < ready.length; index++) {
      final segment = ready[index];
      if (segment.sequence != index ||
          (segment.startOffsetUs - end).abs() > 2000)
        return false;
      end = segment.endOffsetUs;
    }
    return true;
  }

  /// Import a local versioned manifest only after validating every referenced
  /// file. The explicitly chosen workspace owns the recovered recording; remote
  /// paths and sharing preferences cannot select destinations or enable sharing.
  Future<String> importManifest(
    Map<String, Object?> manifest, {
    required String mediaDirectory,
    String? workspaceId,
  }) async {
    final version = manifest['schemaVersion'];
    if (version != 1 && version != 2)
      throw const FormatException('Unsupported recording manifest version.');
    if (utf8.encode(jsonEncode(manifest)).length > 2097152)
      throw const FormatException('Recording manifest is too large.');
    final root = await Directory(mediaDirectory).resolveSymbolicLinks();
    final rawRecording = metadataObject(manifest['recording']);
    final rawSegments = manifest['segments'];
    if (rawSegments is! List || rawSegments.length > 10000)
      throw const FormatException('Invalid manifest segment list.');
    var item = RecordingRecord.fromJson({
      ...rawRecording,
      if (workspaceId != null) 'workspaceId': workspaceId,
    });
    if (item.status == 'recording') item = item.copyWith(status: 'interrupted');
    final ready = <SegmentRecord>[];
    for (final raw in rawSegments) {
      final entry = metadataObject(raw);
      final name = entry['path'];
      if (name is! String ||
          name.isEmpty ||
          name.length > 255 ||
          name == '.' ||
          name == '..' ||
          name.contains(RegExp(r'[/\\:\x00-\x1f\x7f]')) ||
          p.isAbsolute(name)) {
        throw const FormatException(
          'Manifest filenames must be safe basenames.',
        );
      }
      final path = p.join(root, name);
      if (FileSystemEntity.typeSync(path, followLinks: false) !=
          FileSystemEntityType.file)
        throw const FormatException(
          'Manifest footage is missing or links elsewhere.',
        );
      final canonical = await File(path).resolveSymbolicLinks();
      if (p.dirname(canonical) != root)
        throw const FormatException(
          'Manifest footage points outside its folder.',
        );
      final value = SegmentRecord.fromJson(entry, localPath: canonical);
      if (value.recordingId != item.id)
        throw const FormatException(
          'Manifest segment belongs to another recording.',
        );
      final before = await File(canonical).stat();
      if (before.size != value.sizeBytes ||
          (await sha256.bind(File(canonical).openRead()).first).toString() !=
              value.sha256)
        throw const FormatException(
          'Manifest footage failed integrity validation.',
        );
      final after = await File(canonical).stat();
      if (before.size != after.size || before.modified != after.modified)
        throw const FormatException(
          'Manifest footage changed during validation.',
        );
      ready.add(value);
    }
    ready.sort((a, b) => a.sequence.compareTo(b.sequence));
    if (item.status == 'completed' && ready.isEmpty)
      throw const FormatException(
        'A completed recording has no validated footage.',
      );
    if (item.captureComplete &&
        ready.any((s) => s.sequence >= item.expectedSegmentCount!))
      throw const FormatException(
        'Manifest final count conflicts with its segments.',
      );
    if (item.captureComplete && _mediaComplete(item, ready)) {
      item = item.copyWith(
        endUtc: item.startUtc.add(
          Duration(microseconds: ready.last.endOffsetUs),
        ),
        status: 'completed',
      );
    }
    _transaction(() {
      final existing = recording(item.id);
      if (existing != null &&
          (existing.workspaceId != item.workspaceId ||
              existing.creatorName != item.creatorName ||
              existing.sourceName != item.sourceName ||
              existing.startUtc != item.startUtc ||
              existing.width != item.width ||
              existing.height != item.height ||
              existing.fps != item.fps ||
              (existing.creatorId != null &&
                  existing.creatorId != item.creatorId) ||
              (existing.deviceId != null &&
                  existing.deviceId != item.deviceId))) {
        throw StateError('Manifest identity conflicts with existing footage.');
      }
      if (!workspaces.any((w) => w.id == item.workspaceId)) {
        final rawWorkspace = manifest['workspace'];
        final name = rawWorkspace is Map && rawWorkspace['name'] is String
            ? rawWorkspace['name'] as String
            : 'Recovered recordings';
        _saveWorkspace(
          WorkspaceRecord(
            id: item.workspaceId,
            name: name,
            appearance:
                rawWorkspace is Map && rawWorkspace['appearance'] != null
                ? WorkspaceAppearance.fromJson(rawWorkspace['appearance'])
                : null,
          ),
        );
      }
      final manifestParticipants = manifest['participants'];
      if (manifestParticipants != null) {
        if (manifestParticipants is! List || manifestParticipants.length > 256)
          throw const FormatException('Invalid participant registry.');
        for (final raw in manifestParticipants) {
          final entry = metadataObject(raw);
          final participant = ParticipantRecord(
            id: entry['id'] as String,
            displayName: entry['displayName'] as String,
          );
          if (!_db.select('SELECT id FROM participants WHERE id=?', [
            participant.id,
          ]).isNotEmpty)
            saveParticipant(participant);
          _db.execute(
            'INSERT OR IGNORE INTO workspace_participants(workspace_id,participant_id) VALUES(?,?)',
            [item.workspaceId, participant.id],
          );
        }
      }
      final manifestDevices = manifest['devices'];
      if (manifestDevices != null) {
        if (manifestDevices is! List || manifestDevices.length > 512)
          throw const FormatException('Invalid device registry.');
        for (final raw in manifestDevices) {
          final entry = metadataObject(raw);
          final device = DeviceRecord(
            id: entry['id'] as String,
            participantId: entry['participantId'] as String,
            name: entry['name'] as String,
            platform: entry['platform'] as String,
          );
          final known = _db.select(
            'SELECT participant_id FROM devices WHERE id=?',
            [device.id],
          );
          if (known.isNotEmpty &&
              known.first['participant_id'] != device.participantId)
            throw StateError(
              'Manifest device identity conflicts with the registry.',
            );
          if (known.isEmpty) saveDevice(device);
        }
      }
      if (item.creatorId != null) {
        final known = _db.select(
          'SELECT display_name FROM participants WHERE id=?',
          [item.creatorId],
        );
        if (known.isEmpty)
          saveParticipant(
            ParticipantRecord(
              id: item.creatorId!,
              displayName: item.creatorName,
            ),
          );
        _db.execute(
          'INSERT OR IGNORE INTO workspace_participants(workspace_id,participant_id) VALUES(?,?)',
          [item.workspaceId, item.creatorId],
        );
      }
      if (item.creatorId != null && item.deviceId != null) {
        final known = _db.select(
          'SELECT participant_id FROM devices WHERE id=?',
          [item.deviceId],
        );
        if (known.isNotEmpty && known.first['participant_id'] != item.creatorId)
          throw StateError('Manifest device belongs to another participant.');
        if (known.isEmpty)
          saveDevice(
            DeviceRecord(
              id: item.deviceId!,
              participantId: item.creatorId!,
              name: 'Recovered device',
              platform: 'unknown',
            ),
          );
      }
      if (existing == null) {
        _db.execute(
          '''INSERT INTO recordings(id,workspace_id,creator_name,source_name,start_utc,end_utc,status,width,height,fps,media_json)
          VALUES(?,?,?,?,?,?,?,?,?,?,?)''',
          [
            item.id,
            item.workspaceId,
            item.creatorName,
            item.sourceName,
            item.startUtc.toIso8601String(),
            item.endUtc?.toIso8601String(),
            item.status,
            item.width,
            item.height,
            item.fps,
            jsonEncode(item.mediaMetadata),
          ],
        );
      }
      for (final segment in ready) {
        _insertSegment(segment);
      }
      if (existing != null) {
        if (existing.captureComplete &&
            item.captureComplete &&
            existing.expectedSegmentCount != item.expectedSegmentCount)
          throw StateError(
            'Manifest final count conflicts with existing metadata.',
          );
        final merged = item.copyWith(
          title: existing.title,
          creatorId: existing.creatorId,
          deviceId: existing.deviceId,
          videoCodec: item.videoCodec == 'unknown'
              ? existing.videoCodec
              : item.videoCodec,
          audioTracks: item.audioTracks.isEmpty
              ? existing.audioTracks
              : item.audioTracks,
          timing: item.timing.confidence == 'unknown'
              ? existing.timing
              : item.timing,
          expectedSegmentCount: existing.captureComplete
              ? existing.expectedSegmentCount
              : item.expectedSegmentCount,
          captureComplete: existing.captureComplete || item.captureComplete,
          endUtc:
              existing.endUtc != null &&
                  (item.endUtc == null ||
                      existing.endUtc!.isAfter(item.endUtc!))
              ? existing.endUtc
              : item.endUtc,
        );
        final all = segments(item.id);
        final status = merged.captureComplete
            ? (_mediaComplete(merged, all) ? 'completed' : 'interrupted')
            : existing.status;
        final authoritativeEnd = _mediaComplete(merged, all)
            ? merged.startUtc.add(Duration(microseconds: all.last.endOffsetUs))
            : merged.endUtc;
        _db.execute(
          'UPDATE recordings SET media_json=?,end_utc=?,status=? WHERE id=?',
          [
            jsonEncode(merged.mediaMetadata),
            authoritativeEnd?.toIso8601String(),
            status,
            item.id,
          ],
        );
      }
    });
    return item.id;
  }

  /// Read only a regular, size-limited recording manifest, including one
  /// just published by the recording engine.
  static Future<List<int>> readManifestBytes(String path) =>
      readManifestFile(File(path), windows: Platform.isWindows);

  /// Scans app-owned folders without following links. One malformed, corrupt, or
  /// missing manifest cannot prevent recovery of unrelated completed footage.
  Future<ManifestRecoveryReport> recoverManifests(
    Directory root, {
    String? workspaceId,
    int maximumFiles = 10000,
    int maximumDepth = 8,
  }) async {
    if (maximumFiles < 1 ||
        maximumFiles > 100000 ||
        maximumDepth < 0 ||
        maximumDepth > 16)
      throw ArgumentError('Invalid recovery scan bounds.');
    final results = <String>{};
    final issues = <ManifestRecoveryIssue>[];
    var seen = 0;
    var truncated = false;
    Future<void> scan(Directory directory, int depth) async {
      if (truncated) return;
      try {
        await for (final entity in directory.list(followLinks: false)) {
          if (seen++ >= maximumFiles) {
            truncated = true;
            break;
          }
          final kind = await FileSystemEntity.type(
            entity.path,
            followLinks: false,
          );
          if (kind == FileSystemEntityType.directory && depth < maximumDepth) {
            await scan(Directory(entity.path), depth + 1);
            continue;
          }
          if (kind != FileSystemEntityType.file ||
              !p.basename(entity.path).toLowerCase().contains('manifest') ||
              p.extension(entity.path).toLowerCase() != '.json')
            continue;
          try {
            final bytes = await readManifestBytes(entity.path);
            final value = metadataObject(jsonDecode(utf8.decode(bytes)));
            results.add(
              await importManifest(
                value,
                mediaDirectory: p.dirname(entity.path),
                workspaceId: workspaceId,
              ),
            );
          } catch (_) {
            issues.add(
              ManifestRecoveryIssue(
                entity.path,
                'This manifest or its footage could not be recovered. Original files were kept.',
              ),
            );
          }
        }
      } catch (_) {
        issues.add(
          ManifestRecoveryIssue(
            directory.path,
            'This folder could not be scanned. Other folders can still be recovered.',
          ),
        );
      }
    }

    if (FileSystemEntity.typeSync(root.path, followLinks: false) !=
        FileSystemEntityType.directory)
      throw ArgumentError('Choose an ordinary local recovery folder.');
    await scan(root, 0);
    return ManifestRecoveryReport(
      recoveredRecordings: List.unmodifiable(results),
      issues: List.unmodifiable(issues),
      truncated: truncated,
    );
  }

  Map<String, Object?> exportManifest(String recordingId) {
    final item = recording(recordingId);
    if (item == null) throw StateError('Recording not found.');
    return {
      'schemaVersion': 2,
      'workspace':
          workspaces.firstWhere((w) => w.id == item.workspaceId).toJson()
            ..remove('destinationPath')
            ..remove('autoShare')
            ..remove('storageProviderId')
            ..remove('storageDestinationId'),
      'participants': participants
          .where(
            (v) =>
                v.id == item.creatorId ||
                workspaces
                    .firstWhere((w) => w.id == item.workspaceId)
                    .participantIds
                    .contains(v.id),
          )
          .map((v) => v.toJson())
          .toList(),
      'devices': devices
          .where(
            (v) =>
                v.id == item.deviceId ||
                workspaces
                    .firstWhere((w) => w.id == item.workspaceId)
                    .participantIds
                    .contains(v.participantId),
          )
          .map((v) => v.toJson())
          .toList(),
      'recording': item.toJson(),
      'completion': {
        'captureComplete': item.captureComplete,
        'expectedSegmentCount': item.expectedSegmentCount,
        'availableSegmentCount': segments(recordingId).length,
        'recordingComplete': recordingMediaComplete(recordingId),
        'finalEndOffsetUs': segments(recordingId).isEmpty
            ? null
            : segments(
                recordingId,
              ).map((s) => s.endOffsetUs).reduce((a, b) => a > b ? a : b),
      },
      'segments': segments(
        recordingId,
      ).map((s) => s.toJson(basenameOnly: true)).toList(),
      'timing': {
        'basis': 'pipeline offsets plus UTC anchor',
        'framePerfect': false,
      },
      'mediaPaths': 'relative basenames',
    };
  }

  Future<void> writeManifest(String recordingId, String destination) async {
    final file = File(destination);
    if (await file.exists())
      throw StateError('Manifest destination already exists.');
    final temporary = File(
      '$destination.${DateTime.now().microsecondsSinceEpoch}.partial',
    );
    try {
      await temporary.writeAsString(
        const JsonEncoder.withIndent('  ').convert(exportManifest(recordingId)),
        flush: true,
      );
      await temporary.rename(destination);
    } catch (_) {
      if (await temporary.exists()) await temporary.delete();
      rethrow;
    }
  }

  void saveExport({
    required String id,
    required String destinationPath,
    required Map<String, Object?> manifest,
  }) {
    _identifier(id, 'export identifier');
    if (!p.isAbsolute(destinationPath))
      throw ArgumentError('Export path must be absolute.');
    _db.execute(
      'INSERT INTO export_history(id,created_utc,destination_path,manifest_json) VALUES(?,?,?,?)',
      [
        id,
        DateTime.now().toUtc().toIso8601String(),
        destinationPath,
        jsonEncode(manifest),
      ],
    );
  }

  void _transaction(void Function() action) {
    _db.execute('BEGIN IMMEDIATE');
    try {
      action();
      _db.execute('COMMIT');
    } catch (_) {
      _db.execute('ROLLBACK');
      rethrow;
    }
  }
}

Future<Digest> _largeDigest(String path) =>
    Isolate.run(() => sha256.bind(File(path).openRead()).first);
