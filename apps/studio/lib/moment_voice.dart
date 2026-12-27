import 'dart:io';
import 'dart:typed_data';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:studio_database/studio_database.dart';
import 'moments.dart';
import 'package:studio_storage/studio_storage.dart';

class _Take extends Span {
  _Take(this.file, this.origin, super.start, super.end);
  final File file;
  final int origin;
}

bool validVoiceHeader(Uint8List b, int bytes) {
  if (b.length != 44) return false;
  final h = ByteData.sublistView(b);
  int u16(int i) => h.getUint16(i, Endian.little);
  int u32(int i) => h.getUint32(i, Endian.little);
  final size = u32(40);
  if (String.fromCharCodes(b, 0, 4) != 'RIFF' ||
      String.fromCharCodes(b, 8, 16) != 'WAVEfmt ' ||
      String.fromCharCodes(b, 36, 40) != 'data' ||
      u32(16) != 16 ||
      u16(20) != 1 ||
      u16(22) != 1 ||
      u32(24) != 48000 ||
      u32(28) != 96000 ||
      u16(32) != 2 ||
      u16(34) != 16 ||
      size == 0 ||
      size.isOdd ||
      size + 44 != bytes ||
      u32(4) != size + 36) {
    return false;
  }
  return true;
}

/// Only trust the PCM file produced by Studio's Rust voice engine. A partial
/// speaker stem or an unrelated Discord call is never eligible.
Future<_Take?> _open(File file, int start) async {
  if (await FileSystemEntity.type(file.path, followLinks: false) !=
      FileSystemEntityType.file) {
    return null;
  }
  final input = await file.open();
  try {
    final b = await input.read(44);
    final size = b.length == 44
        ? ByteData.sublistView(b).getUint32(40, Endian.little)
        : 0;
    if (!validVoiceHeader(b, await input.length())) return null;
    return _Take(file, start, start, start + size * 1000 ~/ 96);
  } finally {
    await input.close();
  }
}

/// The recorder writes exact zeroes when no voice packets arrive. Drop runs
/// of at least half a second only when an alternative take exists. This is
/// deliberately not a speech classifier and never mixes redundant captures.
Future<List<_Take>> _audible(_Take take, List<Span> ranges) async {
  final input = await take.file.open();
  final result = <_Take>[];
  try {
    for (final r in ranges) {
      final span = take.intersect(r);
      if (span == null) continue;
      final start = (span.start - take.origin) * 48 ~/ 1000;
      final end = (span.end - take.origin) * 48 ~/ 1000;
      await input.setPosition(44 + 2 * start);
      int cursor = start, runStart = span.start;
      int? quiet;
      while (cursor < end) {
        final length = (end - cursor).clamp(1, 48000);
        final b = await input.read(length * 2);
        if (b.length != length * 2) {
          throw const FileSystemException('Voice recording changed');
        }
        final samples = Int16List.view(b.buffer, b.offsetInBytes, length);
        for (int i = 0; i < length; i++) {
          if (samples[i] == 0) {
            quiet ??= cursor + i;
          } else if (quiet != null) {
            if (cursor + i - quiet >= 24000) {
              final until = take.origin + quiet * 1000 ~/ 48;
              if (until > runStart) {
                result.add(_Take(take.file, take.origin, runStart, until));
              }
              runStart = take.origin + (cursor + i) * 1000 ~/ 48;
            }
            quiet = null;
          }
        }
        cursor += length;
      }
      final until = quiet != null && end - quiet >= 24000
          ? take.origin + quiet * 1000 ~/ 48
          : span.end;
      if (until > runStart) {
        result.add(_Take(take.file, take.origin, runStart, until));
      }
      if (result.length > 4096) return [take];
    }
    return result;
  } finally {
    await input.close();
  }
}

Map<String, Object> voiceReference(RecordingRecord record, String digest) => {
  'version': 1,
  'recordingId': record.id,
  'startUs': record.startUtc.microsecondsSinceEpoch,
  'sha256': digest,
};

bool sameVoiceReference(
  Map<String, Object?> metadata,
  Map<String, Object> reference,
) {
  final map = metadata['studioVoice'];
  return map is Map &&
      reference.entries.every((entry) => map[entry.key] == entry.value);
}

Future<Directory?> _voiceRoot(Directory? documents) async {
  final docs = documents ?? await getApplicationDocumentsDirectory();
  final parent = Platform.isWindows
      ? Directory(p.join(docs.path, 'Studio'))
      : docs;
  final root = Directory(p.join(parent.path, 'Discord Voice'));
  for (final folder in [parent, root]) {
    if (await FileSystemEntity.type(folder.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return null;
    }
  }
  return root;
}

// Dart's Windows createTemp formats a uint32 as unpadded hex and may
// fall back to a UUID. Apple adds six alphanumerics. Anchor the full name
// so a recording with a hyphenated ID cannot match just its prefix.
final _game = RegExp(
  r'^Game-([a-zA-Z0-9_-]{1,128})-(?:[a-zA-Z0-9]{6}|[0-9a-fA-F]{1,8}|'
  r'[0-9a-fA-F]{8}(?:-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12})$',
);

Future<_Take?> _mix(Directory dir, int start) async =>
    await _open(File(p.join(dir.path, 'Recovered.wav')), start) ??
    await _open(File(p.join(dir.path, 'Voices.wav')), start);

Future<File> localVoiceForSharing(
  RecordingRecord record, {
  Directory? documents,
}) async {
  final root = await _voiceRoot(documents);
  final takes = <File>[];
  if (root != null) {
    await for (final entry in root.list(followLinks: false)) {
      if (entry is! Directory ||
          _game.firstMatch(p.basename(entry.path))?.group(1) != record.id) {
        continue;
      }
      final take = await _mix(entry, record.startUtc.microsecondsSinceEpoch);
      if (take != null) takes.add(take.file);
    }
  }
  if (takes.isEmpty) {
    throw StateError(
      'No finished Discord audio was saved with this recording on this device.',
    );
  }
  if (takes.length > 1) {
    throw StateError(
      'This recording has multiple calls. Choose an individual mix from Files instead.',
    );
  }
  return takes.single;
}

Future<List<Map<String, Object?>>> momentVoices(
  List<Span> ranges,
  Iterable<RecordingRecord> recordings, {
  Directory? documents,
  Iterable<RemoteFile> shared = const [],
  bool previewOnly = false,
  Future<String> Function(RemoteFile)? download,
  Future<String> Function(RemoteFile)? streamVoice,
}) async {
  if (ranges.isEmpty) return [];
  try {
    final root = await _voiceRoot(documents);
    final localIds = <String>{};
    final starts = {
      for (final r in recordings) r.id: r.startUtc.microsecondsSinceEpoch,
    };
    final candidates = <_Take>[];
    if (root != null) {
      await for (final entity in root.list(followLinks: false)) {
        if (entity is! Directory) continue;
        final match = _game.firstMatch(p.basename(entity.path));
        final start = starts[match?.group(1)];
        if (start == null || !ranges.any((r) => r.end > start)) continue;
        try {
          final take = await _mix(entity, start);
          if (take != null && ranges.any((r) => r.intersect(take) != null)) {
            localIds.add(match!.group(1)!);
            candidates.add(take);
          }
        } on FileSystemException {
          continue;
        }
      }
    }
    // Availability comes from linked metadata. Never fetch call audio just
    // because somebody opened the player.
    final coverage = <Span>[...candidates];
    final remoteSources = <int, RemoteFile>{};
    if (previewOnly || download != null || streamVoice != null) {
      final records = {for (final r in recordings) r.id: r};
      for (final file in shared) {
        final ref = file.metadata['studioVoice'];
        if (ref is! Map || ref['recordingId'] is! String) continue;
        final record = records[ref['recordingId']];
        if (record == null ||
            localIds.contains(record.id) ||
            file.providerId != record.workspaceId ||
            file.metadata['kind'] != 'sharedFile' ||
            file.metadata['displayName'] != 'Voices.wav' ||
            file.metadata['creatorId'] != record.creatorId ||
            file.metadata['schemaVersion'] != 1 ||
            !RegExp(
              r'^shared-files/[a-fA-F0-9-]{36}/Voices[.]wav$',
            ).hasMatch(file.key) ||
            file.bytes <= 44 ||
            file.bytes > 1800000000 ||
            !sameVoiceReference(
              file.metadata,
              voiceReference(record, file.sha256),
            )) {
          continue;
        }
        final start = record.startUtc.microsecondsSinceEpoch;
        if (!ranges.any(
          (r) =>
              r.intersect(
                Span(start, start + (file.bytes - 44) * 1000 ~/ 96),
              ) !=
              null,
        )) {
          continue;
        }
        try {
          if (previewOnly || streamVoice != null) {
            remoteSources[coverage.length] = file;
            coverage.add(Span(start, start + (file.bytes - 44) * 1000 ~/ 96));
            continue;
          }
          final source = File(await download!(file));
          final take = await _open(source, start);
          if (take == null ||
              await source.length() != file.bytes ||
              await sha256File(source) != file.sha256) {
            continue;
          }
          candidates.add(take);
          localIds.add(record.id);
        } on Exception {
          continue;
        } on StateError {
          continue;
        }
      }
    }
    if (previewOnly) {
      if (coverage.isEmpty) return [];
      return [
        for (final s in timelineSlices(ranges, coverage))
          {
            'path': s.source == null ? null : 'available',
            'durationUs': s.length,
            'offsetUs': 0,
          },
      ];
    }
    // During playback open only the takes actually used by this timeline.
    // Exports still verify and analyse every complete overlapping WAV.
    if (streamVoice != null && remoteSources.isNotEmpty) {
      final paths = <int, String>{};
      final rows = <Map<String, Object?>>[];
      for (final slice in timelineSlices(ranges, coverage)) {
        final i = slice.source;
        if (i != null && !paths.containsKey(i)) {
          paths[i] = i < candidates.length
              ? candidates[i].file.path
              : await streamVoice(remoteSources[i]!);
        }
        rows.add({
          'path': paths[i],
          'offsetUs': slice.offset,
          'durationUs': slice.length,
        });
      }
      return rows;
    }
    candidates.sort((a, b) {
      final cmp = b.length.compareTo(a.length);
      return cmp != 0 ? cmp : a.file.path.compareTo(b.file.path);
    });
    final takes = <_Take>[];
    for (final take in candidates) {
      try {
        if (candidates.any(
          (other) => other != take && other.intersect(take) != null,
        )) {
          takes.addAll(await _audible(take, ranges));
        } else {
          takes.add(take);
        }
      } on FileSystemException {
        continue;
      }
    }
    if (takes.isEmpty) return [];
    final slices = timelineSlices(ranges, takes);
    if (slices.length > 4096) {
      throw StateError('Select fewer clips to export voices.');
    }
    return [
      for (final s in slices)
        {
          'path': s.source == null ? null : takes[s.source!].file.path,
          'offsetUs': s.source == null
              ? 0
              : s.offset + takes[s.source!].start - takes[s.source!].origin,
          'durationUs': s.length,
        },
    ];
  } on FileSystemException {
    return [];
  }
}
