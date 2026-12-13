import 'dart:convert';

import 'local_folder_provider.dart';
import 'provider.dart';
import 'recording_manifest.dart';
import 'remote_recording_index.dart';

/// A local, last-known observation of a configured provider. Restoring this
/// snapshot never opens a provider, confirms delivery or proves current remote
/// availability. Downloads still pin and revalidate the stored file identity.
final class RemoteIndexSnapshot {
  RemoteIndexSnapshot._({
    required this.providerId,
    required this.observedUtc,
    required this.recordings,
    required this.sharedFiles,
    required this.truncated,
    required this.hasIndexIssues,
    required Map<String, Object?> payload,
  }) : _payload = payload;
  static const int maximumEntries = 10000;
  static const int maximumSerializedBytes = 16 * 1024 * 1024;
  static const int maximumDepth = 32;
  static const int maximumNodes = 250000;
  final String providerId;
  final DateTime observedUtc;
  final List<RemoteRecording> recordings;
  final List<RemoteFile> sharedFiles;
  final bool truncated, hasIndexIssues;
  final Map<String, Object?> _payload;
  bool get lastKnownOnly => true;

  /// Negative age means the local clock moved backwards. Do not disguise it as
  /// a new observation or zero-age verification; the UI may show uncertain age.
  Duration ageAt(DateTime nowUtc) {
    if (!nowUtc.isUtc)
      throw ArgumentError('Snapshot age requires a UTC clock.');
    return nowUtc.difference(observedUtc);
  }

  factory RemoteIndexSnapshot.fromResult(
    RemoteIndexResult result, {
    required String providerId,
    required DateTime observedUtc,
  }) {
    if (!result.destinationAvailable) {
      throw const FormatException(
        'Unavailable storage is not a fresh library observation.',
      );
    }
    if (!observedUtc.isUtc)
      throw ArgumentError('The observation timestamp must be UTC.');
    final files = <String, RemoteFile>{};
    void add(RemoteFile file) {
      _JsonBudget().check(file.toJson());
      final previous = files[file.key];
      if (previous != null &&
          _canonicalText(previous.toJson()) != _canonicalText(file.toJson())) {
        throw const FormatException(
          'Conflicting references cannot form a library snapshot.',
        );
      }
      files[file.key] = file;
      if (files.length > maximumEntries)
        throw const FormatException(
          'The shared library snapshot has too many files.',
        );
    }

    for (final recording in result.recordings) {
      for (final segment in recording.segments) {
        add(segment.remoteFile);
      }
    }
    for (final file in result.finalManifests) {
      add(file);
    }
    for (final file in result.sharedFiles) {
      add(file);
    }
    return RemoteIndexSnapshot.fromJson({
      'schemaVersion': 1,
      'providerId': providerId,
      'observedUtc': observedUtc.toIso8601String(),
      'truncated': result.truncated,
      'hasIndexIssues': result.issues.isNotEmpty,
      'files': files.values
          .map((file) => file.toJson())
          .toList(growable: false),
    }, providerId: providerId);
  }

  factory RemoteIndexSnapshot.fromJson(
    Object? json, {
    required String providerId,
  }) {
    try {
      manifestId(providerId);
      _JsonBudget().check(json);
      if (json is! Map ||
          json['schemaVersion'] != 1 ||
          json['providerId'] != providerId ||
          json['files'] is! List ||
          json['truncated'] is! bool ||
          json['hasIndexIssues'] is! bool)
        throw const FormatException();
      final observed = _snapshotTime(json['observedUtc']);
      final raw = json['files'] as List;
      if (raw.length > maximumEntries) throw const FormatException();
      final files = <RemoteFile>[];
      final keys = <String>{};
      for (final item in raw) {
        if (item is! Map) throw const FormatException();
        // A single file must also fit the provider's versioned sidecar limit.
        if (utf8.encode(jsonEncode(item)).length > 256 * 1024)
          throw const FormatException();
        final map = Map<String, Object?>.from(item);
        if (map['providerId'] != providerId) throw const FormatException();
        final key = map['key'];
        if (key is! String || !keys.add(key)) throw const FormatException();
        LocalFolderProvider.validateKey(key);
        _snapshotTime(map['createdUtc']);
        final parsed = RemoteFile.fromJson(map);
        if (parsed.bytes < 0) throw const FormatException();
        final metadata = Map<String, Object?>.from(
          _freezeJson(parsed.metadata) as Map,
        );
        files.add(
          RemoteFile(
            providerId: providerId,
            key: key,
            bytes: parsed.bytes,
            sha256: parsed.sha256,
            createdUtc: parsed.createdUtc,
            metadata: Map.unmodifiable(metadata),
          ),
        );
      }
      final rebuilt = RemoteRecordingIndex.parseFiles(
        files,
        providerId: providerId,
        maximumFiles: maximumEntries,
      );
      // A corrupt entry never silently disappears from a persisted cache. It
      // invalidates this snapshot so a prior valid cache or refresh can be used.
      if (rebuilt.issues.isNotEmpty || rebuilt.truncated)
        throw const FormatException();
      final represented = <String>{
        for (final recording in rebuilt.recordings)
          for (final segment in recording.segments) segment.remoteFile.key,
        for (final manifest in rebuilt.finalManifests) manifest.key,
        for (final shared in rebuilt.sharedFiles) shared.key,
      };
      if (represented.length != files.length) throw const FormatException();
      final payload = <String, Object?>{
        'schemaVersion': 1,
        'providerId': providerId,
        'observedUtc': observed.toIso8601String(),
        'truncated': json['truncated'],
        'hasIndexIssues': json['hasIndexIssues'],
        'files': files.map((file) => file.toJson()).toList(growable: false),
      };
      _JsonBudget().check(payload);
      return RemoteIndexSnapshot._(
        providerId: providerId,
        observedUtc: observed,
        recordings: List.unmodifiable(rebuilt.recordings),
        sharedFiles: List.unmodifiable(rebuilt.sharedFiles),
        truncated: json['truncated'] as bool,
        hasIndexIssues: json['hasIndexIssues'] as bool,
        payload: Map<String, Object?>.from(_freezeJson(payload) as Map),
      );
    } on FormatException {
      throw const FormatException(
        'The saved shared library index is invalid or belongs to another workspace.',
      );
    } on TypeError {
      throw const FormatException(
        'The saved shared library index is invalid or belongs to another workspace.',
      );
    } on ProviderFailure {
      throw const FormatException(
        'The saved shared library index contains an unsafe remote filename.',
      );
    } on ArgumentError {
      throw const FormatException(
        'The saved shared library index contains invalid values.',
      );
    }
  }

  /// Returns an owned JSON copy; caller mutation cannot rewrite the stored
  /// observation or the validated immutable metadata exposed by recordings.
  Map<String, Object?> toJson() =>
      Map<String, Object?>.from(jsonDecode(jsonEncode(_payload)) as Map);
}

final class _JsonBudget {
  int _bytes = 0, _nodes = 0;
  void check(Object? value, [int depth = 0]) {
    if (depth > RemoteIndexSnapshot.maximumDepth ||
        ++_nodes > RemoteIndexSnapshot.maximumNodes) {
      throw const FormatException('Snapshot nesting or entry budget exceeded');
    }
    if (value is String) {
      if (value.length > RemoteIndexSnapshot.maximumSerializedBytes)
        throw const FormatException();
      // Encoding each scalar accounts for escape expansion as well as UTF-8.
      _bytes += utf8.encode(jsonEncode(value)).length;
    } else if (value is Map) {
      if (value.length > RemoteIndexSnapshot.maximumNodes)
        throw const FormatException();
      _bytes += 2 + value.length * 2;
      for (final entry in value.entries) {
        if (entry.key is! String) throw const FormatException();
        check(entry.key, depth + 1);
        check(entry.value, depth + 1);
      }
    } else if (value is List) {
      if (value.length > RemoteIndexSnapshot.maximumNodes)
        throw const FormatException();
      _bytes += 2 + value.length;
      for (final item in value) {
        check(item, depth + 1);
      }
    } else if (value == null || value is bool || value is int) {
      _bytes += value.toString().length;
    } else if (value is double && value.isFinite) {
      _bytes += value.toString().length;
    } else {
      throw const FormatException('Unsupported JSON value');
    }
    if (_bytes > RemoteIndexSnapshot.maximumSerializedBytes)
      throw const FormatException('Snapshot size budget exceeded');
  }
}

DateTime _snapshotTime(Object? value) {
  if (value is! String || value.length > 40) throw const FormatException();
  final match = RegExp(
    r'^(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.\d{1,6})?Z$',
  ).firstMatch(value);
  if (match == null) throw const FormatException();
  final year = int.parse(match[1]!),
      month = int.parse(match[2]!),
      day = int.parse(match[3]!);
  if (month < 1 ||
      month > 12 ||
      day < 1 ||
      day > DateTime.utc(year, month + 1, 0).day ||
      int.parse(match[4]!) > 23 ||
      int.parse(match[5]!) > 59 ||
      int.parse(match[6]!) > 59)
    throw const FormatException();
  return DateTime.parse(value).toUtc();
}

Object? _freezeJson(Object? value) {
  if (value is Map)
    return Map<String, Object?>.unmodifiable({
      for (final entry in value.entries)
        entry.key as String: _freezeJson(entry.value),
    });
  if (value is List) return List<Object?>.unmodifiable(value.map(_freezeJson));
  return value;
}

String _canonicalText(Object? value) => jsonEncode(_canonical(value));
Object? _canonical(Object? value) {
  if (value is Map) {
    final keys = value.keys.cast<String>().toList()..sort();
    return {for (final key in keys) key: _canonical(value[key])};
  }
  if (value is List) return value.map(_canonical).toList(growable: false);
  return value;
}
