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
        '-ss',
        (position.inMicroseconds / 1000000).toStringAsFixed(6),
        ...safeMediaInputOptions,
        '-i',
        info.path,
        '-map',
        '0:v:0',
        '-an',
        '-frames:v',
        '1',
        '-vf',
        'scale=w=$width:h=-2:force_original_aspect_ratio=decrease',
        '-c:v',
        'png',
        '-f',
        'image2',
        '-update',
        '1',
        image.path,
      ], cancellation: cancellation);
      final data = await image.readAsBytes();
      if (data.length < 24 || !const _PngSignature().matches(data)) {
        throw const MediaException('The video frame could not be decoded.');
      }
      final header = ByteData.sublistView(data);
      final actualWidth = header.getUint32(16), height = header.getUint32(20);
      if (actualWidth < 1 ||
          actualWidth > width ||
          height < 1 ||
          height > 8192) {
        throw const MediaException(
          'The decoded thumbnail has invalid dimensions.',
        );
      }
      cancellation?.throwIfCancelled();
      if (await FileSystemEntity.type(target.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const MediaException('The thumbnail destination already exists.');
      }
      await image.rename(target.path);
      return ThumbnailResult(
        path: target.path,
        width: actualWidth,
        height: height,
        sourceSha256: info.sha256,
        position: position,
      );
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
