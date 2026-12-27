import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

const _channel = MethodChannel('studio.scrub/frames');
const _limit = 4 * 1024 * 1024;

ByteData _integer(int value) => ByteData(4)..setUint32(0, value, Endian.little);

/// Generate previews only from a finished, validated local part. Callers
/// serialize this optional job behind recording and foreground playback.
Future<void> generateScrubPack(
  File source,
  File output,
  Duration duration,
  bool Function() cancelled, {
  String? ffmpegPath,
  bool Function()? recording,
}) async {
  if (duration <= Duration.zero ||
      duration > const Duration(minutes: 10) ||
      !source.isAbsolute ||
      !output.isAbsolute ||
      await FileSystemEntity.type(source.path, followLinks: false) !=
          FileSystemEntityType.file) {
    throw ArgumentError(
      'Choose a closed recording part up to ten minutes long.',
    );
  }
  final watch = Stopwatch()..start();
  bool stop() => cancelled() || watch.elapsed > const Duration(minutes: 8);
  void check() {
    if (stop()) throw StateError('Preview preparation stopped.');
  }

  check();
  final seconds = (duration.inMicroseconds + 999999) ~/ 1000000;
  final frames = <Uint8List>[];
  var stride = 1;
  var size = 16;
  void add(int second, Uint8List jpeg) {
    check();
    if (second % stride != 0) return;
    if (jpeg.length < 4 ||
        jpeg.length > 65536 ||
        jpeg[0] != 255 ||
        jpeg[1] != 216 ||
        jpeg[jpeg.length - 2] != 255 ||
        jpeg.last != 217) {
      throw const FormatException('Invalid preview frame.');
    }
    frames.add(jpeg);
    size += 4 + jpeg.length;
    if (size > _limit) {
      stride *= 2;
      final kept = [for (var i = 0; i < frames.length; i += 2) frames[i]];
      frames
        ..clear()
        ..addAll(kept);
      size = frames.fold<int>(16, (n, frame) => n + 4 + frame.length);
    }
  }

  if (Platform.isIOS) {
    try {
      for (var i = 0; i < seconds; i++) {
        if (i % stride != 0) continue;
        if (recording?.call() == true) {
          await Future<void>.delayed(const Duration(milliseconds: 150));
        }
        check();
        final data = await _channel
            .invokeMethod<Uint8List>('frame', {
              'path': source.path,
              'second': i,
            })
            .timeout(const Duration(seconds: 12));
        if (data == null) {
          if (i == seconds - 1 && frames.isNotEmpty) break;
          throw StateError('Could not read a video preview.');
        }
        add(i, data);
      }
    } finally {
      await _channel.invokeMethod<void>('close');
    }
  } else if (Platform.isWindows || ffmpegPath != null) {
    final tool =
        ffmpegPath ??
        p.join(p.dirname(Platform.resolvedExecutable), 'tools', 'ffmpeg.exe');
    if (!p.isAbsolute(tool) || !await File(tool).exists()) {
      throw StateError('Preview encoder unavailable.');
    }
    await _encode(tool, source.path, seconds, stop, add);
  } else {
    throw UnsupportedError('Preview generation unavailable.');
  }
  check();
  if (size > _limit || frames.isEmpty) throw StateError('Preview incomplete.');
  final bytes = BytesBuilder(copy: false)
    ..add('STUPREV1'.codeUnits)
    ..add(_integer(stride * 1000).buffer.asUint8List())
    ..add(_integer(frames.length).buffer.asUint8List());
  for (final frame in frames) {
    bytes
      ..add(_integer(frame.length).buffer.asUint8List())
      ..add(frame);
  }
  await output.create(exclusive: true);
  try {
    await output.writeAsBytes(bytes.takeBytes(), flush: true);
    check();
  } catch (_) {
    await output.delete();
    rethrow;
  }
}

/// Decode one small frame from a closed local part without creating a
/// persistent thumbnail per seek. The caller serializes requests.
Future<Uint8List?> desktopPreviewFrame(
  String tool,
  File source,
  Duration at,
  bool Function() current,
) async {
  if (!current() ||
      at.isNegative ||
      !source.isAbsolute ||
      !p.isAbsolute(tool)) {
    return null;
  }
  try {
    if (await FileSystemEntity.type(source.path, followLinks: false) !=
            FileSystemEntityType.file ||
        !current()) {
      return null;
    }
    final timer = Stopwatch()..start();
    Uint8List? result;
    await _encode(
      tool,
      source.path,
      1,
      () => !current() || timer.elapsed > const Duration(seconds: 4),
      (_, bytes) => result = bytes,
      at: at,
    );
    return current() ? result : null;
  } on Exception {
    return null;
  } on StateError {
    return null;
  }
}

// Restrict input to local movie containers. One decoder thread, one encoder
// thread and a single frame in the pipe keep optional work small.
Future<void> _encode(
  String tool,
  String path,
  int seconds,
  bool Function() stop,
  void Function(int, Uint8List) add, {
  Duration? at,
}) async {
  final job = await Process.start(tool, [
    '-nostdin',
    '-hide_banner',
    '-loglevel',
    'error',
    '-threads',
    '1',
    '-filter_threads',
    '1',
    '-protocol_whitelist',
    'file',
    '-f',
    'mov',
    if (at != null) ...[
      '-ss',
      (at.inMicroseconds / 1000000).toStringAsFixed(6),
    ],
    '-i',
    path,
    '-map',
    '0:v:0',
    '-an',
    '-sn',
    '-dn',
    '-vf',
    if (at != null)
      'scale=192:108:force_original_aspect_ratio=decrease:force_divisible_by=2'
    else
      'fps=1:start_time=0:round=up,scale=192:108:force_original_aspect_ratio=decrease:force_divisible_by=2',
    '-frames:v',
    '$seconds',
    '-threads',
    '1',
    '-c:v',
    'mjpeg',
    '-q:v',
    '6',
    '-f',
    'image2pipe',
    'pipe:1',
  ]);
  final errors = job.stderr.drain<void>();
  final monitor = Timer.periodic(const Duration(milliseconds: 250), (_) {
    if (stop()) job.kill();
  });
  var index = 0;
  final frame = Uint8List(65536);
  var length = 0;
  try {
    await for (final chunk in job.stdout) {
      for (final byte in chunk) {
        if (length >= frame.length) {
          throw const FormatException('Oversized preview.');
        }
        frame[length++] = byte;
        if (byte == 217 && length >= 2 && frame[length - 2] == 255) {
          add(index++, frame.sublist(0, length));
          length = 0;
        }
      }
    }
    if (await job.exitCode != 0 || length != 0 || index < seconds - 1) {
      throw StateError('Preview encoding failed.');
    }
  } finally {
    monitor.cancel();
    job.kill();
    await errors;
  }
}
