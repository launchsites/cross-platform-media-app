import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:studio_media/studio_media.dart' show MediaToolchain;
import 'telegram_video_presentation.dart';
import 'stream_import_downloader.dart';

class ImportFailure implements Exception {
  final String message;
  const ImportFailure(this.message);
}

final class StreamImport {
  const StreamImport(
    this.path,
    this.name,
    this.recordedUtc,
    this.sha256,
    this.source,
    this.durationSeconds, {
    this.audioMatched = false,
  });
  final String path, name, sha256, source;
  final DateTime recordedUtc;
  final int durationSeconds;
  final bool audioMatched;
  Map<String, Object> toJson() => {
    'schemaVersion': 1,
    'name': name,
    'recordedUtc': recordedUtc.toUtc().toIso8601String(),
    'sha256': sha256,
    'source': source,
    'durationSeconds': durationSeconds,
    'audioMatched': audioMatched,
  };
}

String _digest(String value) => sha256.convert(utf8.encode(value)).toString();

/// Rebuild URLs from validated IDs. Discard tracking, playlist and time links.
class ReplayLink {
  const ReplayLink._(this.platform, this.url);
  final String platform, url;
  static ReplayLink parse(String input) {
    const invalid = ImportFailure(
      'Paste a link to a finished Twitch, YouTube or Kick video.',
    );
    final text = input.trim();
    if (text.length > 2048 || text.contains(RegExp(r'[\x00-\x20\\]'))) {
      throw invalid;
    }
    final u = Uri.tryParse(text);
    if (u == null ||
        u.scheme != 'https' ||
        u.userInfo.isNotEmpty ||
        u.hasPort) {
      throw invalid;
    }
    final host = u.host.replaceFirst(RegExp(r'^(www|m)\.'), '');
    final s = u.pathSegments;
    if (host == 'twitch.tv' &&
        s.length == 2 &&
        s.first == 'videos' &&
        RegExp(r'^\d{1,20}$').hasMatch(s.last)) {
      return ReplayLink._('Twitch', 'https://www.twitch.tv/videos/${s.last}');
    }
    if (host == 'kick.com' &&
        s.length == 3 &&
        RegExp(r'^[a-zA-Z0-9_-]{1,50}$').hasMatch(s.first) &&
        s[1] == 'videos' &&
        RegExp(
          r'^[\da-fA-F]{8}(-[\da-fA-F]{4}){3}-[\da-fA-F]{12}$',
        ).hasMatch(s.last)) {
      return ReplayLink._('Kick', 'https://kick.com/${s.join('/')}');
    }
    String? id;
    if (host == 'youtube.com') {
      if (s.length == 1 && s.first == 'watch') id = u.queryParameters['v'];
      if (s.length == 2 && s.first == 'live') id = s.last;
    } else if (host == 'youtu.be' && s.length == 1) {
      id = s.first;
    }
    if (id == null || !RegExp(r'^[a-zA-Z0-9_-]{11}$').hasMatch(id)) {
      throw invalid;
    }
    return ReplayLink._('YouTube', 'https://www.youtube.com/watch?v=$id');
  }
}

final class ImportProgress {
  const ImportProgress(this.message, [this.fraction]);
  final String message;
  final double? fraction;
  static ImportProgress? parse(String line) {
    final parts = line.split('|');
    if (parts.length != 5 || parts.first != 'studio') return null;
    final bytes = int.tryParse(parts[1]);
    if (bytes == null || bytes < 0) return null;
    final total = int.tryParse(parts[2]) ?? int.tryParse(parts[3]);
    final eta = int.tryParse(parts.last);
    final ratio = total != null && total > 0
        ? (bytes / total).clamp(0.0, 1.0)
        : null;
    final label = ratio == null
        ? '${(bytes / 1e6).toStringAsFixed(1)} MB'
        : '${(ratio * 100).toStringAsFixed(1)}%';
    final remaining = eta == null || eta < 1
        ? ''
        : eta < 60
        ? ' · about $eta sec left'
        : ' · about ${(eta / 60).ceil()} min left';
    return ImportProgress('Downloading track · $label$remaining', ratio);
  }
}

String downloadProblem(String line) {
  final text = line.toLowerCase();
  if (text.contains('sign in') ||
      text.contains('login') ||
      text.contains('private video') ||
      text.contains('subscribers only')) {
    return 'This video needs account access. Save it from your creator account and choose the MP4 here.';
  }
  if (text.contains('no space') ||
      text.contains('disk full') ||
      text.contains('not enough space')) {
    return 'Free some storage, then try the same link again.';
  }
  if (text.contains('404') ||
      text.contains('unavailable') ||
      text.contains('removed')) {
    return 'We couldn’t find this replay. Check the link or choose the saved MP4.';
  }
  if (text.contains('live stream') || text.contains('live event')) {
    return 'Wait until the replay is ready, then try again.';
  }
  return 'The download stopped. Try the same link to resume, or choose a saved MP4.';
}

List<String> replayArguments(
  ReplayLink link,
  String ffmpeg, {
  bool estimate = false,
}) => [
  '--ignore-config',
  '--no-plugin-dirs',
  '--no-remote-components',
  '--no-js-runtimes',
  '--no-update',
  '--no-playlist',
  '--no-cache-dir',
  '--no-exec',
  '--match-filters',
  '!is_live & live_status!=?is_upcoming',
  '--continue',
  '--part',
  '--abort-on-unavailable-fragments',
  '--socket-timeout',
  '25',
  '--fragment-retries',
  '5',
  '--retries',
  '5',
  '--ffmpeg-location',
  ffmpeg,
  '-f',
  'bv[vcodec^=avc1]+ba[acodec^=mp4a]/b[ext=mp4][vcodec^=?avc]/b[ext=mp4]',
  '--merge-output-format',
  'mp4',
  '--remux-video',
  'mp4',
  if (estimate) ...[
    '--simulate',
    '--print',
    'size|%(filesize)s|%(filesize_approx)s',
  ] else ...[
    '--no-simulate',
    '--newline',
    '--progress',
    '--progress-delta',
    '0.5',
    '--progress-template',
    'download:studio|%(progress.downloaded_bytes)s|%(progress.total_bytes)s|%(progress.total_bytes_estimate)s|%(progress.eta)s',
    '--print',
    'before_dl:date|%(release_timestamp)s|%(timestamp)s',
    '--print',
    'after_move:ready|%(ext)s',
  ],
  '-o',
  'Replay.%(ext)s',
  '--',
  link.url,
];

// Leave space for both downloaded tracks and the merged file. Ignore
// invalid estimates and recheck actual size before preparing upload parts.
int? replayWorkingBytes(String line, int retained) {
  final fields = line.split('|');
  if (fields.length != 3 || fields.first != 'size') return null;
  for (final field in fields.skip(1)) {
    final size = num.tryParse(field);
    if (size == null || !size.isFinite || size <= 0 || size > 1e12) continue;
    final bytes = size.ceil();
    return 2 * bytes - retained.clamp(0, bytes);
  }
  return null;
}

class StreamImportService {
  StreamImportService(Directory support, String workspaceId)
    : downloader = ReplayDownloader(support),
      _root = Directory(
        p.join(support.path, 'stream-imports', _digest(workspaceId)),
      );
  final ReplayDownloader downloader;
  final Directory _root;
  Process? _running;
  bool _cancelled = false;
  void pause() {
    _cancelled = true;
    _running?.kill();
  }

  Future<DateTime?> download(
    ReplayLink link,
    String ffmpeg,
    void Function(ImportProgress) progress, {
    Future<void> Function(int)? reserveBytes,
  }) async {
    _cancelled = false;
    const missing = ImportFailure(
      'The stream downloader isn’t installed. Choose a saved MP4 instead.',
    );
    if (!Platform.isWindows) throw missing;
    final exe = downloader.executable;
    if (!await downloader.verified() ||
        !p.isAbsolute(ffmpeg) ||
        !await File(ffmpeg).exists()) {
      throw missing;
    }
    final dir = _folder(link);
    await dir.create(recursive: true);
    if (_cancelled) throw const ImportFailure('Download paused.');
    if (reserveBytes != null && !await replay(link).exists()) {
      progress(const ImportProgress('Checking space for the replay…'));
      var retained = 0;
      await for (final file in dir.list(followLinks: false)) {
        if (file is File &&
            RegExp(
              r'^Replay(?:[.]f[\w-]+)?[.](mp4|m4a)([.]part)?$',
            ).hasMatch(p.basename(file.path))) {
          retained += await file.length();
        }
      }
      if (_cancelled) throw const ImportFailure('Download paused.');
      final probe = _running = await Process.start(
        exe.path,
        replayArguments(link, ffmpeg, estimate: true),
        workingDirectory: dir.path,
        runInShell: false,
      );
      if (_cancelled) probe.kill();
      final timer = Timer(const Duration(seconds: 35), () => probe.kill());
      int? needed;
      try {
        await probe.stdin.close();
        await Future.wait<void>([
          probe.stderr.drain<void>(),
          probe.stdout
              .transform(const Utf8Decoder(allowMalformed: true))
              .transform(const LineSplitter())
              .forEach((line) {
                needed ??= replayWorkingBytes(line, retained);
              }),
        ]);
        if (await probe.exitCode != 0) needed = null;
      } finally {
        timer.cancel();
        _running = null;
      }
      if (_cancelled) throw const ImportFailure('Download paused.');
      await reserveBytes(needed ?? 1);
      if (_cancelled) throw const ImportFailure('Download paused.');
    }
    final process = _running = await Process.start(
      exe.path,
      replayArguments(link, ffmpeg),
      workingDirectory: dir.path,
      runInShell: false,
    );
    await process.stdin.close();
    if (_cancelled) process.kill();
    DateTime? recorded;
    String? problem;
    bool ready = false;
    void observe(String line) {
      if (line.startsWith('date|')) {
        recorded = replayTime(line);
      } else if (line == 'ready|mp4') {
        ready = true;
      } else if (line.startsWith('ERROR:')) {
        problem = downloadProblem(line);
      } else {
        final value = ImportProgress.parse(line);
        if (value != null) progress(value);
      }
    }

    Future<void> consume(Stream<List<int>> bytes) => bytes
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .forEach(observe);
    try {
      await Future.wait([consume(process.stdout), consume(process.stderr)]);
      final exit = await process.exitCode;
      if (_cancelled) {
        throw const ImportFailure(
          'Download paused. Use the same link to continue.',
        );
      }
      if (exit != 0 || !ready) {
        throw ImportFailure(
          problem ??
              'We couldn’t get a finished replay. Try again later or choose an MP4.',
        );
      }
      return recorded;
    } finally {
      _running = null;
    }
  }

  Directory _folder(ReplayLink link) =>
      Directory(p.join(_root.path, _digest(link.url)));
  File replay(ReplayLink link) =>
      File(p.join(_folder(link).path, 'Replay.mp4'));

  static final _publishing = <String>{};
  Future<void> submit({
    required File video,
    required MediaToolchain tools,
    required String source,
    required String name,
    required DateTime recorded,
    required Future<void> Function(StreamImport) publish,
  }) async {
    final author = name.trim();
    if (author.isEmpty ||
        author.length > 64 ||
        author.contains(RegExp(r'[\x00-\x1f\x7f]'))) {
      throw const ImportFailure('Enter the player’s name.');
    }
    if (recorded.isAfter(DateTime.now().add(const Duration(minutes: 1)))) {
      throw const ImportFailure('Choose when this game was played.');
    }
    if (p.extension(video.path).toLowerCase() != '.mp4' ||
        await FileSystemEntity.type(video.path, followLinks: false) !=
            FileSystemEntityType.file) {
      throw const ImportFailure('Choose a complete MP4 recording.');
    }
    final before = await video.stat();
    final facts = await TelegramVideoInspector(
      tools: tools,
    ).inspect(video.path);
    if (facts == null) {
      throw const ImportFailure(
        'We couldn’t read this video. Choose a complete H.264 MP4 with AAC audio.',
      );
    }
    final hash = facts.sourceSha256;
    final after = await video.stat();
    if (before.modified != after.modified ||
        before.size != after.size ||
        before.changed != after.changed) {
      throw const ImportFailure(
        'The video is still changing. Let it finish and try again.',
      );
    }
    await _root.create(recursive: true);
    final marker = File(p.join(_root.path, '$hash.queued'));
    const duplicate = ImportFailure(
      'You’ve already added this video here. Check Gallery or Transfers.',
    );
    if (!_publishing.add(marker.path)) throw duplicate;
    try {
      if (await marker.exists()) throw duplicate;
      await publish(
        StreamImport(
          video.path,
          author,
          recorded.toUtc(),
          hash,
          source,
          facts.durationSeconds,
        ),
      );
      await marker.writeAsString('queued', flush: true);
    } finally {
      _publishing.remove(marker.path);
    }
  }
}

/// YouTube archived broadcasts expose liveBroadcastDetails.startTimestamp
/// through release_timestamp. Twitch VODs may only expose publishedAt.
/// Preserve UTC seconds even though the editor displays a local-time estimate.
DateTime? replayTime(String line, {DateTime? now}) {
  final fields = line.split('|');
  if (fields.length != 3 || fields.first != 'date') return null;
  final latest = (now ?? DateTime.now()).millisecondsSinceEpoch ~/ 1000;
  for (final field in fields.skip(1)) {
    final seconds = num.tryParse(field);
    if (seconds == null ||
        !seconds.isFinite ||
        seconds < 946684800 ||
        seconds > latest) {
      continue;
    }
    return DateTime.fromMillisecondsSinceEpoch(
      seconds.floor() * 1000,
      isUtc: true,
    );
  }
  return null;
}
