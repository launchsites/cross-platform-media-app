import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter/services.dart' show PlatformException;
import 'package:studio_media/studio_media.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';
import 'package:studio_storage/studio_storage.dart';
import 'package:studio_telegram/studio_telegram.dart';
import 'package:uuid/uuid.dart';

/// Produces private local outbox facts after parsing the exact imported bytes.
/// Unsupported files retain ordinary document sharing without transcoding.
final class TelegramVideoInspector {
  TelegramVideoInspector({
    required this.tools,
    bool? useNative,
    this.nativeProbe,
    this.nativeCancel,
    this.probeTimeout = const Duration(seconds: 15),
  }) : useNative = useNative ?? Platform.isIOS {
    if (probeTimeout <= Duration.zero ||
        probeTimeout > const Duration(seconds: 30)) {
      throw ArgumentError('Choose a bounded optional video probe timeout.');
    }
  }

  final MediaToolchain tools;
  final bool useNative;
  final Duration probeTimeout;
  final Future<Map<String, dynamic>> Function(String)? nativeProbe;
  final Future<void> Function(String)? nativeCancel;

  Future<TelegramVideoPresentation?> inspect(
    String path, {
    MediaCancellation? cancellation,
  }) => _inspect(path, cancellation: cancellation);

  /// Called on demand by the upload queue, independently of capture state.
  /// The provider has already hashed the closed segment and matched its row.
  Future<TelegramVideoPresentation?> inspectSegment(
    String path,
    String verifiedSha256,
    CancellationToken transfer,
  ) async {
    transfer.throwIfCancelled();
    final cancellation = MediaCancellation();
    unawaited(transfer.whenCancelled.then((_) => cancellation.cancel()));
    try {
      return await _inspect(
        path,
        cancellation: cancellation,
        segmentDigest: verifiedSha256,
      );
    } on MediaCancelled {
      transfer.throwIfCancelled();
      return null;
    } on PlatformException {
      // Optional native preview support can be unavailable during capture.
      return null;
    }
  }

  Future<TelegramVideoPresentation?> _inspect(
    String path, {
    MediaCancellation? cancellation,
    String? segmentDigest,
  }) async {
    cancellation?.throwIfCancelled();
    final file = File(path);
    if (await FileSystemEntity.type(path, followLinks: false) !=
        FileSystemEntityType.file) {
      return null;
    }
    final before = await file.stat();
    if (before.size <= 0) return null;
    final layout = await const Mp4ContainerProbe().layout(
      file,
      cancellation: cancellation,
    );
    if (layout == null) {
      return null;
    }
    final digest = segmentDigest ?? await _digest(file, cancellation);
    // OBS records a mix plus isolated AAC tracks. Keep the entire recording.
    // Imported shares retain the existing single-track policy.
    final maximumAudioTracks = segmentDigest == null ? 1 : 8;
    try {
      if (segmentDigest == null &&
          await const Mp4ContainerProbe().layout(
                file,
                cancellation: cancellation,
              ) !=
              layout) {
        return null;
      }
      late final int width, height;
      late final double seconds;
      try {
        if (useNative) {
          final info = await _native(path, cancellation);
          final audioCount = info['audioTrackCount'];
          if (info['playable'] != true ||
              info['videoTrackCount'] != 1 ||
              info['videoCodec'] != 'h264' ||
              info['identityVideoTransform'] != true ||
              info['identityVideoGeometry'] != true ||
              audioCount is! int ||
              audioCount < 0 ||
              audioCount > maximumAudioTracks ||
              (audioCount > 0 && info['audioCodec'] != 'aac') ||
              info['width'] is! int ||
              info['height'] is! int ||
              info['durationSeconds'] is! num) {
            return null;
          }
          width = info['width'] as int;
          height = info['height'] as int;
          seconds = (info['durationSeconds'] as num).toDouble();
        } else {
          final bounded = MediaToolchain(
            ffmpegPath: tools.ffmpegPath,
            ffprobePath: tools.ffprobePath,
            timeout: probeTimeout,
          );
          final info = await MediaProbe(
            bounded,
          ).inspect(path, fullDecode: false, cancellation: cancellation);
          if (info.video.length != 1 ||
              info.video.single.codec != 'h264' ||
              info.audio.length > maximumAudioTracks ||
              info.audio.any((s) => s.codec != 'aac')) {
            return null;
          }
          final video = info.video.single;
          // Coded dimensions do not describe a rotated/skewed display. Preserve
          // these originals as documents until display transforms are supported.
          final sideData = video.raw['side_data_list'];
          final tags = video.raw['tags'];
          // Twitch HLS remuxes often omit pixel aspect ratio entirely.
          // Accept the default geometry but reject explicit non-square pixels.
          final ratio = video.raw['sample_aspect_ratio'];
          if ((ratio != null && ratio != '1:1') ||
              (sideData is List && sideData.isNotEmpty) ||
              (tags is Map &&
                  tags.containsKey('rotate') &&
                  num.tryParse('${tags['rotate']}') != 0)) {
            return null;
          }
          width = video.width;
          height = video.height;
          seconds = info.duration.inMicroseconds / 1000000;
          if (info.bytes != before.size || info.sha256 != digest) {
            throw StateError(
              'The video changed while checking it. Choose it again before sharing.',
            );
          }
        }
      } on PlatformException catch (error) {
        if (error.code == 'mediaCancelled') throw const MediaCancelled();
        if (error.code == 'invalidMedia') return null;
        rethrow;
      } on MediaException {
        return null;
      } on TimeoutException {
        return null;
      }
      if (!seconds.isFinite ||
          seconds <= 0 ||
          seconds > 2147483647 ||
          width <= 0 ||
          height <= 0 ||
          width > 16384 ||
          height > 16384) {
        return null;
      }
      return TelegramVideoPresentation(
        sourceBytes: before.size,
        sourceSha256: digest,
        width: width,
        height: height,
        durationSeconds: seconds.ceil(),
        supportsStreaming: layout.fastStart,
      );
    } finally {
      // Once probing has begun, unsupported-media/timeout fallback must not
      // silently publish a source that changed during that check either.
      cancellation?.throwIfCancelled();
      if (await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.file) {
        throw StateError(
          'The video changed while checking it. Choose it again before sharing.',
        );
      }
      final afterDigest = await _digest(file, cancellation);
      final after = await file.stat();
      if (before.size != after.size ||
          before.modified != after.modified ||
          afterDigest != digest) {
        throw StateError(
          'The video changed while checking it. Choose it again before sharing.',
        );
      }
    }
  }

  Future<String> _digest(File file, MediaCancellation? cancellation) async =>
      (await crypto.sha256
              .bind(
                file.openRead().map((chunk) {
                  cancellation?.throwIfCancelled();
                  return chunk;
                }),
              )
              .first)
          .toString();

  Future<Map<String, dynamic>> _native(
    String path,
    MediaCancellation? cancellation,
  ) async {
    cancellation?.throwIfCancelled();
    final aborted = Completer<Map<String, dynamic>>();
    final operationId = const Uuid().v4();
    var cancelled = false;
    Future<void> cancel() async {
      if (cancelled) return;
      cancelled = true;
      try {
        final action = nativeCancel != null
            ? nativeCancel!(operationId)
            : nativeProbe == null
            ? AppleRecordingEngine.cancelFileValidation(operationId)
            : Future<void>.value();
        await action.timeout(const Duration(seconds: 1));
      } catch (_) {
        /* Preserve the original even when native cancellation is already complete. */
      }
    }

    final request = nativeProbe != null
        ? nativeProbe!(path)
        : AppleRecordingEngine.validateFile(path, operationId: operationId);
    final remove = cancellation?.onCancel(() {
      if (!aborted.isCompleted) aborted.completeError(const MediaCancelled());
      unawaited(cancel());
    });
    try {
      return await Future.any([request, aborted.future]).timeout(probeTimeout);
    } on TimeoutException {
      await cancel();
      rethrow;
    } finally {
      remove?.call();
    }
  }
}
