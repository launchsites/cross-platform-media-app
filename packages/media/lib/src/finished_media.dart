import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:crypto/crypto.dart' as crypto;

import 'package:path/path.dart' as p;

import 'models.dart';
import 'probe.dart';
import 'toolchain.dart';

final class FinishedMediaPart {
  const FinishedMediaPart({
    required this.path,
    required this.sequence,
    required this.bytes,
    required this.sha256,
    required this.duration,
  });
  final String path;
  final int sequence;
  final int bytes;
  final String sha256;
  final Duration duration;
}

final class FinishedMediaResult {
  const FinishedMediaResult({
    required this.parts,
    required this.segmented,
    required this.manifest,
    this.directory,
    this.reused = false,
  });
  final List<FinishedMediaPart> parts;
  final bool segmented;
  final bool reused;
  final Directory? directory;
  final Map<String, Object?> manifest;
}

/// Splits a finished video at genuine encoded keyframes, with actual packet-size
/// planning and post-mux size verification. It never splits arbitrary project files.
/// A single oversized GOP fails explicitly; this API never silently re-encodes.
final class FinishedMediaSegmenter {
  const FinishedMediaSegmenter(this.tools);
  final MediaToolchain tools;

  Future<FinishedMediaResult> split({
    required String sourcePath,
    required String destinationDirectory,
    int maximumBytes = 1800000000,
    Duration targetDuration = const Duration(minutes: 5),
    MediaCancellation? cancellation,
    void Function(int completedParts, int totalParts)? onProgress,
  }) => _split(
    sourcePath: sourcePath,
    destinationDirectory: destinationDirectory,
    maximumBytes: maximumBytes,
    targetDuration: targetDuration,
    cancellation: cancellation,
    onProgress: onProgress,
  );

  /// Reuses only a complete, owned preparation matching the original bytes and
  /// configuration. Unpublished owned work is safely restarted; originals and
  /// any unowned/corrupt completed directory are preserved.
  Future<FinishedMediaResult> resumeOrSplit({
    required String sourcePath,
    required String destinationDirectory,
    int maximumBytes = 1800000000,
    Duration targetDuration = const Duration(minutes: 5),
    MediaCancellation? cancellation,
    void Function(int completedParts, int totalParts)? onProgress,
  }) async {
    final target = Directory(p.absolute(destinationDirectory));
    final lease = await _FinishedSplitLease.acquire(target);
    try {
      return await _split(
        sourcePath: sourcePath,
        destinationDirectory: target.path,
        maximumBytes: maximumBytes,
        targetDuration: targetDuration,
        cancellation: cancellation,
        onProgress: onProgress,
        resumable: true,
      );
    } finally {
      await lease.close();
    }
  }

  Future<FinishedMediaResult> _split({
    required String sourcePath,
    required String destinationDirectory,
    required int maximumBytes,
    required Duration targetDuration,
    MediaCancellation? cancellation,
    void Function(int completedParts, int totalParts)? onProgress,
    bool resumable = false,
  }) async {
    if (maximumBytes < 65536 ||
        maximumBytes > 2000000000 ||
        targetDuration < const Duration(seconds: 1) ||
        targetDuration > const Duration(hours: 1)) {
      throw ArgumentError(
        'Use a 64 KB–2 GB file limit and 1 second–1 hour target duration.',
      );
    }
    cancellation?.throwIfCancelled();
    final originalStat = await File(sourcePath).stat();
    final probe = MediaProbe(tools);
    final input = await probe.inspect(sourcePath, cancellation: cancellation);
    await probe.validateContinuity(input, cancellation: cancellation);
    final target = Directory(p.absolute(destinationDirectory));
    final descriptor = <String, Object?>{
      'sourcePath': input.path,
      'sourceSha256': input.sha256,
      'sourceBytes': input.bytes,
      'maximumBytes': maximumBytes,
      'targetDurationUs': targetDuration.inMicroseconds,
      'destinationDirectory': target.path,
    };
    final work = File('${target.path}.split-work.json');
    if (resumable) {
      final type = await FileSystemEntity.type(target.path, followLinks: false);
      if (type != FileSystemEntityType.notFound) {
        if (type != FileSystemEntityType.directory)
          throw const MediaException(
            'The saved video preparation has an unsafe destination.',
          );
        final saved = await _reuseCompleted(
          target,
          input,
          descriptor,
          probe,
          cancellation,
          onProgress,
        );
        await _removeCompletedWorkReceipt(work, target, descriptor);
        return saved;
      }
      if (await FileSystemEntity.type(work.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        await _restartOwnedWork(work, target, descriptor, cancellation);
      }
    }
    if (input.bytes <= maximumBytes) {
      final part = FinishedMediaPart(
        path: input.path,
        sequence: 0,
        bytes: input.bytes,
        sha256: input.sha256,
        duration: input.duration,
      );
      return FinishedMediaResult(
        parts: [part],
        segmented: false,
        manifest: {
          'schemaVersion': 1,
          'segmented': false,
          'originalPreserved': true,
          'maximumBytes': maximumBytes,
          'parts': [_partJson(part)],
        },
      );
    }
    if (input.video.single.codec != 'h264' ||
        input.audio.any((audio) => audio.codec != 'aac')) {
      throw const MediaException(
        'This large video needs H.264/AAC conversion before it can be shared in playable parts. Its original file is safe.',
      );
    }
    final cuts = await _plan(input, maximumBytes, targetDuration, cancellation);
    if (cuts.length + 1 > 10000)
      throw const MediaException(
        'This video needs too many tiny parts. Choose a larger file limit or longer parts.',
      );
    if (cuts.isEmpty) {
      throw const MediaException(
        'A keyframe group is too large for this destination. Export a smaller video before sharing.',
      );
    }
    if (await FileSystemEntity.type(target.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw const MediaException(
        'Choose a new folder for the playable video parts.',
      );
    }
    await target.parent.create(recursive: true);
    final nonce = _splitNonce();
    final stage = Directory(
      p.join(target.parent.path, '.finished-video-${nonce.substring(0, 32)}'),
    );
    await stage.create();
    final ownership = <String, Object?>{
      'owner': _splitOwner,
      'schemaVersion': 1,
      'nonce': nonce,
      'request': descriptor,
      'partCount': cuts.length + 1,
    };
    await File(
      p.join(stage.path, _splitMarker),
    ).writeAsString(jsonEncode(ownership), flush: true);
    if (resumable)
      await _writeWork(work, {...ownership, 'stageDirectory': stage.path});
    try {
      await tools.run(tools.ffmpegPath, [
        '-nostdin',
        '-hide_banner',
        '-v',
        'error',
        '-xerror',
        '-n',
        ...safeMediaInputOptions,
        '-i',
        input.path,
        '-map',
        '0',
        '-c',
        'copy',
        '-f',
        'segment',
        '-segment_times',
        cuts.map((time) => time.toStringAsFixed(6)).join(','),
        '-segment_time_delta',
        '0.00001',
        '-segment_start_number',
        '1',
        '-reset_timestamps',
        '1',
        '-segment_format',
        'mp4',
        '-segment_format_options',
        'movflags=+faststart',
        p.join(stage.path, 'Part%03d.mp4'),
      ], cancellation: cancellation);
      final files = await stage
          .list()
          .where(
            (entity) =>
                entity is File &&
                RegExp(r'^Part\d{3,}\.mp4$').hasMatch(p.basename(entity.path)),
          )
          .cast<File>()
          .toList();
      files.sort(
        (a, b) =>
            int.parse(
              RegExp(r'Part([0-9]+)').firstMatch(p.basename(a.path))!.group(1)!,
            ).compareTo(
              int.parse(
                RegExp(
                  r'Part([0-9]+)',
                ).firstMatch(p.basename(b.path))!.group(1)!,
              ),
            ),
      );
      if (files.length != cuts.length + 1) {
        throw const MediaException(
          'The video could not be split at every planned keyframe. Original footage is safe.',
        );
      }
      final parts = <FinishedMediaPart>[];
      final manifestParts = <Map<String, Object?>>[];
      for (var i = 0; i < files.length; i++) {
        cancellation?.throwIfCancelled();
        if (await files[i].length() > maximumBytes) {
          throw const MediaException(
            'A playable part exceeds the destination limit. Export a smaller video or shorter keyframe interval before sharing.',
          );
        }
        final info = await probe.inspect(
          files[i].path,
          cancellation: cancellation,
        );
        final continuity = await probe.validateContinuity(
          info,
          cancellation: cancellation,
        );
        final part = FinishedMediaPart(
          path: p.join(target.path, p.basename(files[i].path)),
          sequence: i,
          bytes: info.bytes,
          sha256: info.sha256,
          duration: info.duration,
        );
        parts.add(part);
        manifestParts.add({
          ..._partJson(part),
          'packetTiming': continuity.toJson(),
        });
        onProgress?.call(i + 1, files.length);
      }
      final sourceStat = await File(input.path).stat();
      if (sourceStat.size != input.bytes ||
          sourceStat.modified != originalStat.modified)
        throw const MediaException(
          'The source video changed during preparation. Try again after it has finished saving.',
        );
      final manifest = <String, Object?>{
        'schemaVersion': 1,
        'segmented': true,
        'originalPreserved': true,
        'method': 'h264-aac-keyframe-stream-copy',
        'maximumBytes': maximumBytes,
        'targetDurationUs': targetDuration.inMicroseconds,
        'ownership': {'owner': _splitOwner, 'schemaVersion': 1, 'nonce': nonce},
        'source': {
          'filename': p.basename(input.path),
          'bytes': input.bytes,
          'sha256': input.sha256,
          'durationUs': input.duration.inMicroseconds,
        },
        'parts': manifestParts,
        'audioNotice':
            'AAC priming/tail behavior depends on the source container. Parts are independently decoded and timestamps checked; sample-exact reconstruction is not claimed.',
      };
      await File(p.join(stage.path, 'Sharing Manifest.json')).writeAsString(
        const JsonEncoder.withIndent('  ').convert(manifest),
        flush: true,
      );
      cancellation?.throwIfCancelled();
      if (await FileSystemEntity.type(target.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const MediaException('The output folder already exists.');
      }
      await stage.rename(target.path);
      if (resumable)
        await _removeCompletedWorkReceipt(work, target, descriptor);
      return FinishedMediaResult(
        parts: List.unmodifiable(parts),
        segmented: true,
        directory: target,
        manifest: manifest,
      );
    } catch (_) {
      if (!resumable && await stage.exists())
        await stage.delete(recursive: true);
      rethrow;
    }
  }

  Future<FinishedMediaResult> _reuseCompleted(
    Directory target,
    MediaInfo original,
    Map<String, Object?> descriptor,
    MediaProbe probe,
    MediaCancellation? cancellation,
    void Function(int, int)? onProgress,
  ) async {
    final ownership = await _readSplitJson(
      File(p.join(target.path, _splitMarker)),
      limit: 32768,
    );
    _checkSplitIdentity(ownership, descriptor);
    final manifest = await _readSplitJson(
      File(p.join(target.path, 'Sharing Manifest.json')),
      limit: 16 * 1024 * 1024,
    );
    final embedded = manifest['ownership'];
    if (manifest['schemaVersion'] != 1 ||
        manifest['segmented'] != true ||
        embedded is! Map ||
        embedded['nonce'] != ownership['nonce'] ||
        manifest['maximumBytes'] != descriptor['maximumBytes'] ||
        manifest['targetDurationUs'] != descriptor['targetDurationUs']) {
      throw const MediaException(
        'The saved video preparation manifest changed. Its files were preserved.',
      );
    }
    final source = manifest['source'];
    if (source is! Map ||
        source['filename'] != p.basename(original.path) ||
        source['sha256'] != original.sha256 ||
        source['bytes'] != original.bytes) {
      throw const MediaException(
        'The saved preparation belongs to different source footage. Its files were preserved.',
      );
    }
    final rawParts = manifest['parts'];
    if (rawParts is! List ||
        rawParts.length < 2 ||
        rawParts.length > 10000 ||
        ownership['partCount'] != rawParts.length)
      throw const MediaException(
        'The saved preparation has missing or invalid parts.',
      );
    final parts = <FinishedMediaPart>[];
    for (var index = 0; index < rawParts.length; index++) {
      cancellation?.throwIfCancelled();
      final raw = rawParts[index];
      final expected = 'Part${(index + 1).toString().padLeft(3, '0')}.mp4';
      if (raw is! Map ||
          raw['sequence'] != index ||
          raw['filename'] != expected ||
          raw['bytes'] is! int ||
          (raw['bytes'] as int) <= 0 ||
          (raw['bytes'] as int) > (descriptor['maximumBytes'] as int) ||
          raw['sha256'] is! String ||
          !RegExp(r'^[a-f0-9]{64}$').hasMatch(raw['sha256'] as String) ||
          raw['durationUs'] is! int ||
          (raw['durationUs'] as int) <= 0) {
        throw const MediaException(
          'The saved preparation has conflicting part metadata. Its files were preserved.',
        );
      }
      final path = p.join(target.path, expected);
      final info = await probe.inspect(path, cancellation: cancellation);
      await probe.validateContinuity(info, cancellation: cancellation);
      if (info.bytes != raw['bytes'] ||
          info.sha256 != raw['sha256'] ||
          (info.duration.inMicroseconds - (raw['durationUs'] as int)).abs() >
              2000 ||
          info.video.single.codec != 'h264' ||
          info.audio.any((audio) => audio.codec != 'aac')) {
        throw const MediaException(
          'A saved video part changed or is incomplete. Its files and the original were preserved.',
        );
      }
      parts.add(
        FinishedMediaPart(
          path: path,
          sequence: index,
          bytes: info.bytes,
          sha256: info.sha256,
          duration: info.duration,
        ),
      );
      onProgress?.call(index + 1, rawParts.length);
    }
    return FinishedMediaResult(
      parts: List.unmodifiable(parts),
      segmented: true,
      directory: target,
      manifest: Map<String, Object?>.from(manifest),
      reused: true,
    );
  }

  Future<void> _restartOwnedWork(
    File work,
    Directory target,
    Map<String, Object?> descriptor,
    MediaCancellation? cancellation,
  ) async {
    final receipt = await _readSplitJson(work, limit: 32768);
    _checkSplitIdentity(receipt, descriptor);
    final path = receipt['stageDirectory'];
    if (path is! String ||
        !p.isAbsolute(path) ||
        !p.equals(p.dirname(path), target.parent.path) ||
        !RegExp(
          r'^\.finished-video-[a-f0-9]{32}$',
        ).hasMatch(p.basename(path)) ||
        p.basename(path) !=
            '.finished-video-${(receipt['nonce'] as String).substring(0, 32)}' ||
        p.isWithin(path, descriptor['sourcePath'] as String) ||
        p.equals(path, descriptor['sourcePath'] as String)) {
      throw const MediaException(
        'The saved preparation has unsafe recovery paths. Nothing was removed.',
      );
    }
    final stage = Directory(path);
    final type = await FileSystemEntity.type(path, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      await work.delete();
      return;
    }
    if (type != FileSystemEntityType.directory)
      throw const MediaException(
        'The preparation folder is linked or unsafe. Nothing was removed.',
      );
    final marker = await _readSplitJson(
      File(p.join(path, _splitMarker)),
      limit: 32768,
    );
    _checkSplitIdentity(marker, descriptor);
    if (marker['nonce'] != receipt['nonce'] ||
        marker['partCount'] != receipt['partCount']) {
      throw const MediaException(
        'The preparation folder belongs to another operation. Nothing was removed.',
      );
    }
    final count = receipt['partCount'];
    if (count is! int || count < 2 || count > 10000)
      throw const MediaException('The preparation recovery record is invalid.');
    final expected = {
      _splitMarker,
      'Sharing Manifest.json',
      for (var index = 1; index <= count; index++)
        'Part${index.toString().padLeft(3, '0')}.mp4',
    };
    final files = await stage.list(followLinks: false).toList();
    for (final entity in files) {
      cancellation?.throwIfCancelled();
      if (await FileSystemEntity.type(entity.path, followLinks: false) !=
              FileSystemEntityType.file ||
          !expected.contains(p.basename(entity.path))) {
        throw const MediaException(
          'The interrupted preparation contains an unowned or linked file. Nothing was removed.',
        );
      }
    }
    // Current source was hashed and fully decoded before this function. It must
    // still be present, so cleanup cannot remove the only surviving media copy.
    final original = File(descriptor['sourcePath'] as String);
    if (await FileSystemEntity.type(original.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await original.length() != descriptor['sourceBytes'] ||
        (await crypto.sha256
                    .bind(
                      original.openRead().map((chunk) {
                        cancellation?.throwIfCancelled();
                        return chunk;
                      }),
                    )
                    .first)
                .toString() !=
            descriptor['sourceSha256']) {
      throw const MediaException(
        'The original video is missing or changed. Recovery parts were retained.',
      );
    }
    for (final entity in files) {
      cancellation?.throwIfCancelled();
      await entity.delete();
    }
    await stage.delete();
    await work.delete();
  }

  Future<List<double>> _plan(
    MediaInfo input,
    int maximumBytes,
    Duration target,
    MediaCancellation? cancellation,
  ) async {
    final videoIndex = input.video.single.index;
    final keyframes = <({double time, int bytesBefore})>[];
    var bytes = 0;
    var invalid = false;
    await tools.run(
      tools.ffprobePath,
      [
        '-v',
        'error',
        ...safeMediaInputOptions,
        '-show_packets',
        '-show_entries',
        'packet=stream_index,pts_time,size,flags',
        '-of',
        'compact=p=0:nk=0',
        input.path,
      ],
      cancellation: cancellation,
      onStdoutLine: (line) {
        final fields = <String, String>{};
        for (final field in line.split('|')) {
          final equal = field.indexOf('=');
          if (equal >= 0)
            fields[field.substring(0, equal)] = field.substring(equal + 1);
        }
        final stream = int.tryParse(fields['stream_index'] ?? '');
        if (stream == null) return;
        final size = int.tryParse(fields['size'] ?? '');
        if (size == null || size < 0) {
          invalid = true;
          return;
        }
        if (stream == videoIndex && (fields['flags'] ?? '').contains('K')) {
          final time = double.tryParse(fields['pts_time'] ?? '');
          if (time == null ||
              !time.isFinite ||
              time < 0 ||
              (keyframes.isNotEmpty && time <= keyframes.last.time)) {
            invalid = true;
            return;
          }
          keyframes.add((time: time, bytesBefore: bytes));
        }
        bytes += size;
      },
    );
    if (invalid || keyframes.isEmpty || keyframes.first.time > 0.1) {
      throw const MediaException(
        'The video has unsupported keyframe timing and cannot be safely split.',
      );
    }
    // Leaves substantial room for MP4 indexes, interleaved audio and mux overhead.
    final budget = (maximumBytes * 0.82).floor();
    final cuts = <double>[];
    var segmentBytes = 0, segmentStart = keyframes.first.time;
    for (var i = 0; i < keyframes.length; i++) {
      final current = keyframes[i];
      final nextBytes = i + 1 < keyframes.length
          ? keyframes[i + 1].bytesBefore
          : bytes;
      final groupBytes = nextBytes - current.bytesBefore;
      if (groupBytes > budget)
        throw const MediaException(
          'A video keyframe group is too large for the file limit. Export a smaller video or shorter keyframe interval.',
        );
      final durationLimit =
          current.time - segmentStart >= target.inMicroseconds / 1000000;
      if (i > 0 && (segmentBytes + groupBytes > budget || durationLimit)) {
        cuts.add(current.time);
        segmentBytes = 0;
        segmentStart = current.time;
      }
      segmentBytes += groupBytes;
    }
    return cuts;
  }
}

Map<String, Object?> _partJson(FinishedMediaPart part) => {
  'sequence': part.sequence,
  'filename': p.basename(part.path),
  'bytes': part.bytes,
  'sha256': part.sha256,
  'durationUs': part.duration.inMicroseconds,
};

const _splitOwner = 'studio-finished-media';
const _splitMarker = '.studio-finished-owner.json';
final _activeSplitTargets = <String>{};
void _checkSplitIdentity(
  Map<String, dynamic> receipt,
  Map<String, Object?> descriptor,
) {
  final request = receipt['request'];
  if (receipt['schemaVersion'] != 1 ||
      receipt['owner'] != _splitOwner ||
      request is! Map ||
      receipt['nonce'] is! String ||
      !RegExp(r'^[a-f0-9]{64}$').hasMatch(receipt['nonce'] as String) ||
      descriptor.entries.any((entry) => request[entry.key] != entry.value)) {
    throw const MediaException(
      'The saved video preparation no longer matches its source or sharing settings. Its files were preserved.',
    );
  }
}

Future<Map<String, dynamic>> _readSplitJson(
  File file, {
  required int limit,
}) async {
  if (await FileSystemEntity.type(file.path, followLinks: false) !=
          FileSystemEntityType.file ||
      await file.length() > limit) {
    throw const MediaException(
      'The saved preparation metadata is missing, linked or invalid. Its files were preserved.',
    );
  }
  try {
    return Map<String, dynamic>.from(
      jsonDecode(await file.readAsString()) as Map,
    );
  } catch (_) {
    throw const MediaException(
      'The saved preparation metadata cannot be read. Its files were preserved.',
    );
  }
}

Future<void> _writeWork(File work, Map<String, Object?> data) async {
  if (await FileSystemEntity.type(work.path, followLinks: false) !=
      FileSystemEntityType.notFound) {
    throw const MediaException(
      'Preparation recovery metadata already exists and was preserved.',
    );
  }
  final temporary = File('${work.path}.new');
  if (await FileSystemEntity.type(temporary.path, followLinks: false) !=
      FileSystemEntityType.notFound) {
    throw const MediaException(
      'Preparation recovery metadata needs review. Existing files were preserved.',
    );
  }
  await temporary.writeAsString(jsonEncode(data), flush: true);
  await temporary.rename(work.path);
}

Future<void> _removeCompletedWorkReceipt(
  File work,
  Directory target,
  Map<String, Object?> descriptor,
) async {
  if (await FileSystemEntity.type(work.path, followLinks: false) ==
      FileSystemEntityType.notFound)
    return;
  final receipt = await _readSplitJson(work, limit: 32768);
  _checkSplitIdentity(receipt, descriptor);
  final marker = await _readSplitJson(
    File(p.join(target.path, _splitMarker)),
    limit: 32768,
  );
  if (receipt['nonce'] != marker['nonce'])
    throw const MediaException(
      'Preparation recovery metadata belongs to another operation and was preserved.',
    );
  await work.delete();
}

String _splitNonce() {
  final random = Random.secure();
  return List.generate(
    32,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

final class _FinishedSplitLease {
  _FinishedSplitLease(this.file, this.key);
  final RandomAccessFile file;
  final String key;
  static Future<_FinishedSplitLease> acquire(Directory target) async {
    final key = target.absolute.path;
    if (!_activeSplitTargets.add(key))
      throw const MediaException('This video preparation is already active.');
    RandomAccessFile? file;
    try {
      await target.parent.create(recursive: true);
      final lock = File('${target.path}.split-lock');
      final type = await FileSystemEntity.type(lock.path, followLinks: false);
      if (type != FileSystemEntityType.notFound &&
          type != FileSystemEntityType.file)
        throw const MediaException('The preparation lock has an unsafe path.');
      file = await lock.open(mode: FileMode.append);
      await file.lock(FileLock.exclusive);
      return _FinishedSplitLease(file, key);
    } catch (_) {
      await file?.close();
      _activeSplitTargets.remove(key);
      rethrow;
    }
  }

  Future<void> close() async {
    try {
      await file.unlock();
    } finally {
      await file.close();
      _activeSplitTargets.remove(key);
    }
  }
}
