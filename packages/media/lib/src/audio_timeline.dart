import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:path/path.dart' as p;

import 'models.dart';
import 'clock_correction.dart';
import 'toolchain.dart';

final class PcmTimelineSegment {
  const PcmTimelineSegment({
    required this.path,
    required this.videoStartSeconds,
    required this.videoDurationSeconds,
  });
  final String path;

  /// Source track presentation time, before container/CLI timestamp rebasing.
  final double videoStartSeconds;

  /// Actual video-track duration, excluding an AAC container tail.
  final double videoDurationSeconds;
}

final class PcmTimelineResult {
  const PcmTimelineResult({
    required this.path,
    required this.sampleFrames,
    required this.sampleRate,
    required this.channelCount,
    required this.sha256,
    required this.leadingSilenceFrames,
    required this.interSegmentSilenceFrames,
    required this.trimmedOverlapFrames,
    this.timeScale = 1,
    this.realizedTimeScale = 1,
    this.resamplingErrorPpm = 0,
  });
  final String path;
  final int sampleFrames, sampleRate, channelCount;
  final String sha256;
  final double timeScale, realizedTimeScale, resamplingErrorPpm;
  final int leadingSilenceFrames,
      interSegmentSilenceFrames,
      trimmedOverlapFrames;
  Map<String, Object?> toJson() => {
    'method': 'decoded-pcm-placed-by-presentation-timestamps',
    'sampleFrames': sampleFrames,
    'sampleRate': sampleRate,
    'channels': channelCount,
    'sha256': sha256,
    'leadingSilenceFrames': leadingSilenceFrames,
    'interSegmentSilenceFrames': interSegmentSilenceFrames,
    'trimmedOverlapFrames': trimmedOverlapFrames,
    'encoding': 'pcm_s16le',
    'timestampGapFilling': true,
    'timeStretching': realizedTimeScale != 1,
    'timeScale': timeScale,
    'realizedTimeScale': realizedTimeScale,
    'resamplingErrorPpm': resamplingErrorPpm,
    'resamplingMethod': timeScale == 1
        ? 'none'
        : 'ffmpeg-libswresample-rational-clock-correction',
    'sampleIdentityClaim': false,
  };
}

/// Decodes original AAC tracks directly, preserving their PTS relationships.
/// AAC packet tails can cross a video keyframe boundary: they are carried into
/// the next segment's timeline rather than discarded at every boundary. Final
/// PCM has an exact sample count for the requested common video timeline; that
/// does not claim the source container's timestamps are sample-accurate.
final class PcmTimelineExporter {
  const PcmTimelineExporter(this.tools);
  final MediaToolchain tools;

  Future<PcmTimelineResult> extract({
    required List<PcmTimelineSegment> segments,
    required int audioStreamIndex,
    required int sampleRate,
    required int channelCount,
    required String destinationPath,
    Duration leadingSilence = Duration.zero,
    double timeScale = 1,
    MediaCancellation? cancellation,
    void Function(int completedSegments, int totalSegments)? onProgress,
  }) async {
    if (!timeScale.isFinite || timeScale < .999 || timeScale > 1.001) {
      throw ArgumentError(
        'Clock correction must be a finite bounded duration scale.',
      );
    }
    if (timeScale != 1)
      return _retimed(
        segments: segments,
        audioStreamIndex: audioStreamIndex,
        sampleRate: sampleRate,
        channelCount: channelCount,
        destinationPath: destinationPath,
        leadingSilence: leadingSilence,
        timeScale: timeScale,
        cancellation: cancellation,
        onProgress: onProgress,
      );
    if (segments.isEmpty ||
        segments.length > 4096 ||
        audioStreamIndex < 0 ||
        sampleRate < 8000 ||
        sampleRate > 96000 ||
        channelCount < 1 ||
        channelCount > 2 ||
        leadingSilence.isNegative ||
        segments.any(
          (part) =>
              !part.videoStartSeconds.isFinite ||
              !part.videoDurationSeconds.isFinite ||
              part.videoDurationSeconds <= 0,
        )) {
      throw ArgumentError(
        'Valid source video ranges, audio track and mono/stereo sample rate are required.',
      );
    }
    cancellation?.throwIfCancelled();
    final leadingFrames = (leadingSilence.inMicroseconds / 1000000 * sampleRate)
        .round();
    final contentSeconds = segments.fold(
      0.0,
      (total, part) => total + part.videoDurationSeconds,
    );
    final totalFrames = leadingFrames + (contentSeconds * sampleRate).round();
    final bytesPerFrame = channelCount * 2;
    final dataBytes = totalFrames * bytesPerFrame;
    if (totalFrames <= 0 || dataBytes > 0xffffffff - 36) {
      throw const MediaException(
        'This audio exceeds the WAV size limit. Prepare a shorter recording.',
      );
    }
    final target = File(p.absolute(destinationPath));
    if (await FileSystemEntity.type(target.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw const MediaException('The audio destination already exists.');
    }
    await target.parent.create(recursive: true);
    final stage = await target.parent.createTemp('.pcm-timeline-');
    RandomAccessFile? wave;
    try {
      final output = File(p.join(stage.path, 'timeline.wav'));
      wave = await output.open(mode: FileMode.write);
      await wave.writeFrom(_header(sampleRate, channelCount, dataBytes));
      // A new, truncated data region reads as zeros. Filled portions are later
      // overwritten with actual decoded PCM; original media is never modified.
      await wave.truncate(44 + dataBytes);
      var writtenUntil = leadingFrames;
      var silenceFrames = 0, trimmedFrames = 0;
      var elapsed = 0.0;
      for (var index = 0; index < segments.length; index++) {
        cancellation?.throwIfCancelled();
        final part = segments[index];
        final source = File(p.absolute(part.path));
        if (RegExp(r'[\x00-\x1f\x7f]').hasMatch(source.path) ||
            await FileSystemEntity.type(source.path, followLinks: false) !=
                FileSystemEntityType.file) {
          throw const MediaException(
            'A recording audio source is missing or is a symbolic link.',
          );
        }
        final initial = await source.stat();
        final segmentStart = leadingFrames + (elapsed * sampleRate).round();
        final remaining = totalFrames - segmentStart;
        final firstPts = await _firstAudioPts(
          source.path,
          audioStreamIndex,
          cancellation,
        );
        final firstLocalFrame = math.max(
          0,
          ((firstPts - part.videoStartSeconds) * sampleRate).round(),
        );
        final raw = File(p.join(stage.path, 'part-$index.pcm'));
        final sourceStart = part.videoStartSeconds.toStringAsFixed(9);
        // async=1 performs hard filling/trimming only. max_soft_comp=0 forbids
        // time-stretching. A sample-sized threshold retains timestamp gaps.
        final filter =
            'asetpts=PTS-($sourceStart)/TB,'
            'aresample=$sampleRate:async=1:first_pts=0:min_hard_comp=${(1 / sampleRate).toStringAsFixed(12)}:max_soft_comp=0,'
            'atrim=end_sample=$remaining';
        await tools.run(tools.ffmpegPath, [
          '-nostdin',
          '-hide_banner',
          '-v',
          'error',
          '-xerror',
          '-n',
          '-copyts',
          ...safeMediaInputOptions,
          '-i',
          source.path,
          '-map',
          '0:a:$audioStreamIndex',
          '-vn',
          '-af',
          filter,
          '-ac',
          '$channelCount',
          '-ar',
          '$sampleRate',
          '-c:a',
          'pcm_s16le',
          '-f',
          's16le',
          raw.path,
        ], cancellation: cancellation);
        final length = await raw.length();
        if (length % bytesPerFrame != 0 || length > remaining * bytesPerFrame) {
          throw const MediaException(
            'Decoded audio has an unexpected sample count.',
          );
        }
        final decodedFrames = length ~/ bytesPerFrame;
        final firstActual = math.min(
          totalFrames,
          segmentStart + firstLocalFrame,
        );
        final writeStart = math.max(writtenUntil, firstActual);
        final skipFrames = math.max(0, writeStart - segmentStart);
        final count = math.min(
          decodedFrames - skipFrames,
          totalFrames - writeStart,
        );
        trimmedFrames += math.max(0, writtenUntil - firstActual);
        if (count > 0) {
          if (writeStart > writtenUntil)
            silenceFrames += writeStart - writtenUntil;
          await wave.setPosition(44 + writeStart * bytesPerFrame);
          final input = await raw.open();
          try {
            await input.setPosition(skipFrames * bytesPerFrame);
            var remainingBytes = count * bytesPerFrame;
            while (remainingBytes > 0) {
              cancellation?.throwIfCancelled();
              final bytes = await input.read(
                math.min(remainingBytes, 1024 * 1024),
              );
              if (bytes.isEmpty)
                throw const MediaException('Decoded audio ended unexpectedly.');
              await wave.writeFrom(bytes);
              remainingBytes -= bytes.length;
            }
          } finally {
            await input.close();
          }
          writtenUntil = writeStart + count;
        }
        final finalStat = await source.stat();
        if (initial.size != finalStat.size ||
            initial.modified != finalStat.modified) {
          throw const MediaException(
            'A recording changed during audio preparation. Wait until it finishes saving.',
          );
        }
        await raw.delete();
        elapsed += part.videoDurationSeconds;
        onProgress?.call(index + 1, segments.length);
      }
      if (writtenUntil <= leadingFrames) {
        throw const MediaException(
          'This track contains no usable audio for the selected video timeline.',
        );
      }
      if (writtenUntil < totalFrames)
        silenceFrames += totalFrames - writtenUntil;
      await wave.flush();
      await wave.close();
      wave = null;
      final probe =
          jsonDecode(
                await tools.run(tools.ffprobePath, [
                  '-v',
                  'error',
                  ...safeMediaInputOptions,
                  '-show_streams',
                  '-of',
                  'json',
                  output.path,
                ], cancellation: cancellation),
              )
              as Map<String, dynamic>;
      final streams = probe['streams'] as List<dynamic>? ?? [];
      if (streams.length != 1 ||
          streams.single['codec_name'] != 'pcm_s16le' ||
          int.tryParse('${streams.single['duration_ts']}') != totalFrames ||
          int.tryParse('${streams.single['sample_rate']}') != sampleRate ||
          streams.single['channels'] != channelCount ||
          await output.length() != 44 + dataBytes) {
        throw const MediaException(
          'The prepared audio did not pass its exact sample-count check.',
        );
      }
      final digest = (await crypto.sha256.bind(output.openRead()).first)
          .toString();
      cancellation?.throwIfCancelled();
      if (await FileSystemEntity.type(target.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const MediaException('The audio destination already exists.');
      }
      await output.rename(target.path);
      return PcmTimelineResult(
        path: target.path,
        sampleFrames: totalFrames,
        sampleRate: sampleRate,
        channelCount: channelCount,
        sha256: digest,
        leadingSilenceFrames: leadingFrames,
        interSegmentSilenceFrames: silenceFrames,
        trimmedOverlapFrames: trimmedFrames,
      );
    } finally {
      await wave?.close();
      if (await stage.exists()) await stage.delete(recursive: true);
    }
  }

  Future<PcmTimelineResult> _retimed({
    required List<PcmTimelineSegment> segments,
    required int audioStreamIndex,
    required int sampleRate,
    required int channelCount,
    required String destinationPath,
    required Duration leadingSilence,
    required double timeScale,
    MediaCancellation? cancellation,
    void Function(int, int)? onProgress,
  }) async {
    final target = File(p.absolute(destinationPath));
    if (await FileSystemEntity.type(target.path, followLinks: false) !=
        FileSystemEntityType.notFound) {
      throw const MediaException('The audio destination already exists.');
    }
    await target.parent.create(recursive: true);
    final stage = await target.parent.createTemp('.pcm-retiming-');
    try {
      final source = await extract(
        segments: segments,
        audioStreamIndex: audioStreamIndex,
        sampleRate: sampleRate,
        channelCount: channelCount,
        destinationPath: p.join(stage.path, 'source.wav'),
        cancellation: cancellation,
        onProgress: onProgress,
      );
      final prefixFrames =
          (leadingSilence.inMicroseconds / 1000000 * sampleRate).round();
      final contentFrames = (source.sampleFrames * timeScale).round();
      final totalFrames = contentFrames + prefixFrames;
      if (leadingSilence.isNegative ||
          totalFrames * channelCount * 2 > 0xffffffff - 4096) {
        throw const MediaException(
          'The corrected audio exceeds the WAV size limit.',
        );
      }
      final output = File(p.join(stage.path, 'corrected.wav'));
      final plan = ClockResamplingPlan.forScale(sampleRate, timeScale);
      final resampling = [
        if (plan.inputRate != sampleRate) 'aresample=${plan.inputRate}',
        'asetrate=${plan.interpretedRate}',
        'aresample=$sampleRate',
        'apad=whole_len=$contentFrames',
        'atrim=end_sample=$contentFrames',
        'adelay=${prefixFrames}S:all=1',
      ].join(',');
      await tools.run(tools.ffmpegPath, [
        '-nostdin',
        '-hide_banner',
        '-v',
        'error',
        '-xerror',
        '-n',
        ...safeMediaInputOptions,
        '-i',
        source.path,
        '-map',
        '0:a:0',
        '-vn',
        '-af',
        resampling,
        '-ar',
        '$sampleRate',
        '-ac',
        '$channelCount',
        '-c:a',
        'pcm_s16le',
        output.path,
      ], cancellation: cancellation);
      final data =
          jsonDecode(
                await tools.run(tools.ffprobePath, [
                  '-v',
                  'error',
                  ...safeMediaInputOptions,
                  '-show_streams',
                  '-of',
                  'json',
                  output.path,
                ], cancellation: cancellation),
              )
              as Map<String, dynamic>;
      final stream = (data['streams'] as List).single as Map;
      if (stream['codec_name'] != 'pcm_s16le' ||
          int.tryParse('${stream['duration_ts']}') != totalFrames ||
          int.tryParse('${stream['sample_rate']}') != sampleRate ||
          stream['channels'] != channelCount) {
        throw const MediaException(
          'Corrected audio failed its exact sample-count check.',
        );
      }
      final digest = (await crypto.sha256.bind(output.openRead()).first)
          .toString();
      cancellation?.throwIfCancelled();
      if (await FileSystemEntity.type(target.path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw const MediaException('The audio destination already exists.');
      }
      await output.rename(target.path);
      return PcmTimelineResult(
        path: target.path,
        sampleFrames: totalFrames,
        sampleRate: sampleRate,
        channelCount: channelCount,
        sha256: digest,
        leadingSilenceFrames: prefixFrames,
        interSegmentSilenceFrames:
            (source.interSegmentSilenceFrames * timeScale).round(),
        trimmedOverlapFrames: source.trimmedOverlapFrames,
        timeScale: timeScale,
        realizedTimeScale: plan.realizedScale,
        resamplingErrorPpm: plan.ratioErrorPpm,
      );
    } finally {
      if (await stage.exists()) await stage.delete(recursive: true);
    }
  }

  Future<double> _firstAudioPts(
    String path,
    int index,
    MediaCancellation? cancellation,
  ) async {
    double? first;
    await tools.run(
      tools.ffprobePath,
      [
        '-v',
        'error',
        ...safeMediaInputOptions,
        '-select_streams',
        'a:$index',
        '-show_frames',
        '-show_entries',
        'frame=pts_time,best_effort_timestamp_time',
        '-of',
        'compact=p=0:nk=0',
        path,
      ],
      cancellation: cancellation,
      onStdoutLine: (line) {
        if (first != null) return;
        for (final field in line.split('|')) {
          final equal = field.indexOf('=');
          if (equal < 0) continue;
          final key = field.substring(0, equal);
          if (key == 'pts_time' || key == 'best_effort_timestamp_time') {
            final value = double.tryParse(field.substring(equal + 1));
            if (value != null && value.isFinite) {
              first = value;
              break;
            }
          }
        }
      },
    );
    if (first == null)
      throw const MediaException(
        'This recording has no decodable samples in the selected audio track.',
      );
    return first!;
  }
}

Uint8List _header(int rate, int channels, int dataBytes) {
  final data = ByteData(44);
  void ascii(int position, String text) {
    for (var i = 0; i < text.length; i++)
      data.setUint8(position + i, text.codeUnitAt(i));
  }

  ascii(0, 'RIFF');
  data.setUint32(4, 36 + dataBytes, Endian.little);
  ascii(8, 'WAVE');
  ascii(12, 'fmt ');
  data.setUint32(16, 16, Endian.little);
  data.setUint16(20, 1, Endian.little);
  data.setUint16(22, channels, Endian.little);
  data.setUint32(24, rate, Endian.little);
  data.setUint32(28, rate * channels * 2, Endian.little);
  data.setUint16(32, channels * 2, Endian.little);
  data.setUint16(34, 16, Endian.little);
  ascii(36, 'data');
  data.setUint32(40, dataBytes, Endian.little);
  return data.buffer.asUint8List();
}
