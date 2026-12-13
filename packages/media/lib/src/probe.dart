import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart' as crypto;

import 'models.dart';
import 'toolchain.dart';

final class MediaStreamInfo {
  const MediaStreamInfo(this.raw);
  final Map<String, dynamic> raw;
  int get index => raw['index'] as int;
  String get type => raw['codec_type'] as String? ?? '';
  String get codec => raw['codec_name'] as String? ?? '';
  int get width => raw['width'] as int? ?? 0;
  int get height => raw['height'] as int? ?? 0;
  int get sampleRate => int.tryParse('${raw['sample_rate']}') ?? 0;
  double get frameRate {
    final rational = '${raw['r_frame_rate'] ?? raw['avg_frame_rate']}'.split(
      '/',
    );
    if (rational.length != 2) return 0;
    final numerator = double.tryParse(rational[0]) ?? 0;
    final denominator = double.tryParse(rational[1]) ?? 0;
    return denominator == 0 ? 0 : numerator / denominator;
  }

  double? get presentationStartSeconds {
    final value = double.tryParse('${raw['start_time']}');
    return value != null && value.isFinite ? value : null;
  }

  double? get presentationDurationSeconds {
    final direct = double.tryParse('${raw['duration']}');
    if (direct != null && direct.isFinite && direct > 0) return direct;
    final ticks = double.tryParse('${raw['duration_ts']}');
    final base = '${raw['time_base']}'.split('/');
    if (ticks == null || base.length != 2) return null;
    final numerator = double.tryParse(base[0]),
        denominator = double.tryParse(base[1]);
    if (numerator == null || denominator == null || denominator == 0)
      return null;
    final value = ticks * numerator / denominator;
    return value.isFinite && value > 0 ? value : null;
  }

  /// Exact stream-copy compatibility checks, including codec configuration bytes.
  Map<String, dynamic> get signature => {
    for (final key in [
      'codec_type',
      'codec_name',
      'codec_tag_string',
      'profile',
      'level',
      'width',
      'height',
      'pix_fmt',
      'sample_rate',
      'channels',
      'channel_layout',
      'time_base',
      'extradata',
      'color_range',
      'color_space',
      'color_transfer',
      'color_primaries',
    ])
      key: raw[key],
  };
}

final class MediaInfo {
  const MediaInfo({
    required this.path,
    required this.duration,
    required this.streams,
    required this.bytes,
    required this.sha256,
    this.containerName = 'unknown',
  });
  final String path;
  final Duration duration;
  final List<MediaStreamInfo> streams;
  final int bytes;
  final String sha256;

  /// Actual ffprobe format_name, independent of filename/remote declarations.
  final String containerName;

  /// Track presentation duration excludes an AAC/container tail. Unknown stays
  /// null rather than borrowing the container duration or a declared manifest.
  Duration? get videoDuration {
    if (video.length != 1) return null;
    final seconds = video.single.presentationDurationSeconds;
    return seconds == null
        ? null
        : Duration(microseconds: (seconds * 1000000).round());
  }

  Iterable<MediaStreamInfo> get video =>
      streams.where((s) => s.type == 'video');
  Iterable<MediaStreamInfo> get audio =>
      streams.where((s) => s.type == 'audio');
  bool canConcatenate(MediaInfo other) =>
      jsonEncode(streams.map((s) => s.signature).toList()) ==
      jsonEncode(other.streams.map((s) => s.signature).toList());
}

final class MediaProbe {
  const MediaProbe(this.tools);
  final MediaToolchain tools;

  Future<MediaInfo> inspect(
    String path, {
    MediaCancellation? cancellation,
    bool fullDecode = true,
  }) async {
    final file = File(path).absolute;
    if (RegExp(r'[\x00-\x1f\x7f]').hasMatch(file.path)) {
      throw const MediaException(
        'The recording filename contains unsupported control characters.',
      );
    }
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
        FileSystemEntityType.file) {
      throw const MediaException(
        'A recording file is missing or is a symbolic link.',
      );
    }
    final before = await file.stat();
    if (before.size == 0)
      throw const MediaException('The recording file is empty.');
    final text = await tools.run(tools.ffprobePath, [
      '-v',
      'error',
      ...safeMediaInputOptions,
      '-show_streams',
      '-show_format',
      '-show_data',
      '-of',
      'json',
      file.path,
    ], cancellation: cancellation);
    final data = jsonDecode(text) as Map<String, dynamic>;
    final format = data['format'] as Map<String, dynamic>? ?? {};
    final formatNames = '${format['format_name']}'.split(',').toSet();
    if (!formatNames.any({'mov', 'matroska', 'webm', 'wav'}.contains)) {
      throw const MediaException(
        'This file is not a supported self-contained media container.',
      );
    }
    final seconds = double.tryParse('${format['duration']}') ?? 0;
    final streams = (data['streams'] as List<dynamic>? ?? [])
        .map((s) => MediaStreamInfo(s as Map<String, dynamic>))
        .toList();
    if (!seconds.isFinite ||
        seconds <= 0 ||
        streams.where((s) => s.type == 'video').length != 1) {
      throw const MediaException(
        'The recording does not contain a playable video and valid duration.',
      );
    }
    if (streams.any((s) => s.type != 'video' && s.type != 'audio')) {
      throw const MediaException(
        'This recording contains unsupported media streams.',
      );
    }
    if (fullDecode) {
      await tools.run(tools.ffmpegPath, [
        '-nostdin',
        '-hide_banner',
        '-v',
        'error',
        '-xerror',
        '-err_detect',
        'explode',
        '-threads',
        '1',
        '-filter_threads',
        '1',
        ...safeMediaInputOptions,
        '-i',
        file.path,
        '-map',
        '0',
        '-f',
        'null',
        '-',
      ], cancellation: cancellation);
    }
    final digest = await crypto.sha256
        .bind(
          file.openRead().map((chunk) {
            cancellation?.throwIfCancelled();
            return chunk;
          }),
        )
        .first;
    cancellation?.throwIfCancelled();
    final after = await file.stat();
    if (before.size != after.size || before.modified != after.modified) {
      throw const MediaException(
        'The recording is still changing. Wait until it has finished saving.',
      );
    }
    return MediaInfo(
      path: file.path,
      duration: Duration(microseconds: (seconds * 1000000).round()),
      streams: List.unmodifiable(streams),
      bytes: before.size,
      sha256: digest.toString(),
      containerName: '${format['format_name']}',
    );
  }
}

/// Packet timing in decode order. This does not establish cross-device clock
/// accuracy, compensate drift, or prove sample-accurate AAC priming behavior.
final class PacketContinuity {
  const PacketContinuity(this.streams);
  final Map<int, Map<String, Object>> streams;
  Map<String, Object?> toJson() => {
    for (final entry in streams.entries) '${entry.key}': entry.value,
  };
}

extension MediaPacketValidation on MediaProbe {
  Future<PacketContinuity> validateContinuity(
    MediaInfo info, {
    MediaCancellation? cancellation,
  }) async {
    final lastDts = <int, double>{};
    final lastDuration = <int, double?>{};
    final missingDurations = <int, int>{};
    final largestGap = <int, double>{};
    final largestOverlap = <int, double>{};
    final counts = <int, int>{};
    String? problem;
    await tools.run(
      tools.ffprobePath,
      [
        '-v',
        'error',
        ...safeMediaInputOptions,
        '-show_packets',
        '-show_entries',
        'packet=stream_index,dts_time,duration_time,flags',
        '-of',
        'compact=p=0:nk=0',
        info.path,
      ],
      cancellation: cancellation,
      onStdoutLine: (line) {
        final fields = <String, String>{};
        for (final value in line.split('|')) {
          final separator = value.indexOf('=');
          if (separator >= 0)
            fields[value.substring(0, separator)] = value.substring(
              separator + 1,
            );
        }
        final index = int.tryParse(fields['stream_index'] ?? '');
        final dts = double.tryParse(fields['dts_time'] ?? '');
        final duration = double.tryParse(fields['duration_time'] ?? '');
        if (index == null ||
            dts == null ||
            !dts.isFinite ||
            (duration != null && (!duration.isFinite || duration < 0))) {
          // ffprobe can also emit a side-data continuation line.
          if (index != null)
            problem ??= 'A media packet has missing or invalid timing.';
          return;
        }
        final stream = info.streams.where((s) => s.index == index).firstOrNull;
        if (stream == null) {
          problem ??= 'A media packet references an unknown stream.';
          return;
        }
        if (!counts.containsKey(index) &&
            stream.type == 'video' &&
            !(fields['flags'] ?? '').contains('K')) {
          problem ??=
              'The recording does not begin on an independently decodable video frame.';
        }
        counts[index] = (counts[index] ?? 0) + 1;
        if (duration == null || duration == 0) {
          missingDurations[index] = (missingDurations[index] ?? 0) + 1;
        }
        if (lastDts.containsKey(index)) {
          final difference = dts - lastDts[index]!;
          if (difference <= 0)
            problem ??= 'Media timestamps do not advance in decode order.';
          final precedingDuration = lastDuration[index];
          if (precedingDuration != null && precedingDuration > 0) {
            final error = difference - precedingDuration;
            if (error > (largestGap[index] ?? 0)) largestGap[index] = error;
            if (-error > (largestOverlap[index] ?? 0))
              largestOverlap[index] = -error;
            if (difference <= 0)
              problem ??= 'Media timestamps do not advance in decode order.';
            // Container rounding is tolerated; meaningful gaps and overlaps fail.
            // A VFR stream with inconsistent duration metadata is conservatively
            // rejected rather than silently assigned an invented frame cadence.
            final tolerance = stream.type == 'audio'
                ? 0.002
                : 0.002 + lastDuration[index]! * 0.25;
            if (error.abs() > tolerance)
              problem ??=
                  'A recording has an unexpected timing gap or overlap.';
          }
        }
        lastDts[index] = dts;
        lastDuration[index] = duration;
      },
    );
    if (problem != null) throw MediaException(problem!);
    if (info.streams.any((stream) => (counts[stream.index] ?? 0) == 0)) {
      throw const MediaException('A recording contains an empty media track.');
    }
    return PacketContinuity({
      for (final stream in info.streams)
        stream.index: {
          'packets': counts[stream.index]!,
          'packetsWithoutDuration': missingDurations[stream.index] ?? 0,
          'largestGapUs': ((largestGap[stream.index] ?? 0) * 1000000).round(),
          'largestOverlapUs': ((largestOverlap[stream.index] ?? 0) * 1000000)
              .round(),
        },
    });
  }
}
