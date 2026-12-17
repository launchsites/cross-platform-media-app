import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart' as crypto;
import 'package:path/path.dart' as p;

import 'audio_timeline.dart';
import 'export_recovery.dart';
import 'models.dart';
import 'probe.dart';
import 'toolchain.dart';

/// Reconstructs closed segments and prepares actual media on a common timeline.
/// UTC agreement alone does not establish frame-accurate synchronization.
final class MediaProcessor {
  MediaProcessor({
    String ffmpegPath = 'ffmpeg',
    String ffprobePath = 'ffprobe',
    this.recoveryDirectory,
  }) : tools = MediaToolchain(ffmpegPath: ffmpegPath, ffprobePath: ffprobePath);
  final MediaToolchain tools;
  final Directory? recoveryDirectory;
  Future<ExportRecoveryReport> recoverInterruptedExports({
    Duration cleanupStaleAfter = const Duration(days: 7),
    MediaCancellation? cancellation,
  }) async {
    if (recoveryDirectory == null)
      return const ExportRecoveryReport(
        pending: [],
        published: [],
        cleanedExportIds: [],
        issues: [],
      );
    return ExportRecoveryManager(recoveryDirectory!).recoverInterruptedExports(
      cleanupStaleAfter: cleanupStaleAfter,
      cancellation: cancellation,
    );
  }

  Future<void> discardInterruptedExport(String exportId) async {
    if (recoveryDirectory == null)
      throw const MediaException('Export recovery storage is unavailable.');
    await ExportRecoveryManager(
      recoveryDirectory!,
    ).discardInterruptedExport(exportId);
  }

  Future<ExportResult> prepareExport(
    ExportRequest request, {
    MediaCancellation? cancellation,
    void Function(String phase, int completedRecordings, int totalRecordings)?
    onProgress,
  }) async {
    cancellation?.throwIfCancelled();
    if (Platform.isIOS) {
      throw const MediaException(
        'Use the native iPad editing exporter. Desktop media subprocesses are not permitted on iPadOS.',
      );
    }
    final total = request.recordings.length;
    void progress(String phase, int completed) =>
        onProgress?.call(phase, completed, total);
    final target = Directory(request.destinationDirectory).absolute;
    if (recoveryDirectory == null &&
        await FileSystemEntity.type(target.path, followLinks: false) !=
            FileSystemEntityType.notFound) {
      throw const MediaException(
        'Choose a new export folder. Existing files are never overwritten.',
      );
    }
    await target.parent.create(recursive: true);
    late Directory stage;
    var hasStage = false;
    ExportRecoverySession? recovery;
    final probe = MediaProbe(tools);
    try {
      final infos = <String, List<MediaInfo>>{};
      final timelines = <String, List<PcmTimelineSegment>>{};
      progress('Validating recordings', 0);
      for (final recording in request.recordings) {
        final ordered = recording.segments.toList()
          ..sort((a, b) => a.sequence.compareTo(b.sequence));
        for (var i = 0; i < ordered.length; i++) {
          if (!ordered[i].closed)
            throw const MediaException(
              'A recording is still saving. Wait for it to finish.',
            );
          if (ordered[i].sequence != i)
            throw const MediaException(
              'A recording has missing or duplicate parts. Restore the missing parts before exporting.',
            );
        }
        final parts = <MediaInfo>[];
        for (final segment in ordered) {
          cancellation?.throwIfCancelled();
          final part = await probe.inspect(
            segment.path,
            cancellation: cancellation,
            fullDecode: request.validateFullDecode,
          );
          await probe.validateContinuity(part, cancellation: cancellation);
          parts.add(part);
        }
        final first = parts.first;
        if (parts.any((part) => !first.canConcatenate(part))) {
          throw const MediaException(
            'Recording settings changed between parts. These parts cannot be joined losslessly. Export them separately.',
          );
        }
        if (first.video.single.codec != 'h264' ||
            first.audio.any((s) => s.codec != 'aac')) {
          throw const MediaException(
            'Editing export currently requires H.264 video and AAC audio. Original recordings are safe.',
          );
        }
        infos[recording.id] = parts;
        timelines[recording.id] = parts.map((part) {
          final video = part.video.single;
          final start = video.presentationStartSeconds;
          final duration = video.presentationDurationSeconds;
          if (start == null || duration == null) {
            throw const MediaException(
              'The actual video timing could not be read. Prepare a finalized MP4 recording before exporting.',
            );
          }
          return PcmTimelineSegment(
            path: part.path,
            videoStartSeconds: start,
            videoDurationSeconds: duration,
          );
        }).toList();
      }
      Duration contentDuration(String id) => Duration(
        microseconds:
            (timelines[id]!.fold(0.0, (d, m) => d + m.videoDurationSeconds) *
                    1000000)
                .round(),
      );
      final origin = request.recordings
          .map((r) => r.correctedStart)
          .reduce((a, b) => a.isBefore(b) ? a : b);
      final spans =
          request.recordings
              .map(
                (r) => (
                  start: r.correctedStart,
                  end: r.correctedStart.add(
                    r.clockCorrection.correctedDuration(contentDuration(r.id)),
                  ),
                ),
              )
              .toList()
            ..sort((a, b) => a.start.compareTo(b.start));
      var connectedEnd = spans.first.end;
      for (final span in spans.skip(1)) {
        if (!span.start.isBefore(connectedEnd))
          throw const MediaException(
            'These recordings do not overlap. Prepare separate sessions or adjust their timing.',
          );
        if (span.end.isAfter(connectedEnd)) connectedEnd = span.end;
      }
      if (recoveryDirectory != null) {
        final expectedFiles = <String>[];
        for (var index = 0; index < total; index++) {
          final recording = request.recordings[index];
          final base =
              '${(index + 1).toString().padLeft(2, '0')} ${_safeName(recording.creatorDisplayName)}';
          expectedFiles.add('$base Gameplay.mp4');
          for (
            var audio = 0;
            audio < infos[recording.id]!.first.audio.length;
            audio++
          ) {
            expectedFiles.add(
              '$base ${audio + 1} ${_safeName(recording.audioTrackNames[audio] ?? 'Audio ${audio + 1}')}.wav',
            );
          }
        }
        final inputs = [
          for (final parts in infos.values)
            for (final part in parts)
              <String, Object?>{
                'path': part.path,
                'bytes': part.bytes,
                'sha256': part.sha256,
              },
        ];
        final fingerprint = exportFingerprint({
          'pipelineVersion': 3,
          'target': target.path,
          'fullDecode': request.validateFullDecode,
          'inputs': inputs,
          'recordings': [
            for (final recording in request.recordings)
              {
                'id': recording.id,
                'creator': recording.creatorDisplayName,
                'start': recording.startUtc.toIso8601String(),
                'manualOffsetUs': recording.manualOffset.inMicroseconds,
                'uncertaintyUs': recording.timingUncertainty?.inMicroseconds,
                'ppm': recording.measuredClockDriftPpm,
                'confidence': recording.clockDriftConfidence,
                'intervalUs':
                    recording.driftMeasurementInterval?.inMicroseconds,
                'anchorUs': recording.clockDriftAnchor.inMicroseconds,
                'applyDrift': recording.applyMeasuredClockDrift,
                'audioNames': recording.audioTrackNames.map(
                  (k, v) => MapEntry('$k', v),
                ),
              },
          ],
        });
        recovery = await ExportRecoveryManager(recoveryDirectory!).open(
          exportId: request.exportId,
          fingerprint: fingerprint,
          target: target,
          inputs: inputs,
          recordingIds: request.recordings.map((r) => r.id).toList(),
          expectedFiles: expectedFiles,
          resume: request.resumeInterrupted,
          cancellation: cancellation,
        );
        if (recovery.published) {
          progress('Recovered completed export', total);
          return ExportResult(target, await recovery.publishedManifest());
        }
        stage = recovery.stage;
      } else {
        stage = await target.parent.createTemp('.editing-export-');
      }
      hasStage = true;
      final versions = await tools.versions();
      final manifestRecordings = <Map<String, Object?>>[];
      for (var index = 0; index < total; index++) {
        final recording = request.recordings[index];
        final saved = await recovery?.checkpoint(index);
        if (saved != null) {
          manifestRecordings.add(saved);
          progress('Recovered recording', index + 1);
          continue;
        }
        final parts = infos[recording.id]!;
        final timeline = timelines[recording.id]!;
        final base =
            '${(index + 1).toString().padLeft(2, '0')} ${_safeName(recording.creatorDisplayName)}';
        final concat = File(p.join(stage.path, '.concat-$index.txt'));
        final joined = File(p.join(stage.path, '.joined-$index.mp4'));
        final script = StringBuffer('ffconcat version 1.0\n');
        for (var part = 0; part < parts.length; part++) {
          script.writeln("file '${_concatEscape(parts[part].path)}'");
          // Options apply to each untrusted source, not just the trusted list.
          script.writeln('option format_whitelist mov,matroska,webm');
          script.writeln('option protocol_whitelist file,pipe');
          script.writeln(
            'inpoint ${timeline[part].videoStartSeconds.toStringAsFixed(9)}',
          );
          script.writeln(
            'duration ${timeline[part].videoDurationSeconds.toStringAsFixed(9)}',
          );
        }
        await concat.writeAsString(script.toString(), flush: true);
        progress('Joining gameplay', index);
        await tools.run(tools.ffmpegPath, [
          '-nostdin',
          '-hide_banner',
          '-v',
          'error',
          '-xerror',
          '-n',
          '-f',
          'concat',
          '-safe',
          '0',
          '-protocol_whitelist',
          'file,pipe',
          '-format_whitelist',
          'concat,mov,matroska,webm',
          '-i',
          concat.path,
          '-map',
          '0:v:0',
          '-an',
          '-c:v',
          'copy',
          '-bsf:v',
          'setts=pts=PTS-STARTPTS:dts=DTS-STARTPTS',
          '-avoid_negative_ts',
          'disabled',
          '-movflags',
          '+faststart',
          joined.path,
        ], cancellation: cancellation);
        final joinedInfo = await probe.inspect(
          joined.path,
          cancellation: cancellation,
          fullDecode: request.validateFullDecode,
        );
        final fps = parts.first.video.single.frameRate;
        if (fps <= 0 || !fps.isFinite)
          throw const MediaException(
            'The video frame rate could not be established.',
          );
        final frameMicros = (1000000 / fps).round();
        if ((joinedInfo.duration - contentDuration(recording.id)).inMicroseconds
                .abs() >
            max(2 * frameMicros, 50000)) {
          throw const MediaException(
            'The joined recording has unexpected timing. Original parts are safe.',
          );
        }
        final correction = recording.clockCorrection;
        if (correction.applied &&
            correction.anchor > contentDuration(recording.id)) {
          throw const MediaException(
            'The measured clock anchor is outside this recording. Adjust its timing again.',
          );
        }
        final desiredOffset = recording.correctedStart.difference(origin);
        final leadingFrames = (desiredOffset.inMicroseconds / 1000000 * fps)
            .round();
        final actualOffset = Duration(
          microseconds: (leadingFrames / fps * 1000000).round(),
        );
        final preparedVideo = File(p.join(stage.path, '.video-$index.mp4'));
        if (leadingFrames > 0 || correction.applied) {
          progress('Aligning gameplay', index);
          await tools.run(tools.ffmpegPath, [
            '-nostdin',
            '-hide_banner',
            '-v',
            'error',
            '-xerror',
            '-n',
            ...safeMediaInputOptions,
            '-i',
            joined.path,
            '-map',
            '0:v:0',
            '-an',
            '-vf',
            'setpts=(PTS-STARTPTS)*${correction.timeScale.toStringAsPrecision(16)},fps=${fps.toStringAsFixed(6)},tpad=start=$leadingFrames:start_mode=add:color=black',
            '-c:v',
            'libx264',
            '-preset',
            'medium',
            '-crf',
            '18',
            '-pix_fmt',
            'yuv420p',
            '-movflags',
            '+faststart',
            preparedVideo.path,
          ], cancellation: cancellation);
          await joined.delete();
        } else {
          await joined.rename(preparedVideo.path);
        }
        final tracks = <Map<String, Object?>>[];
        final wavFiles = <File>[];
        for (var audio = 0; audio < parts.first.audio.length; audio++) {
          progress('Extracting audio', index);
          final sourceTrack = parts.first.audio.elementAt(audio);
          final name = _safeName(
            recording.audioTrackNames[audio] ?? 'Audio ${audio + 1}',
          );
          final wav = File(p.join(stage.path, '$base ${audio + 1} $name.wav'));
          final pcm = await PcmTimelineExporter(tools).extract(
            segments: timeline,
            audioStreamIndex: audio,
            sampleRate: sourceTrack.sampleRate,
            channelCount: sourceTrack.raw['channels'] as int? ?? 2,
            destinationPath: wav.path,
            leadingSilence: actualOffset,
            timeScale: correction.timeScale,
            cancellation: cancellation,
          );
          wavFiles.add(wav);
          tracks.add({
            'index': audio,
            'name': name,
            'file': p.basename(wav.path),
            ...pcm.toJson(),
          });
        }
        final video = File(p.join(stage.path, '$base Gameplay.mp4'));
        if (wavFiles.isEmpty) {
          await preparedVideo.rename(video.path);
        } else {
          // Decoding to a canonical PCM timeline removes segment AAC priming/tails.
          // Re-encoding only audio is deliberate and disclosed in the manifest.
          progress('Saving aligned audio', index);
          await tools.run(tools.ffmpegPath, [
            '-nostdin',
            '-hide_banner',
            '-v',
            'error',
            '-xerror',
            '-n',
            ...safeMediaInputOptions,
            '-i',
            preparedVideo.path,
            for (final wav in wavFiles) ...[
              ...safeMediaInputOptions,
              '-i',
              wav.path,
            ],
            '-map',
            '0:v:0',
            for (var audio = 0; audio < wavFiles.length; audio++) ...[
              '-map',
              '${audio + 1}:a:0',
            ],
            '-c:v',
            'copy',
            '-c:a',
            'aac',
            // Keep the established AAC coder instead of a tool-version default.
            // FFmpeg 9.1's default can stall on near-silent aligned PCM.
            for (var audio = 0; audio < wavFiles.length; audio++) ...[
              '-aac_coder:a:$audio',
              'twoloop',
            ],
            '-b:a',
            '192k',
            '-movflags',
            '+faststart',
            '-disposition:a:0',
            'default',
            video.path,
          ], cancellation: cancellation);
          await preparedVideo.delete();
        }
        progress('Verifying files', index);
        final finalInfo = await probe.inspect(
          video.path,
          cancellation: cancellation,
          fullDecode: request.validateFullDecode,
        );
        final packetTiming = await probe.validateContinuity(
          finalInfo,
          cancellation: cancellation,
        );
        final correctedDuration =
            actualOffset +
            correction.correctedDuration(contentDuration(recording.id));
        if (finalInfo.videoDuration == null ||
            (finalInfo.videoDuration! - correctedDuration).inMicroseconds
                    .abs() >
                max(2 * frameMicros, 50000)) {
          throw const MediaException(
            'The corrected video failed its timeline duration check.',
          );
        }
        if (finalInfo.audio.length != parts.first.audio.length)
          throw const MediaException(
            'An audio track was not preserved in the editing video.',
          );
        await concat.delete();
        final entry = <String, Object?>{
          'id': recording.id,
          'creator': recording.creatorDisplayName,
          'captureStartUtc': recording.startUtc.toIso8601String(),
          'manualOffsetUs': recording.manualOffset.inMicroseconds,
          'desiredTimelineOffsetUs': desiredOffset.inMicroseconds,
          'actualTimelineOffsetUs': actualOffset.inMicroseconds,
          'roundingErrorUs': (actualOffset - desiredOffset).inMicroseconds,
          'timingUncertaintyUs': recording.timingUncertainty?.inMicroseconds,
          'measuredClockDriftPpm': recording.measuredClockDriftPpm,
          'clockDriftConfidence': recording.clockDriftConfidence,
          'driftMeasurementIntervalUs':
              recording.driftMeasurementInterval?.inMicroseconds,
          'clockDriftCorrectionApplied': correction.applied,
          'clockDriftCorrectionScale': correction.timeScale,
          'clockDriftAnchorUs': correction.anchor.inMicroseconds,
          'clockDriftEpochShiftUs': correction.epochShift.inMicroseconds,
          'clockDriftCorrectionReason': correction.reason,
          'alignmentMethod': 'capture-utc-and-manual-adjustment',
          'videoFile': p.basename(video.path),
          'videoSha256': finalInfo.sha256,
          'videoBytes': finalInfo.bytes,
          'durationUs': finalInfo.duration.inMicroseconds,
          'packetTiming': packetTiming.toJson(),
          'videoReencodedForPadding': leadingFrames > 0,
          'videoCadenceNormalizedForPadding': leadingFrames > 0,
          'videoReencodedForClockCorrection': correction.applied,
          'audioReencodedForTimingNormalization': wavFiles.isNotEmpty,
          'videoPresentationStartSeconds':
              finalInfo.video.single.presentationStartSeconds,
          'audioTracks': tracks,
          'segments': [
            for (var part = 0; part < parts.length; part++)
              {
                'sequence': part,
                'filename': p.basename(parts[part].path),
                'bytes': parts[part].bytes,
                'sha256': parts[part].sha256,
                'videoStartSeconds': timeline[part].videoStartSeconds,
                'videoDurationSeconds': timeline[part].videoDurationSeconds,
              },
          ],
        };
        manifestRecordings.add(entry);
        await recovery?.saveCheckpoint(index, entry);
        progress('Recording prepared', index + 1);
      }
      final manifest = <String, Object?>{
        'schemaVersion': 1,
        if (recovery != null || request.exportId != null)
          'exportId': recovery?.exportId ?? request.exportId,
        'createdUtc': DateTime.now().toUtc().toIso8601String(),
        'timelineOriginUtc': origin.toIso8601String(),
        'alignmentWarning':
            'Capture UTC alignment is approximate. Check a common cue and apply a manual adjustment when necessary.',
        'tools': versions,
        'recordings': manifestRecordings,
      };
      progress('Publishing export', total);
      // Inputs can be edited or replaced while a long export is running. Never
      // publish a successful result whose source hashes describe different bytes.
      final checkedInputs = <String>{};
      for (final parts in infos.values) {
        for (final part in parts) {
          if (checkedInputs.add('${part.path}\u0000${part.sha256}')) {
            await _verifyInputUnchanged(part, cancellation);
          }
        }
      }
      await File(p.join(stage.path, 'Recording Manifest.json')).writeAsString(
        const JsonEncoder.withIndent('  ').convert(manifest),
        flush: true,
      );
      cancellation?.throwIfCancelled();
      if (await FileSystemEntity.type(target.path, followLinks: false) !=
          FileSystemEntityType.notFound)
        throw const MediaException('The export folder already exists.');
      await recovery?.markReady();
      await stage.rename(target.path);
      await recovery?.markPublished();
      progress('Completed', total);
      return ExportResult(target, manifest);
    } catch (_) {
      if (recovery != null) {
        await recovery.markInterrupted();
      } else if (hasStage && await stage.exists()) {
        await stage.delete(recursive: true);
      }
      rethrow;
    } finally {
      await recovery?.close();
    }
  }
}

Future<void> _verifyInputUnchanged(
  MediaInfo input,
  MediaCancellation? cancellation,
) async {
  cancellation?.throwIfCancelled();
  final file = File(input.path);
  if (await FileSystemEntity.type(file.path, followLinks: false) !=
      FileSystemEntityType.file) {
    throw const MediaException(
      'An original recording changed during export. The prepared files were not published; restore the original before resuming.',
    );
  }
  final before = await file.stat();
  if (before.size != input.bytes) {
    throw const MediaException(
      'An original recording changed during export. The prepared files were not published; restore the original before resuming.',
    );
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
  if (digest.toString() != input.sha256 ||
      after.size != before.size ||
      after.modified != before.modified ||
      await FileSystemEntity.type(file.path, followLinks: false) !=
          FileSystemEntityType.file) {
    throw const MediaException(
      'An original recording changed during export. The prepared files were not published; restore the original before resuming.',
    );
  }
}

String _safeName(String value) {
  final safe = value
      .replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1f\x7f]'), '_')
      .replaceAll(RegExp(r'[. ]+$'), '')
      .trim();
  if (safe.isEmpty) return 'Recording';
  var shortened = '';
  for (final rune in safe.runes.take(70)) {
    final next = shortened + String.fromCharCode(rune);
    if (utf8.encode(next).length > 80) break;
    shortened = next;
  }
  return RegExp(
        r'^(CON|PRN|AUX|NUL|COM[1-9]|LPT[1-9])$',
        caseSensitive: false,
      ).hasMatch(shortened)
      ? '_$shortened'
      : shortened;
}

String _concatEscape(String value) =>
    value.replaceAll('\\', '/').replaceAll("'", "'\\''");
