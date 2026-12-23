import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import 'models.dart';
import 'probe.dart';
import 'toolchain.dart';

final class ThumbnailResult {
  const ThumbnailResult({
    required this.path,
    required this.width,
    required this.height,
    required this.sourceSha256,
    required this.position,
  });
  final String path;
  final int width;
  final int height;
  final String sourceSha256;
  final Duration position;
}

/// Produces an actual decoded video frame, never a synthetic placeholder.
/// The native Apple adapter must be used on iPadOS (subprocesses are prohibited).
final class MediaThumbnailer {
  const MediaThumbnailer(this.tools);
  final MediaToolchain tools;

  Future<ThumbnailResult> create({
    required String sourcePath,
    required String destinationPath,
    Duration position = const Duration(seconds: 1),
    int width = 640,
    MediaCancellation? cancellation,
  }) async {
    if (width < 64 || width > 1920 || position.isNegative) {
      throw ArgumentError(
        'Thumbnail width must be 64–1920 and position nonnegative.',
      );
    }
    cancellation?.throwIfCancelled();
    final info = await MediaProbe(
      tools,
    ).inspect(sourcePath, cancellation: cancellation, fullDecode: false);
    if (position >= info.duration) {
      throw const MediaException(
        'Choose a thumbnail time inside the recording.',
      );
    }
    final frame = await _writeFrame(
      sourcePath: info.path,
      destinationPath: destinationPath,
      position: position,
      width: width,
      cancellation: cancellation,
    );
    return ThumbnailResult(
      path: frame.path,
      width: frame.width,
      height: frame.height,
      sourceSha256: info.sha256,
      position: position,
    );
  }

  /// Decodes a small disposable Gallery preview without scanning the complete
  /// media file. Presence of this cache file establishes no playback integrity.
  Future<String> createPreview({
    required String sourcePath,
    required String destinationPath,
    Duration position = const Duration(seconds: 2),
    int width = 640,
    MediaCancellation? cancellation,
  }) async {
    if (width < 64 || width > 640 || position.isNegative) {
      throw ArgumentError('Choose a valid Gallery preview position and size.');
    }
    final source = File(sourcePath).absolute;
    if (RegExp(r'[\x00-\x1f\x7f]').hasMatch(source.path) ||
        await FileSystemEntity.type(source.path, followLinks: false) !=
            FileSystemEntityType.file) {
      throw const MediaException('The Gallery preview source is unavailable.');
    }
    final before = await source.stat();
    Future<({String path, int width, int height})> extract(Duration time) =>
        _writeFrame(
          sourcePath: source.path,
          destinationPath: destinationPath,
          position: time,
          width: width,
          squareBounds: true,
          cancellation: cancellation,
          validateSource: () async {
            final after = await source.stat();
            if (after.type != FileSystemEntityType.file ||
                after.size != before.size ||
                after.modified != before.modified ||
                after.changed != before.changed) {
              throw const MediaException('The Gallery preview source changed.');
            }
          },
        );

    try {
      return (await extract(position)).path;
    } on MediaException {
      if (position == Duration.zero) rethrow;
      cancellation?.throwIfCancelled();
      return (await extract(Duration.zero)).path;
    }
  }

  Future<({String path, int width, int height})> _writeFrame({
    required String sourcePath,
    required String destinationPath,
    required Duration position,
    required int width,
    bool squareBounds = false,
    MediaCancellation? cancellation,
    Future<void> Function()? validateSource,
  }) async {
    cancellation?.throwIfCancelled();
    final target = File(p.absolute(destinationPath));
    if (await FileSystemEntity.type(target.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw const MediaException('The thumbnail destination already exists.');
    }
    await target.parent.create(recursive: true);
    final stage = await target.parent.createTemp('.thumbnail-');
    try {
      final image = File(p.join(stage.path, 'frame.png'));
      await tools.run(tools.ffmpegPath, [
        '-nostdin',
        '-hide_banner',
        '-v',
        'error',
        '-xerror',
        '-n',
        '-threads',
        '1',
        '-filter_threads',
        '1',
        '-ss',
        (position.inMicroseconds / 1000000).toStringAsFixed(6),
        if (squareBounds) ...['-max_pixels', '16777216'],
        ...safeMediaInputOptions,
        '-i',
        sourcePath,
        '-map',
        squareBounds ? '0:V:0' : '0:v:0',
        '-an',
        '-frames:v',
        '1',
        '-vf',
        'scale=w=$width:h=${squareBounds ? width : -2}:force_original_aspect_ratio=decrease',
        '-threads',
        '1',
        '-c:v',
        'png',
        '-f',
        'image2',
        '-update',
        '1',
        image.path,
      ], cancellation: cancellation);
      if (!await image.exists()) {
        throw const MediaException('The video frame could not be decoded.');
      }
      final handle = await image.open();
      final Uint8List data;
      try {
        data = await handle.read(24);
      } finally {
        await handle.close();
      }
      if (data.length < 24 || !const _PngSignature().matches(data)) {
        throw const MediaException('The video frame could not be decoded.');
      }
      final header = ByteData.sublistView(data);
      final actualWidth = header.getUint32(16), height = header.getUint32(20);
      if (actualWidth < 1 ||
          actualWidth > width ||
          height < 1 ||
          height > (squareBounds ? width : 8192)) {
        throw const MediaException(
          'The decoded thumbnail has invalid dimensions.',
        );
      }
      await validateSource?.call();
      cancellation?.throwIfCancelled();
      if (await FileSystemEntity.type(target.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const MediaException('The thumbnail destination already exists.');
      }
      await image.rename(target.path);
      return (path: target.path, width: actualWidth, height: height);
    } finally {
      if (await stage.exists()) await stage.delete(recursive: true);
    }
  }
}

final class _PngSignature {
  const _PngSignature();
  bool matches(List<int> data) {
    const signature = [137, 80, 78, 71, 13, 10, 26, 10];
    for (var i = 0; i < signature.length; i++) {
      if (data[i] != signature[i]) return false;
    }
    return true;
  }
}
