import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:studio_media/studio_media.dart' show Mp4ContainerProbe;
import 'stream_import_service.dart' show ImportFailure, ImportProgress;

/// Direct creator exports only. A URL may include a short-lived access token.
/// It must never be echoed into history, errors or Telegram metadata.
Uri directReplayUrl(String value) {
  final text = value.trim();
  final url = Uri.tryParse(text);
  if (text.length > 8192 ||
      text.contains(RegExp(r'[\x00-\x20\\]')) ||
      url == null ||
      url.scheme != 'https' ||
      url.userInfo.isNotEmpty ||
      url.hasPort ||
      url.hasFragment ||
      !url.path.toLowerCase().endsWith('.mp4') ||
      !(url.host == 'storage.googleapis.com' ||
          RegExp(
            r'^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]\.(s3(\.[a-z0-9-]+)?\.amazonaws\.com|blob\.core\.windows\.net|storage\.googleapis\.com)$',
          ).hasMatch(url.host))) {
    throw const ImportFailure(
      'Choose the saved MP4 or use an HTTPS MP4 export from Google Cloud Storage, Amazon S3 or Azure Blob Storage.',
    );
  }
  return url;
}

typedef ReplayResponse = ({
  int status,
  int length,
  String? etag,
  String? range,
  Stream<List<int>> bytes,
});
typedef ReadReplay =
    Future<ReplayResponse> Function(Uri uri, int offset, String? tag);

class DirectReplay {
  DirectReplay(Directory support, String workspace)
    : root = Directory(
        p.join(
          support.path,
          'stream-imports',
          sha256.convert(utf8.encode(workspace)).toString(),
        ),
      );
  final Directory root;
  static final _inUse = <String>{};
  HttpClient? _client;
  bool _paused = false;
  void pause() {
    _paused = true;
    _client?.close(force: true);
  }

  Future<ReplayResponse> _request(Uri first, int offset, String? tag) async {
    final client = _client!;
    var url = first;
    for (var i = 0; i < 4; i++) {
      final request = await client
          .getUrl(url)
          .timeout(const Duration(seconds: 25));
      request.followRedirects = false;
      request.headers.set('Accept-Encoding', 'identity');
      if (offset > 0) {
        request.headers.set('Range', 'bytes=$offset-');
        request.headers.set('If-Range', tag!);
      }
      final response = await request.close().timeout(
        const Duration(seconds: 25),
      );
      if (response.isRedirect) {
        final location = response.headers.value('location');
        if (location == null) break;
        final next = directReplayUrl(url.resolve(location).toString());
        if (next.origin != first.origin) break;
        await response.drain<void>().timeout(const Duration(seconds: 10));
        url = next;
        continue;
      }
      if (response.statusCode == 401 || response.statusCode == 403) {
        throw const ImportFailure(
          'This link needs permission or has expired. Get a fresh export link or choose the saved MP4.',
        );
      }
      if (response.statusCode == 404) {
        throw const ImportFailure(
          'That video is no longer available at this link.',
        );
      }
      final encoding = response.headers.value('content-encoding');
      if (encoding != null && encoding != 'identity') break;
      return (
        status: response.statusCode,
        length: response.contentLength,
        etag: response.headers.value('etag'),
        range: response.headers.value('content-range'),
        bytes: response,
      );
    }
    throw const ImportFailure(
      'Please use a direct HTTPS download link to your MP4.',
    );
  }

  Future<File> download(
    String text,
    void Function(ImportProgress) notify, {
    ReadReplay? read,
    Future<void> Function(int)? reserveBytes,
  }) async {
    final uri = directReplayUrl(text);
    final token = sha256.convert(utf8.encode(uri.toString())).toString();
    final dir = Directory(p.join(root.path, token));
    if (!_inUse.add(dir.path)) {
      throw const ImportFailure('This replay is already downloading.');
    }
    _paused = false;
    _client = HttpClient()..autoUncompress = false;
    const paused = ImportFailure('Paused. Paste the same link to continue.');
    try {
      final partial = File(p.join(dir.path, 'Replay.part'));
      final output = File(p.join(dir.path, 'Replay.mp4'));
      final state = File(p.join(dir.path, 'Replay.resume'));
      await dir.create(recursive: true);
      for (final item in [
        dir.parent.parent,
        dir.parent,
        dir,
        partial,
        output,
        state,
      ]) {
        if (await FileSystemEntity.type(item.path, followLinks: false) ==
            FileSystemEntityType.link) {
          throw const ImportFailure('Choose another download location.');
        }
      }
      if (await output.exists()) return output;
      var offset = await partial.exists() ? await partial.length() : 0;
      String? previous;
      int? previousSize;
      if (offset > 0 && await state.exists() && await state.length() < 1024) {
        final lines = await state.readAsLines();
        if (lines.length == 2) {
          previous = lines.first;
          previousSize = int.tryParse(lines.last);
        }
      }
      if (!_strong(previous) ||
          previousSize == null ||
          offset >= previousSize) {
        offset = 0;
        previous = null;
      }
      if (_paused) throw paused;
      final response = await (read ?? _request)(uri, offset, previous);
      if (_paused) throw paused;
      if (response.status == 200) {
        offset = 0;
      } else if (response.status != 206 ||
          offset == 0 ||
          response.etag != previous ||
          response.range !=
              'bytes $offset-${previousSize! - 1}/$previousSize' ||
          response.length != previousSize - offset) {
        throw const ImportFailure(
          'We couldn’t safely continue this download. Get a fresh export link or choose the MP4.',
        );
      }
      if (response.length <= 0) {
        throw const ImportFailure(
          'The server didn’t send the size of this video. Use the saved MP4.',
        );
      }
      final total = offset + response.length;
      if (reserveBytes != null) await reserveBytes(response.length);
      if (_paused) throw paused;
      final sink = await partial.open(
        mode: offset == 0 ? FileMode.writeOnly : FileMode.writeOnlyAppend,
      );
      try {
        if (offset == 0) {
          await state.writeAsString(
            _strong(response.etag) ? '${response.etag}\n$total' : '',
            flush: true,
          );
        }
        var count = offset;
        final clock = Stopwatch()..start();
        var last = -1000;
        await for (final chunk in response.bytes.timeout(
          const Duration(seconds: 30),
        )) {
          if (_paused) throw paused;
          if (count + chunk.length > total) {
            throw const ImportFailure(
              'The replay changed while downloading. Request a new link.',
            );
          }
          await sink.writeFrom(chunk);
          count += chunk.length;
          final ms = clock.elapsedMilliseconds;
          if (ms - last >= 300 || count == total) {
            last = ms;
            final seconds = ms < 2000 || count == offset
                ? 'NA'
                : ((total - count) * ms / (count - offset) / 1000)
                      .ceil()
                      .toString();
            notify(ImportProgress.parse('studio|$count|$total|NA|$seconds')!);
          }
        }
        if (_paused) throw paused;
        if (count != total) {
          throw const ImportFailure(
            'The connection stopped. Paste the same link to try again.',
          );
        }
      } finally {
        await sink.close();
      }
      if (await const Mp4ContainerProbe().inspect(partial) == null) {
        throw const ImportFailure(
          'This link didn’t return a complete MP4. Choose a saved video instead.',
        );
      }
      return await partial.rename(output.path);
    } catch (e) {
      if (_paused) throw paused;
      if (e is ImportFailure || e is StateError) rethrow;
      throw const ImportFailure(
        'Download interrupted. Check storage and your connection, then try the same link again.',
      );
    } finally {
      _client?.close(force: true);
      _client = null;
      _inUse.remove(dir.path);
    }
  }

  static bool _strong(String? value) =>
      value != null && RegExp(r'^"[\x21\x23-\x7e]{1,256}"$').hasMatch(value);
}
