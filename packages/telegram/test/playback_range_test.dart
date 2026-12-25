import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:studio_storage/studio_storage.dart';
import 'package:studio_telegram/studio_telegram.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  late Directory root;
  late TestTdHost sender;
  late TestTdHost peer;
  late TelegramAccount senderAccount;
  late TelegramAccount peerAccount;
  late TelegramStorageProvider receiver;
  late RemoteFile remote;
  late Map<String, Object?> mediaMessage;
  late Map mediaDocument;
  late int originalId;
  late String unique;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('studio-binding-refresh-');
    root = Directory(await root.resolveSymbolicLinks());
    sender = TestTdHost(Directory(p.join(root.path, 'sender')));
    peer = TestTdHost(
      Directory(p.join(root.path, 'reader')),
      cloud: sender.cloud,
    )..readOnly = true;
    senderAccount = await openTestAccount(sender, TestSecrets());
    peerAccount = await openTestAccount(peer, TestSecrets());
    final provider = TelegramStorageProvider(
      id: 'synthetic-sender',
      account: senderAccount,
      chatId: -100100,
      workDirectory: Directory(p.join(root.path, 'sender-work')),
    );
    receiver = TelegramStorageProvider(
      id: 'synthetic-reader',
      account: peerAccount,
      chatId: -100100,
      workDirectory: Directory(p.join(root.path, 'reader-work')),
    );
    final input = await File(
      p.join(root.path, 'synthetic.mp4'),
    ).writeAsBytes(List.generate(700000, (i) => i % 251));
    remote = await provider.upload(
      sourcePath: input.path,
      key: 'shared/synthetic.mp4',
      cancellation: CancellationToken(),
      onProgress: (_) {},
    );
    mediaMessage = sender.cloud.messages.values.last;
    mediaDocument = (mediaMessage['content'] as Map)['document'] as Map;
    final file = mediaDocument['document'] as Map;
    originalId = file['id'] as int;
    unique = (file['remote'] as Map)['unique_id'] as String;
    remote = (await receiver.metadata(remote.key))!;
    peer.requests.clear();
  });

  tearDown(() async {
    await peerAccount.close();
    await senderAccount.close();
    await root.delete(recursive: true);
  });

  Map<String, Object?> nativeReply(int id, {int? size, String? stableId}) => {
    '@type': 'file',
    'id': id,
    'size': size ?? remote.bytes,
    'remote': {'unique_id': stableId ?? unique},
  };
  test(
    'random seek reads an exact bounded range and reuses the prefix',
    () async {
      final token = CancellationToken();
      for (final (start, length) in [(500001, 4096), (500020, 128), (0, 65)]) {
        final bytes = await receiver.playbackRange(
          remote,
          start,
          length,
          token,
        );
        expect(
          bytes,
          orderedEquals(List.generate(length, (i) => (i + start) % 251)),
        );
      }
      final downloads = peer.requests.where(
        (q) => q['@type'] == 'downloadFile',
      );
      expect(downloads.map((q) => q['offset']), [500001, 0]);
      expect(downloads.map((q) => q['limit']), [4096, 65]);
      expect(downloads.every((q) => q['synchronous'] == true), isTrue);
      expect(
        peer.requests.where((q) => q['@type'] == 'getChatHistory'),
        isEmpty,
      );
    },
  );

  test('invalid ranges and cancelled seeks never reach TDLib', () async {
    for (final (start, length) in [
      (-1, 5),
      (0, 0),
      (0, 1048577),
      (699999, 2),
    ]) {
      await expectLater(
        receiver.playbackRange(remote, start, length, CancellationToken()),
        throwsA(isA<ProviderFailure>()),
      );
    }
    await expectLater(
      receiver.playbackRange(remote, 0, 5, CancellationToken()..cancel()),
      throwsA(isA<TransferCancellation>()),
    );
    expect(peer.requests, isEmpty);
  });

  test('mismatched native identity is rejected before reading', () async {
    peer.responseOverride = (q) => q['@type'] == 'downloadFile'
        ? nativeReply(originalId, stableId: 'different')
        : null;
    await expectLater(
      receiver.playbackRange(remote, 0, 1024, CancellationToken()),
      throwsA(
        isA<ProviderFailure>().having(
          (e) => e.message,
          'message',
          contains('identity'),
        ),
      ),
    );
  });

  test(
    'reopen after seeking reads confirmed earlier bytes without redirecting TDLib',
    () async {
      await receiver.playbackRange(remote, 0, 1024, CancellationToken());
      await receiver.playbackRange(remote, 100000, 1024, CancellationToken());
      peer.requests.clear();
      peer.responseOverride = (q) =>
          q['@type'] == 'getFileDownloadedPrefixSize' && q['offset'] == 0
          ? {'@type': 'fileDownloadedPrefixSize', 'size': 1024}
          : null;
      expect(await receiver.playbackRange(remote, 0, 5, CancellationToken()), [
        0,
        1,
        2,
        3,
        4,
      ]);
      expect(peer.requests.where((q) => q['@type'] == 'downloadFile'), isEmpty);
    },
  );

  test('sparse bytes outside prefix never count as buffered', () async {
    await receiver.playbackRange(remote, 100000, 1024, CancellationToken());
    peer.responseOverride = (q) =>
        q['@type'] == 'downloadFile' ? peer.files[originalId] : null;
    await expectLater(
      receiver.playbackRange(remote, 0, 128, CancellationToken()),
      throwsA(
        isA<ProviderFailure>().having((e) => e.retryable, 'retryable', true),
      ),
    );
  });

  test('cancels an obsolete request and lets the next seek through', () async {
    final token = CancellationToken();
    peer.beforeRequest = (q) {
      if (q['@type'] == 'downloadFile') token.cancel();
    };
    await expectLater(
      receiver.playbackRange(remote, 65000, 512, token),
      throwsA(isA<TransferCancellation>()),
    );
    expect(
      peer.requests.where((q) => q['@type'] == 'cancelDownloadFile'),
      hasLength(1),
    );
    expect(await receiver.playbackRange(remote, 0, 8, CancellationToken()), [
      0,
      1,
      2,
      3,
      4,
      5,
      6,
      7,
    ]);
  });

  test('a seek never redirects or cancels an active full download', () async {
    final blocked = Completer<void>();
    final started = Completer<void>();
    peer.releaseWholeDownload = blocked.future;
    final saved = receiver.download(
      key: remote.key,
      destinationPath: p.join(root.path, 'saved.mp4'),
      cancellation: CancellationToken(),
      onProgress: (_) {
        if (!started.isCompleted) started.complete();
      },
    );
    try {
      await started.future.timeout(const Duration(seconds: 3));
      await expectLater(
        receiver
            .playbackRange(remote, 400000, 32, CancellationToken())
            .timeout(const Duration(seconds: 1)),
        throwsA(
          isA<ProviderFailure>().having((e) => e.retryable, 'retryable', true),
        ),
      );
      expect(
        peer.requests.where(
          (q) => q['@type'] == 'downloadFile' && q['file_id'] == originalId,
        ),
        hasLength(1),
      );
      expect(
        peer.requests.where(
          (q) =>
              q['@type'] == 'cancelDownloadFile' && q['file_id'] == originalId,
        ),
        isEmpty,
      );
    } finally {
      blocked.complete();
      expect((await saved).sha256, remote.sha256);
    }
    expect(await receiver.playbackRange(remote, 0, 3, CancellationToken()), [
      0,
      1,
      2,
    ]);
  });
}
