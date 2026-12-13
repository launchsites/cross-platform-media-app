import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'models.dart';
import 'process_priority.dart';

/// Executes pinned, distributor-provisioned native tools, without a shell.
/// Linux execution is useful for fixture tests; the shipping desktop target is Windows.
final class MediaToolchain {
  const MediaToolchain({
    this.ffmpegPath = 'ffmpeg',
    this.ffprobePath = 'ffprobe',
    this.timeout = const Duration(hours: 8),
  });
  final String ffmpegPath;
  final String ffprobePath;
  final Duration timeout;

  Future<String> run(
    String executable,
    List<String> arguments, {
    MediaCancellation? cancellation,
    int outputLimit = 16 * 1024 * 1024,
    void Function(String)? onStdoutLine,
    void Function(MediaPriorityResult)? onPriorityResult,
  }) async {
    if (Platform.isIOS) {
      throw const MediaException(
        'Use the native iPad media exporter. Desktop media subprocesses are not permitted on iPadOS.',
      );
    }
    cancellation?.throwIfCancelled();
    Process process;
    try {
      process = await Process.start(executable, arguments, runInShell: false);
    } on ProcessException {
      throw const MediaException(
        'The media tools are unavailable. Repair the application installation.',
      );
    }
    final priority = lowerMediaChildPriority(process);
    onPriorityResult?.call(priority);
    var bytes = 0;
    final output = StringBuffer();
    final diagnostic = <int>[];
    bool exceeded = false;
    bool timedOut = false;
    final stdoutSubscription = process.stdout
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen((line) {
          if (onStdoutLine != null) {
            onStdoutLine(line);
          } else {
            bytes += line.length + 1;
            if (bytes <= outputLimit) {
              output.writeln(line);
            } else {
              exceeded = true;
              process.kill(ProcessSignal.sigkill);
            }
          }
        });
    final stderrSubscription = process.stderr.listen((chunk) {
      diagnostic.addAll(chunk);
      if (diagnostic.length > 32768) {
        diagnostic.removeRange(0, diagnostic.length - 32768);
      }
    });
    final stdoutDone = stdoutSubscription.asFuture<void>();
    final stderrDone = stderrSubscription.asFuture<void>();
    final removeCancellation = cancellation?.onCancel(
      () => process.kill(ProcessSignal.sigkill),
    );
    final timer = Timer(timeout, () {
      timedOut = true;
      process.kill(ProcessSignal.sigkill);
    });
    try {
      final exitCode = await process.exitCode;
      await stdoutDone;
      await stderrDone;
      cancellation?.throwIfCancelled();
      if (timedOut)
        throw const MediaException(
          'Editing export took too long. Original recordings are safe.',
        );
      if (exceeded)
        throw const MediaException(
          'Media metadata exceeded the safe size limit.',
        );
      if (exitCode != 0) {
        throw MediaException(
          'This media file could not be processed. Original recordings are safe.',
          diagnostic: utf8.decode(diagnostic, allowMalformed: true),
        );
      }
      return output.toString();
    } finally {
      timer.cancel();
      removeCancellation?.call();
      await stdoutSubscription.cancel();
      await stderrSubscription.cancel();
    }
  }

  Future<Map<String, String>> versions() async => {
    'ffmpeg': (await run(ffmpegPath, ['-version'])).split('\n').first,
    'ffprobe': (await run(ffprobePath, ['-version'])).split('\n').first,
  };
}

/// Untrusted media may use only self-contained media demuxers. Network protocol
/// restrictions alone do not stop a local HLS/concat document reading other files.
const safeMediaInputOptions = <String>[
  '-protocol_whitelist',
  'file,pipe',
  '-format_whitelist',
  'mov,matroska,webm,wav',
];
