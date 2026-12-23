import 'dart:async';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:studio_storage/studio_storage.dart' show sha256File;

/// Official Windows x64 release, verified before installation and each launch.
/// https://github.com/yt-dlp/yt-dlp/releases/tag/2026.12.12
class ReplayDownloader {
  ReplayDownloader(Directory support)
    : home = Directory(p.join(support.path, 'replay-tools', version));
  static const version = '2026.12.12';
  static const digest =
      '4ecf269cf8d492df9a1e5c8b52658a2b531bb18cb7739045229707fa3d8c76b6';
  static const url =
      'https://github.com/yt-dlp/yt-dlp/releases/download/$version/yt-dlp.exe';
  final Directory home;
  File get executable => File(p.join(home.path, 'yt-dlp.exe'));

  Future<bool> verified() async {
    if (await FileSystemEntity.type(executable.path, followLinks: false) !=
        FileSystemEntityType.file) {
      return false;
    }
    return await sha256File(executable) == digest;
  }

  Future<void> install(void Function(double?) progress) async {
    if (!Platform.isWindows) throw UnsupportedError('Windows only');
    final client = HttpClient()
      ..connectionTimeout = const Duration(seconds: 20);
    try {
      final response = await (await client.getUrl(
        Uri.parse(url),
      )).close().timeout(const Duration(seconds: 30));
      if (response.statusCode != 200 ||
          response.redirects.any(
            (e) => e.location.hasScheme && e.location.scheme != 'https',
          )) {
        throw const HttpException('Downloader unavailable.');
      }
      await stage(
        response.timeout(const Duration(seconds: 30)),
        response.contentLength,
        progress,
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<void> stage(
    Stream<List<int>> bytes,
    int expected,
    void Function(double?) progress,
  ) async {
    await home.create(recursive: true);
    for (final dir in [home.parent, home]) {
      if (await FileSystemEntity.type(dir.path, followLinks: false) !=
          FileSystemEntityType.directory) {
        throw const FileSystemException('Invalid downloader location.');
      }
    }
    final temp = await home.createTemp('install-');
    final file = File(p.join(temp.path, 'package.tmp'));
    try {
      final sink = await file.open(mode: FileMode.writeOnly);
      int count = 0;
      try {
        await for (final chunk in bytes) {
          count += chunk.length;
          if (count > 64 * 1024 * 1024 || expected >= 0 && count > expected) {
            throw const FormatException('Downloader size mismatch.');
          }
          await sink.writeFrom(chunk);
          progress(expected > 0 ? count / expected : null);
        }
      } finally {
        await sink.close();
      }
      if (expected >= 0 && count != expected ||
          await sha256File(file) != digest) {
        throw const FormatException('Downloader checksum mismatch.');
      }
      await file.rename(executable.path);
    } finally {
      await temp.delete(recursive: true);
    }
  }
}
