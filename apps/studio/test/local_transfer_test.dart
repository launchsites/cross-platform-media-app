import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/local_transfer.dart';
import 'package:studio_app/local_identity.dart';

class _Peer implements SendTransport {
  final prepared = <List<String>>[];
  final uploads = <String>[];
  final skipped = <String>{};
  int cancels = 0;
  bool closed = false;
  bool requirePin = false;
  bool dropOnce = false;
  Future<void> Function(SendItem)? receive;

  @override
  Future<SendSession> prepare(List<SendItem> items, String? pin) async {
    if (requirePin && pin != '123456') throw const SendIssue('PIN', code: 401);
    prepared.add(items.map((f) => f.name).toList());
    return SendSession('test', {
      for (final f in items)
        if (!skipped.contains(f.name)) f.id: 't',
    });
  }

  @override
  Future<void> upload(
    SendSession session,
    SendItem item,
    void Function(int) progress,
  ) async {
    expect(session.tokens[item.id], 't');
    expect(item.metadata['size'], await File(item.path).length());
    expect(item.metadata['sha256'], hasLength(64));
    uploads.add(item.name);
    if (dropOnce && uploads.length == 2) {
      dropOnce = false;
      progress(1);
      throw const SocketException('offline before file was sent');
    }
    progress(item.bytes);
    await receive?.call(item);
  }

  @override
  Future<void> cancel(SendSession session) async {
    cancels++;
  }

  @override
  void close() {
    closed = true;
  }
}

void main() {
  late Directory dir;
  late SendBatch batch;
  late Map<String, String> saved;
  const a = '1 - A.mp4', b = '2 - B.mp4', c = 'Voices.m4a';
  Future<void> send(_Peer peer, {String? pin}) =>
      batch.send(peer, changed: () {}, persist: (m) => saved = m, pin: pin);
  setUp(() async {
    saved = {};
    dir = await Directory.systemTemp.createTemp('Highlights ');
    for (final name in [a, b, c, 'private.mp4', 'Recording notes.txt']) {
      await File('${dir.path}/$name').writeAsString('fixture $name');
    }
    batch = await SendBatch.open(dir.path);
  });
  tearDown(() async {
    await dir.delete(recursive: true);
  });
  test(
    'only the failed file is offered again and acknowledgements survive restart',
    () async {
      final peer = _Peer();
      peer.receive = (f) async {
        if (f.name == b && peer.prepared.length == 1) {
          throw const SendIssue('disk', code: 500);
        }
      };
      await send(peer);
      expect(peer.prepared, [
        [a, b, c],
        [b],
      ]);
      expect(peer.uploads, [a, b, c, b]);
      expect(batch.complete, isTrue);
      expect(batch.transferred, batch.total);
      expect(peer.closed, isTrue);
      expect(batch.receiptKey('A'), isNot(batch.receiptKey('B')));
      final old = saved;
      batch = (await SendBatch.open(dir.path))..restore(old);
      final fresh = _Peer();
      await send(fresh);
      expect(fresh.prepared, isEmpty);
      expect(jsonEncode(old), isNot(contains('.mp4')));
    },
  );
  test('a lost acknowledgement does not silently duplicate the file', () async {
    final peer = _Peer()
      ..receive = (item) async {
        if (item.name == b) throw const SocketException('offline');
      };
    await expectLater(send(peer), throwsA(isA<SocketException>()));
    expect(peer.cancels, 1);
    final old = saved;
    batch = (await SendBatch.open(dir.path))..restore(old);
    expect(batch.items.map((f) => f.state), [
      SendState.received,
      SendState.unconfirmed,
      SendState.waiting,
    ]);
    final next = _Peer();
    await send(next);
    expect(next.uploads, [c]);
    batch.items[1].state = SendState.waiting;
    final retry = _Peer();
    await send(retry);
    expect(retry.uploads, [b]);
  });
  test(
    'a rejected PIN and individual refusal never trigger automatic sends',
    () async {
      await expectLater(
        send(_Peer()..requirePin = true),
        throwsA(isA<SendIssue>()),
      );
      final peer = _Peer()
        ..requirePin = true
        ..skipped.add(b);
      await send(peer, pin: '123456');
      expect(peer.uploads, [a, c]);
      expect(batch.items[1].state, SendState.skipped);
      expect(saved.length, 2);
    },
  );
  test('checksum mismatch is retried in session, with a bound', () async {
    final peer = _Peer()
      ..receive = (f) async {
        if (f.name == a) throw const SendIssue('mismatch', code: 422);
      };
    await send(peer);
    expect(peer.uploads.where((s) => s == a), hasLength(6));
    expect(peer.uploads.where((s) => s == b), hasLength(1));
    expect(batch.items.first.state, SendState.failed);
  });
  test('cancel keeps completed files and leaves pending ones alone', () async {
    final peer = _Peer()
      ..receive = (f) async {
        if (f.name == b) {
          await batch.stop();
          throw const SocketException('ended');
        }
      };
    await expectLater(send(peer), throwsA(isA<SocketException>()));
    expect(peer.uploads, [a, b]);
    expect(batch.items.first.state, SendState.received);
    expect(batch.items.last.state, SendState.waiting);
  });
  test('file change invalidates saved receipt and stale selection', () async {
    await send(_Peer());
    final old = saved;
    batch.restore(null);
    await File('${dir.path}/$a').writeAsString('new');
    final peer = _Peer();
    await expectLater(send(peer), throwsA(isA<SendIssue>()));
    expect(peer.prepared, isEmpty);
    batch = (await SendBatch.open(dir.path))..restore(old);
    expect(batch.items.first.state, SendState.waiting);
    expect(batch.items.last.state, SendState.received);
  });
  test('a definite partial drop retries from the failed file onward', () async {
    final peer = _Peer()..dropOnce = true;
    await send(peer);
    expect(peer.prepared, [
      [a, b, c],
      [b, c],
    ]);
    expect(peer.uploads, [a, b, b, c]);
    expect(peer.cancels, 1);
    expect(batch.complete, isTrue);
  });
  test(
    'creates distinct short-lived transfer identities without account data',
    () async {
      final first = await LanIdentity.create(
        testShell: Platform.environment['STUDIO_TEST_PWSH'],
      );
      final second = await LanIdentity.create(
        testShell: Platform.environment['STUDIO_TEST_PWSH'],
      );
      expect(first.fingerprint, hasLength(64));
      expect(second.fingerprint, isNot(first.fingerprint));
    },
    skip:
        !Platform.isWindows && Platform.environment['STUDIO_TEST_PWSH'] == null,
  );
  test('only well formed local HTTPS announcements become options', () {
    final info = {
      'alias': 'Example',
      'fingerprint': 'A' * 64,
      'version': '2.1',
      'port': 53317,
      'protocol': 'https',
    };
    SendDevice? parse(Map data, {String ip = '192.168.1.10'}) =>
        SendDevice.announcement(
          InternetAddress(ip),
          utf8.encode(jsonEncode(data)),
        );
    expect(parse(info)?.fingerprint, 'a' * 64);
    expect(parse(info, ip: '192.0.2.1'), isNull);
    for (final entry in {
      'port': 80,
      'protocol': 'http',
      'alias': 'a\nb',
      'fingerprint': 'short',
      'version': '1.0',
    }.entries) {
      expect(parse({...info, entry.key: entry.value}), isNull);
    }
  });
}
