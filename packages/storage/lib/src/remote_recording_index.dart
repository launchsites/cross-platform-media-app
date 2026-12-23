import 'provider.dart';
import 'local_folder_provider.dart';
import 'recording_manifest.dart';

final class RemoteSegment {
  const RemoteSegment({
    required this.id,
    required this.recordingId,
    required this.sequence,
    required this.startOffsetUs,
    required this.endOffsetUs,
    required this.sizeBytes,
    required this.sha256,
    required this.remoteFile,
  });
  final String id, recordingId, sha256;
  final int sequence, startOffsetUs, endOffsetUs, sizeBytes;
  final RemoteFile remoteFile;
}

final class RemoteRecording {
  const RemoteRecording({
    required this.id,
    required this.creatorName,
    required this.sourceName,
    required this.startUtc,
    required this.endUtc,
    required this.width,
    required this.height,
    required this.fps,
    required this.segments,
    required this.hasGaps,
    this.title,
    this.creatorId,
    this.deviceId,
    this.captureComplete = false,
    this.isComplete = false,
    this.expectedSegmentCount,
    this.finalEndOffsetUs,
    this.missingSegmentSequences = const [],
  });
  final String id, creatorName, sourceName;
  final String? creatorId, deviceId, title;
  String get displayTitle => title ?? sourceName;
  final bool captureComplete, isComplete;
  final int? expectedSegmentCount, finalEndOffsetUs;
  final List<int> missingSegmentSequences;
  final DateTime startUtc;
  final DateTime? endUtc;
  final int width, height;
  final double fps;
  final List<RemoteSegment> segments;

  /// Missing sequence numbers or discontinuous capture offsets. Do not blindly
  /// concatenate these files into a supposedly continuous recording.
  final bool hasGaps;
  int get sizeBytes => segments.fold(0, (sum, item) => sum + item.sizeBytes);
  Duration get duration => Duration(
    microseconds:
        finalEndOffsetUs ?? (segments.isEmpty ? 0 : segments.last.endOffsetUs),
  );
}

final class RemoteIndexIssue {
  const RemoteIndexIssue({required this.message, this.key});
  final String message;
  final String? key;
}

final class RemoteIndexResult {
  const RemoteIndexResult({
    required this.recordings,
    required this.issues,
    required this.truncated,
    this.destinationAvailable = true,
    this.finalManifests = const [],
    this.sharedFiles = const [],
  });
  final List<RemoteRecording> recordings;
  final List<RemoteIndexIssue> issues;
  final bool truncated;
  final bool destinationAvailable;

  /// Validated original final-manifest references for last-known local caches.
  /// Retaining them does not reconfirm current remote file availability.
  final List<RemoteFile> finalManifests;

  /// Ordinary finished videos and project files, separate from recordings.
  final List<RemoteFile> sharedFiles;
}

/// Rebuilds a recording index from ordinary shared-file sidecars. The caller
/// assigns results to the workspace whose explicitly selected provider is read;
/// remote workspace identifiers never select a local workspace or destination.
final class RemoteRecordingIndex {
  const RemoteRecordingIndex(this.provider);
  final StorageProvider provider;

  /// Revalidates one file when a completed download is ingested. Throws
  /// FormatException for unsupported/untrusted recording or segment metadata.
  static RemoteRecording parseFile(
    RemoteFile file, {
    required String providerId,
  }) {
    final entry = _Entry.parse(file, providerId);
    final knownEnd = entry.startUtc.add(
      Duration(microseconds: entry.segment.endOffsetUs),
    );
    return RemoteRecording(
      id: entry.id,
      creatorName: entry.creatorName,
      sourceName: entry.sourceName,
      title: entry.title,
      creatorId: entry.creatorId,
      deviceId: entry.deviceId,
      startUtc: entry.startUtc,
      endUtc: entry.endUtc != null && entry.endUtc!.isAfter(knownEnd)
          ? entry.endUtc
          : knownEnd,
      width: entry.width,
      height: entry.height,
      fps: entry.fps,
      segments: List.unmodifiable([entry.segment]),
      hasGaps:
          entry.segment.startOffsetUs != 0 ||
          (entry.segment.sequence != 0 && entry.segment.sequence != 1),
    );
  }

  /// Validates an ordinary shared artifact without pretending that a project
  /// file is playable video. Its bytes are independently verified on transfer.
  static RemoteFile parseSharedFile(
    RemoteFile file, {
    required String providerId,
  }) {
    _validateRemoteEnvelope(file, providerId);
    final metadata = file.metadata;
    if (metadata.containsKey('recording') ||
        metadata.containsKey('segment') ||
        metadata['kind'] == 'recordingManifest')
      throw const FormatException();
    final explicit = metadata['kind'] == 'sharedFile';
    if (explicit) {
      if (metadata['schemaVersion'] != 1) throw const FormatException();
    } else if (metadata['kind'] != null ||
        !file.key.startsWith('shared-files/') ||
        (metadata['schemaVersion'] != null && metadata['schemaVersion'] != 1)) {
      throw const FormatException();
    }
    final name = metadata['displayName'];
    if (explicit || name != null) {
      if (name is! String || name.contains('/')) throw const FormatException();
      try {
        LocalFolderProvider.validateKey(name);
      } on ProviderFailure {
        throw const FormatException();
      }
    }
    if (metadata['creatorName'] != null) _label(metadata['creatorName']);
    final creator = metadata['creatorId'];
    if (creator != null &&
        (creator is! String ||
            !RegExp(
              r'^[a-fA-F0-9]{8}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{12}$',
            ).hasMatch(creator))) {
      throw const FormatException();
    }
    return file;
  }

  Future<RemoteIndexResult> scan({int maximumFiles = 10000}) async {
    if (maximumFiles < 1 || maximumFiles > 100000) {
      throw ArgumentError.value(
        maximumFiles,
        'maximumFiles',
        'Must be between 1 and 100000',
      );
    }
    try {
      await provider.checkAvailable();
    } catch (_) {
      // An unavailable drive is not evidence that its recordings were deleted.
      return const RemoteIndexResult(
        recordings: [],
        issues: [
          RemoteIndexIssue(
            message:
                'The sharing destination is unavailable. Reconnect it to refresh shared footage.',
          ),
        ],
        truncated: false,
        destinationAvailable: false,
      );
    }
    final files = <RemoteFile>[];
    final issues = <RemoteIndexIssue>[];
    var truncated = false;
    var destinationAvailable = true;
    final stream = provider.list().handleError((Object error) {
      // A rejected post is not an interrupted refresh. Keep the valid entries
      // eligible for offline snapshots without hiding real provider failures.
      if (error is ProviderFailure &&
          error.invalidListingEntry &&
          !error.retryable &&
          !error.requiresAuthentication &&
          !error.networkUnavailable)
        return;
      // A disconnected/denied listing is not an authoritative empty folder.
      // A bounded invalid sidecar may be skipped while other entries remain
      // useful; retryable or unknown listing errors require the prior cache.
      if (error is! ProviderFailure || error.retryable)
        destinationAvailable = false;
      issues.add(
        const RemoteIndexIssue(
          message:
              'A shared file could not be indexed. Check the sharing folder.',
        ),
      );
    });
    await for (final file in stream) {
      if (files.length >= maximumFiles) {
        truncated = true;
        break;
      }
      files.add(file);
    }
    final parsed = parseFiles(
      files,
      providerId: provider.id,
      maximumFiles: maximumFiles,
    );
    return RemoteIndexResult(
      recordings: parsed.recordings,
      issues: List.unmodifiable([...issues, ...parsed.issues]),
      truncated: truncated || parsed.truncated,
      destinationAvailable: destinationAvailable,
      finalManifests: parsed.finalManifests,
      sharedFiles: parsed.sharedFiles,
    );
  }

  /// Pure metadata reconstruction, with no provider calls or new availability
  /// confirmation. Used for strict, explicitly last-known local snapshots.
  static RemoteIndexResult parseFiles(
    Iterable<RemoteFile> files, {
    required String providerId,
    int maximumFiles = 10000,
  }) {
    if (maximumFiles < 1 || maximumFiles > 100000) {
      throw ArgumentError.value(maximumFiles, 'maximumFiles');
    }
    final groups = <String, _Group>{};
    final sharedFiles = <String, RemoteFile>{};
    final rejectedSharedKeys = <String>{};
    final manifests = <String, (RecordingFinalManifest, RemoteFile)>{};
    final rejected = <String>{};
    final issues = <RemoteIndexIssue>[];
    var seen = 0;
    var truncated = false;
    for (final file in files) {
      if (seen++ >= maximumFiles) {
        truncated = true;
        break;
      }
      try {
        _validateRemoteEnvelope(file, providerId);
        if (file.metadata['kind'] == 'recordingManifest') {
          if (file.bytes == 0) throw const FormatException();
          if (file.providerId != providerId) throw const FormatException();
          final manifest = RecordingFinalManifest.fromJson(file.metadata);
          final previous = manifests[manifest.id];
          if (previous != null && previous.$2.sha256 != file.sha256) {
            rejected.add(manifest.id);
            issues.add(
              RemoteIndexIssue(
                key: file.key,
                message: 'Conflicting final recording manifests need review.',
              ),
            );
          } else {
            manifests[manifest.id] = (manifest, file);
          }
          continue;
        }
        if (!file.metadata.containsKey('recording') &&
            !file.metadata.containsKey('segment')) {
          if (file.metadata['kind'] == 'sharedFile' ||
              file.key.startsWith('shared-files/')) {
            parseSharedFile(file, providerId: providerId);
            final old = sharedFiles[file.key];
            if (old != null &&
                (old.sha256 != file.sha256 || old.bytes != file.bytes)) {
              sharedFiles.remove(file.key);
              rejectedSharedKeys.add(file.key);
              throw const FormatException();
            }
            if (!rejectedSharedKeys.contains(file.key))
              sharedFiles[file.key] = file;
          }
          continue;
        }
        final entry = _Entry.parse(file, providerId);
        if (rejected.contains(entry.id)) continue;
        final group = groups[entry.id];
        if (group == null) {
          groups[entry.id] = _Group(entry);
        } else if (!group.add(entry)) {
          rejected.add(entry.id);
          issues.add(
            RemoteIndexIssue(
              key: file.key,
              message:
                  'Conflicting shared metadata needs review before this recording can be used.',
            ),
          );
        }
      } on FormatException {
        issues.add(
          RemoteIndexIssue(
            key: file.key,
            message: 'A shared recording has invalid or unsupported metadata.',
          ),
        );
      } on TypeError {
        issues.add(
          RemoteIndexIssue(
            key: file.key,
            message: 'A shared recording has invalid or unsupported metadata.',
          ),
        );
      }
    }
    final recordings = <RemoteRecording>[];
    for (final id in {...groups.keys, ...manifests.keys}) {
      if (rejected.contains(id)) continue;
      final group = groups[id];
      final manifest = manifests[id]?.$1;
      final segments = group?.segments.values.toList() ?? <RemoteSegment>[];
      segments.sort((a, b) => a.sequence.compareTo(b.sequence));
      var hasGaps =
          segments.isEmpty ||
          segments.first.startOffsetUs != 0 ||
          (segments.first.sequence != 0 && segments.first.sequence != 1);
      var conflict = false;
      for (var i = 1; i < segments.length; i++) {
        if (segments[i].startOffsetUs < segments[i - 1].endOffsetUs)
          conflict = true;
        if (segments[i].sequence != segments[i - 1].sequence + 1 ||
            segments[i].startOffsetUs != segments[i - 1].endOffsetUs)
          hasGaps = true;
      }
      final entry = group?.first;
      final missing = <int>[];
      if (manifest != null) {
        if (entry != null &&
            (entry.creatorName != manifest.creatorName ||
                entry.sourceName != manifest.sourceName ||
                entry.startUtc != manifest.startUtc ||
                entry.width != manifest.width ||
                entry.height != manifest.height ||
                entry.fps != manifest.fps ||
                (entry.creatorId != null &&
                    entry.creatorId != manifest.creatorId) ||
                (entry.deviceId != null &&
                    entry.deviceId != manifest.deviceId)))
          conflict = true;
        final expected = {
          for (final part in manifest.expectedSegments) part.sequence: part,
        };
        final available = {for (final part in segments) part.sequence: part};
        for (final part in segments) {
          final wanted = expected[part.sequence];
          if (wanted == null ||
              wanted.id != part.id ||
              wanted.sha256 != part.sha256 ||
              wanted.sizeBytes != part.sizeBytes ||
              wanted.startOffsetUs != part.startOffsetUs ||
              wanted.endOffsetUs != part.endOffsetUs)
            conflict = true;
        }
        for (final part in manifest.expectedSegments) {
          if (!available.containsKey(part.sequence)) missing.add(part.sequence);
        }
        if (missing.isNotEmpty) hasGaps = true;
      }
      if (conflict) {
        issues.add(
          const RemoteIndexIssue(
            message:
                'Conflicting or overlapping shared segments need review before this recording can be used.',
          ),
        );
        continue;
      }
      final start = manifest?.startUtc ?? entry!.startUtc;
      final finalOffset = manifest?.finalEndOffsetUs;
      final knownEnd = manifestOffsetEnd(
        start,
        finalOffset ?? segments.last.endOffsetUs,
      );
      final complete =
          manifest?.captureComplete == true && missing.isEmpty && !hasGaps;
      recordings.add(
        RemoteRecording(
          id: id,
          creatorName: manifest?.creatorName ?? entry!.creatorName,
          sourceName: manifest?.sourceName ?? entry!.sourceName,
          title: manifest?.title ?? entry?.title,
          creatorId: manifest?.creatorId ?? entry?.creatorId,
          deviceId: manifest?.deviceId ?? entry?.deviceId,
          startUtc: start,
          endUtc: knownEnd,
          width: manifest?.width ?? entry!.width,
          height: manifest?.height ?? entry!.height,
          fps: manifest?.fps ?? entry!.fps,
          segments: List.unmodifiable(segments),
          hasGaps: hasGaps,
          captureComplete: manifest?.captureComplete ?? false,
          isComplete: complete,
          expectedSegmentCount: manifest?.expectedSegments.length,
          finalEndOffsetUs: finalOffset,
          missingSegmentSequences: List.unmodifiable(missing),
        ),
      );
    }
    recordings.sort((a, b) {
      final order = b.startUtc.compareTo(a.startUtc);
      return order == 0 ? a.id.compareTo(b.id) : order;
    });
    return RemoteIndexResult(
      recordings: List.unmodifiable(recordings),
      issues: List.unmodifiable(issues),
      truncated: truncated,
      destinationAvailable: false,
      finalManifests: List.unmodifiable([
        for (final recording in recordings)
          if (manifests[recording.id] != null) manifests[recording.id]!.$2,
      ]),
      sharedFiles: List.unmodifiable(
        sharedFiles.values.toList()..sort(
          (a, b) => b.createdUtc.compareTo(a.createdUtc) != 0
              ? b.createdUtc.compareTo(a.createdUtc)
              : a.key.compareTo(b.key),
        ),
      ),
    );
  }
}

final class _Entry {
  const _Entry({
    required this.id,
    required this.creatorName,
    required this.sourceName,
    required this.startUtc,
    required this.endUtc,
    required this.width,
    required this.height,
    required this.fps,
    required this.segment,
    this.title,
    this.creatorId,
    this.deviceId,
  });
  final String id, creatorName, sourceName;
  final String? creatorId, deviceId, title;
  final DateTime startUtc;
  final DateTime? endUtc;
  final int width, height;
  final double fps;
  final RemoteSegment segment;

  static _Entry parse(RemoteFile file, String providerId) {
    final wrapper = file.metadata;
    if (wrapper['schemaVersion'] != 1 ||
        file.providerId != providerId ||
        file.bytes <= 0) {
      throw const FormatException();
    }
    final recording = _map(wrapper['recording']);
    final segment = _map(wrapper['segment']);
    final id = _id(recording['id']);
    final recordingId = _id(segment['recordingId']);
    final sequence = _integer(segment['sequence']);
    final start = _integer(segment['startOffsetUs']);
    final end = _integer(segment['endOffsetUs']);
    final size = _integer(segment['sizeBytes']);
    final hash = segment['sha256'];
    final path = segment['path'];
    if (id != recordingId ||
        sequence < 0 ||
        start < 0 ||
        end <= start ||
        size <= 0 ||
        size != file.bytes ||
        hash is! String ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(hash) ||
        hash != file.sha256 ||
        path is! String ||
        path.isEmpty ||
        path == '.' ||
        path == '..' ||
        path.contains('/') ||
        path.contains('\\') ||
        path.contains(':') ||
        path.codeUnits.any((c) => c < 32 || c == 127)) {
      throw const FormatException();
    }
    final width = _integer(recording['width']);
    final height = _integer(recording['height']);
    final rate = recording['fps'];
    if (width < 1 ||
        height < 1 ||
        width > 16384 ||
        height > 16384 ||
        rate is! num ||
        !rate.toDouble().isFinite ||
        rate <= 0 ||
        rate > 1000) {
      throw const FormatException();
    }
    final started = _time(recording['startUtc']);
    manifestOffsetEnd(started, end);
    final creatorId = recording['creatorId'] == null
        ? null
        : manifestIdentity(recording['creatorId']);
    final deviceId = recording['deviceId'] == null
        ? null
        : manifestIdentity(recording['deviceId']);
    final ended = recording['endUtc'] == null
        ? null
        : _time(recording['endUtc']);
    if (ended != null && ended.isBefore(started)) throw const FormatException();
    return _Entry(
      id: id,
      creatorId: creatorId,
      deviceId: deviceId,
      creatorName: _label(recording['creatorName']),
      sourceName: _label(recording['sourceName']),
      title: recording['title'] == null ? null : _label(recording['title']),
      startUtc: started,
      endUtc: ended,
      width: width,
      height: height,
      fps: rate.toDouble(),
      segment: RemoteSegment(
        id: _id(segment['id']),
        recordingId: recordingId,
        sequence: sequence,
        startOffsetUs: start,
        endOffsetUs: end,
        sizeBytes: size,
        sha256: hash,
        remoteFile: file,
      ),
    );
  }
}

final class _Group {
  _Group(this.first) : endUtc = first.endUtc {
    segments[first.segment.sequence] = first.segment;
  }
  final _Entry first;
  DateTime? endUtc;
  final Map<int, RemoteSegment> segments = {};
  bool add(_Entry entry) {
    if ((entry.creatorId != null &&
            first.creatorId != null &&
            entry.creatorId != first.creatorId) ||
        (entry.deviceId != null &&
            first.deviceId != null &&
            entry.deviceId != first.deviceId) ||
        entry.creatorName != first.creatorName ||
        entry.sourceName != first.sourceName ||
        entry.startUtc != first.startUtc ||
        entry.width != first.width ||
        entry.height != first.height ||
        entry.fps != first.fps)
      return false;
    final old = segments[entry.segment.sequence];
    if (old != null &&
        (old.id != entry.segment.id ||
            old.sha256 != entry.segment.sha256 ||
            old.startOffsetUs != entry.segment.startOffsetUs ||
            old.endOffsetUs != entry.segment.endOffsetUs)) {
      return false;
    }
    if (old == null ||
        entry.segment.remoteFile.key.compareTo(old.remoteFile.key) < 0) {
      segments[entry.segment.sequence] = entry.segment;
    }
    if (entry.endUtc != null &&
        (endUtc == null || entry.endUtc!.isAfter(endUtc!))) {
      endUtc = entry.endUtc;
    }
    return true;
  }
}

Map<Object?, Object?> _map(Object? value) => value is Map
    ? Map<Object?, Object?>.from(value)
    : throw const FormatException();
int _integer(Object? value) =>
    value is int ? value : throw const FormatException();
String _id(Object? value) =>
    value is String &&
        RegExp(r'^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$').hasMatch(value)
    ? value
    : throw const FormatException();
String _label(Object? value) =>
    value is String &&
        value.trim().isNotEmpty &&
        value.length <= 512 &&
        !value.codeUnits.any((c) => c < 32 || c == 127)
    ? value
    : throw const FormatException();
DateTime _time(Object? value) {
  if (value is! String || !RegExp(r'(Z|[+-]\d{2}:\d{2})$').hasMatch(value)) {
    throw const FormatException();
  }
  final result = DateTime.tryParse(value);
  return result?.toUtc() ?? (throw const FormatException());
}

void _validateRemoteEnvelope(RemoteFile file, String providerId) {
  if (file.providerId != providerId ||
      file.bytes < 0 ||
      !RegExp(r'^[a-f0-9]{64}$').hasMatch(file.sha256) ||
      !file.createdUtc.isUtc) {
    throw const FormatException();
  }
  try {
    LocalFolderProvider.validateKey(file.key);
  } on ProviderFailure {
    throw const FormatException();
  }
}
