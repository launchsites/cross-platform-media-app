import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:studio_database/studio_database.dart';
import 'package:studio_media/studio_media.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';

import 'replay_fingerprint.dart';
import 'stream_import_service.dart';

const _second = Duration.microsecondsPerSecond;
const _window = 60 * _second;
const _sampleLimit = 60 * 8000;
typedef _Window = ({String path, int sourceUs, int startUs});
typedef _Pcm = ({Int16List samples, int startUs});

bool _aligning = false;

/// Compare against local footage only. Preserve the supplied time if there
/// isn't conclusive evidence or another import already owns the decoder.
Future<DateTime> alignReplay(
  StreamImport item,
  List<RecordingRecord> recordings,
  List<SegmentRecord> Function(String) segments,
  MediaToolchain tools, {
  void Function(bool matched)? onMatch,
}) async {
  int? correction;
  if (!_aligning &&
      item.durationSeconds >= 120 &&
      item.durationSeconds <= 86400) {
    _aligning = true;
    try {
      final result = await _match(item, recordings, segments, tools);
      if (result != null && result.abs() <= _window) correction = result;
    } on Exception {
      // Matching is optional. A decoder failure must never block import.
    } on StateError {
      // A reference may have disappeared while preparing the import.
    } on ArgumentError {
      // Unusable timestamp or sample data.
    } finally {
      _aligning = false;
    }
  }
  onMatch?.call(correction != null);
  if (correction == null || correction.abs() < 20000) return item.recordedUtc;
  return item.recordedUtc.add(Duration(microseconds: correction));
}

Future<int?> _match(
  StreamImport item,
  List<RecordingRecord> recordings,
  List<SegmentRecord> Function(String) segments,
  MediaToolchain tools,
) async {
  final origin = item.recordedUtc.microsecondsSinceEpoch;
  final durationUs = item.durationSeconds * _second;
  final lower = origin - _window;
  final upper = origin + durationUs + _window;
  final available = <_Window>[];
  for (final recording in recordings) {
    final start = recording.startUtc.microsecondsSinceEpoch;
    if (start >= upper ||
        (recording.endUtc?.microsecondsSinceEpoch ?? upper) <= lower) {
      continue;
    }
    for (final part in segments(recording.id)) {
      final first = start + part.startOffsetUs;
      final last = math.min<int>(upper, start + part.endOffsetUs);
      final from = math.max<int>(lower, first);
      if (last - from < _window ||
          part.sha256 == item.sha256 ||
          part.path == item.path ||
          !await _localFile(part.path)) {
        continue;
      }
      for (var t = from; t + _window <= last; t += _window) {
        available.add((path: part.path, sourceUs: first, startUs: t));
      }
    }
  }
  available.sort((a, b) => a.startUs.compareTo(b.startUs));
  final windows = <_Window>[];
  for (final w in available) {
    if (windows.isEmpty || w.startUs - windows.last.startUs >= _window) {
      windows.add(w);
    }
  }
  if (windows.length < 2 || !await _localFile(item.path)) return null;
  final count = math.min(8, windows.length);
  final decoder = MediaToolchain(
    ffmpegPath: tools.ffmpegPath,
    timeout: tools.timeout < const Duration(seconds: 8)
        ? tools.timeout
        : const Duration(seconds: 8),
  );
  final scratch = Platform.isIOS
      ? null
      : await Directory.systemTemp.createTemp('replay-');
  try {
    var index = ReplayFingerprint();
    final elapsed = Stopwatch()..start();
    final cache = <int, _Pcm?>{};
    for (var i = 0; i < count; i++) {
      if (elapsed.elapsed.inSeconds >= 30) break;
      final w = windows[(i * (windows.length - 1) / (count - 1)).round()];
      final ref = await _decode(
        decoder,
        scratch,
        w.path,
        w.sourceUs,
        w.startUs - w.sourceUs,
      );
      if (ref == null) continue;
      final candidates = <_Pcm>[];
      for (final shift in [-_window, 0, _window]) {
        if (elapsed.elapsed.inSeconds >= 30) break;
        final relative = w.startUs - origin + shift;
        if (relative + _window <= 0 || relative >= durationUs) continue;
        final offset = math.max(0, relative);
        if (!cache.containsKey(offset)) {
          if (cache.length >= 3) cache.remove(cache.keys.first);
          cache[offset] = await _decode(
            decoder,
            scratch,
            item.path,
            origin,
            offset,
          );
        }
        final pcm = cache[offset];
        if (pcm != null) candidates.add(pcm);
      }
      if (candidates.isNotEmpty) {
        index = await _accumulate(index, ref, candidates);
      }
    }
    return await _correction(index);
  } finally {
    if (scratch != null) {
      try {
        await scratch.delete(recursive: true);
      } on FileSystemException {
        // Temporary files only. Do not invalidate an otherwise good match.
      }
    }
  }
}

Future<bool> _localFile(String path) async =>
    await FileSystemEntity.type(path, followLinks: false) ==
    FileSystemEntityType.file;

// Separate functions prevent the isolate closure from capturing the database,
// platform channel, temp directory or other decoded windows.
Future<ReplayFingerprint> _accumulate(
  ReplayFingerprint index,
  _Pcm ref,
  List<_Pcm> candidates,
) => Isolate.run(() {
  for (final c in candidates) {
    index.add(ref.samples, ref.startUs, c.samples, c.startUs);
  }
  return index;
});

Future<int?> _correction(ReplayFingerprint index) =>
    Isolate.run(index.correctionUs);

Future<_Pcm?> _decode(
  MediaToolchain tools,
  Directory? scratch,
  String path,
  int sourceUs,
  int offsetUs,
) async {
  try {
    if (Platform.isIOS) {
      final (data, actual) = await AppleRecordingEngine.audioSamples(
        path,
        offsetUs / _second,
      );
      if (!actual.isFinite || data.isEmpty || data.length > _sampleLimit) {
        return null;
      }
      final samples = Int16List(data.length);
      for (var i = 0; i < data.length; i++) {
        samples[i] = (data[i] * 32768).round().clamp(-32768, 32767);
      }
      return (samples: samples, startUs: sourceUs + (actual * _second).round());
    }
    final output = File('${scratch!.path}/sample.pcm');
    await tools.run(tools.ffmpegPath, [
      '-nostdin',
      '-loglevel',
      'error',
      '-y',
      ...safeMediaInputOptions,
      '-ss',
      (offsetUs / _second).toStringAsFixed(6),
      '-i',
      File(path).absolute.path,
      '-t',
      '60',
      '-map',
      '0:a:0',
      '-vn',
      '-ac',
      '1',
      '-ar',
      '8000',
      '-f',
      's16le',
      '-c:a',
      'pcm_s16le',
      output.path,
    ]);
    final size = await output.length();
    if (size == 0 || size.isOdd || size > 2 * _sampleLimit) return null;
    return (
      samples: Int16List.sublistView(await output.readAsBytes()),
      startUs: sourceUs + offsetUs,
    );
  } on Exception {
    return null;
  } on StateError {
    return null;
  }
}
