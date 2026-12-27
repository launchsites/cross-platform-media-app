import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:studio_storage/studio_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/playback_server.dart';

void main() {
  late PlaybackServer server;
  late HttpClient client;
  final reads = <(int, int, int)>[];
  setUp(() async {
    client = HttpClient()..findProxy = (_) => 'DIRECT';
    reads.clear();
    server = await PlaybackServer.open([5000000, 4], (i, start, size, t) async {
      reads.add((i, start, size));
      return Uint8List.fromList(
        List.generate(size, (k) => (i + start + k) % 256),
      );
    });
  });
  tearDown(() async {
    client.close(force: true);
    await server.close();
  });
  Future<(HttpClientResponse, List<int>)> get(
    String? range, {
    String? url,
    String method = 'GET',
  }) async {
    final req = await client.openUrl(method, Uri.parse(url ?? server.url(0)));
    if (range != null) req.headers.set('Range', range);
    final res = await req.close();
    return (res, await res.expand((e) => e).toList());
  }

  test('voice seek in a 1.2 GB WAV reads just one distant block', () async {
    await server.close();
    server = await PlaybackServer.open([1208619052], (i, start, size, t) async {
      reads.add((i, start, size));
      return Uint8List(size);
    }, wav: true);
    const target = 44 + 96000 * 3600;
    final response = await get('bytes=$target-${target + 95999}');
    expect(response.$1.statusCode, 206);
    expect(response.$1.headers.contentType?.mimeType, 'audio/wav');
    expect(response.$2.length, 96000);
    expect(reads.single.$2, greaterThan(345000000));
    expect(reads.single.$3, 256 * 1024);
  });

  test(
    'seek reads only requested blocks and shares overlapping probes',
    () async {
      final head = await get(null, method: 'HEAD');
      expect(head.$1.contentLength, 5000000);
      expect(reads, isEmpty);
      final probe = await Future.wait([get('bytes=0-1'), get('bytes=0-3')]);
      expect(probe.first.$2, [0, 1]);
      expect(probe.last.$1.headers.value('content-range'), 'bytes 0-3/5000000');
      expect(reads.length, 1);
      server.seek(0, const Duration(minutes: 4));
      final tail = await get('bytes=-3');
      expect(tail.$1.statusCode, 206);
      expect(tail.$2, [61, 62, 63]);
      expect(reads.length, 2);
      expect(reads.last.$2, greaterThan(4500000));
      expect((await get('bytes=4999997-')).$2, tail.$2);
      expect((await get('bytes=262143-262145')).$2, [255, 0, 1]);
      expect((await get(null, url: server.url(1))).$2, [1, 2, 3, 4]);
    },
  );
  test('a briefly unavailable range does not fail the native player', () async {
    await server.close();
    int attempts = 0;
    server = await PlaybackServer.open([4], (i, start, size, t) async {
      if (++attempts == 1) {
        throw const ProviderFailure('loading', retryable: true);
      }
      return Uint8List.fromList([1, 2, 3, 4]);
    });
    expect((await get('bytes=0-1')).$2, [1, 2]);
    expect(attempts, 2);
  });

  test('invalid or unrelated requests never read media', () async {
    for (final range in [
      'bytes=5000000-',
      'bytes=2-1',
      'bytes=-0',
      'bytes=1-2,4-5',
      'foo',
    ]) {
      expect((await get(range)).$1.statusCode, 416);
    }
    expect((await get(null, url: server.url(4))).$1.statusCode, 404);
    expect(
      (await get(
        null,
        url: server.url(1).replaceFirst(RegExp('/[^/]+/1.mp4'), '/wrong/1.mp4'),
      )).$1.statusCode,
      404,
    );
    expect((await get(null, method: 'POST')).$1.statusCode, 405);
    expect(reads, isEmpty);
  });
  test('seek cancels pending read without poisoning new reads', () async {
    await server.close();
    final started = Completer<void>();
    server = await PlaybackServer.open([10], (i, start, size, t) async {
      if (!started.isCompleted) {
        started.complete();
        await t.whenCancelled;
        t.throwIfCancelled();
      }
      return Uint8List(size);
    });
    final stale = get('bytes=0-3');
    await started.future;
    server.seek(0, Duration.zero);
    expect((await stale).$1.statusCode, 503);
    expect((await get('bytes=0-3')).$2, [0, 0, 0, 0]);
  });
}
