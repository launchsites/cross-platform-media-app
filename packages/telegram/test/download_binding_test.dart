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
  late Map<String, Object?> indexMessage;
  late Map mediaDocument;
  late int originalId;
  late String unique;
  const aliasId = 472819;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('studio-binding-refresh-');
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
    indexMessage = sender.cloud.messages.values.first;
    mediaMessage = sender.cloud.messages.values.last;
    mediaDocument = (mediaMessage['content'] as Map)['document'] as Map;
    final file = mediaDocument['document'] as Map;
    originalId = file['id'] as int;
    unique = (file['remote'] as Map)['unique_id'] as String;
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

  void moveFileId({String? remoteUnique}) {
    (mediaDocument['document'] as Map)['id'] = aliasId;
    sender.cloud.bytes[aliasId] = sender.cloud.bytes[originalId]!;
    peer.fileUniqueIds[aliasId] = remoteUnique ?? unique;
  }

  for (final mode in ['file ID', 'range reply', 'unknown reply size']) {
    test(
      'refreshes one exact authenticated association after a stale $mode',
      () async {
        final capped = mode == 'range reply';
        var rebound = false;
        peer.responseOverride = (request) {
          final method = capped ? 'downloadFile' : 'getFile';
          if (rebound ||
              request['@type'] != method ||
              request['file_id'] != originalId ||
              (capped && request['offset'] == 0)) {
            return null;
          }
          rebound = true;
          if (mode == 'unknown reply size')
            return nativeReply(originalId, size: 0);
          moveFileId();
          return nativeReply(aliasId);
        };
        final target = File(p.join(root.path, 'download.mp4'));
        await receiver.download(
          key: remote.key,
          destinationPath: target.path,
          cancellation: capped
              ? CancellationToken(bytesPerSecond: () => 2000000)
              : CancellationToken(),
          onProgress: (_) {},
        );
        expect(rebound, isTrue);
        expect(await sha256File(target), remote.sha256);
        expect(
          peer.requests.where(
            (request) => request['@type'] == 'getMessageLink',
          ),
          hasLength(2),
        );
      },
    );
  }

  for (final mismatch in [
    'unproven native ID',
    'unknown unique ID',
    'changed unique ID',
    'changed authenticated unique ID',
    'missing media message',
    'different media message',
    'different details link',
    'second inconsistent response',
  ]) {
    test(
      'fails closed on $mismatch without publishing or retrying repeatedly',
      () async {
        var intercepted = false;
        peer.responseOverride = (request) {
          if (request['@type'] != 'getFile') return null;
          if (mismatch == 'second inconsistent response' &&
              request['file_id'] == aliasId) {
            return nativeReply(aliasId, size: 0);
          }
          if (intercepted || request['file_id'] != originalId) return null;
          intercepted = true;
          switch (mismatch) {
            case 'unknown unique ID':
              return nativeReply(aliasId, stableId: '');
            case 'changed unique ID':
              return nativeReply(aliasId, stableId: 'different-file');
            case 'changed authenticated unique ID':
              moveFileId(remoteUnique: 'different-file');
            case 'missing media message':
              sender.cloud.messages.remove(mediaMessage['id']);
            case 'different media message':
              moveFileId();
              sender.cloud.messages.remove(mediaMessage['id']);
              final messageId = sender.cloud.nextMessageId++;
              mediaMessage['id'] = messageId;
              sender.cloud.messages[messageId] = mediaMessage;
            case 'different details link':
              moveFileId();
              sender.cloud.messages.remove(indexMessage['id']);
              final messageId = sender.cloud.nextMessageId++;
              indexMessage['id'] = messageId;
              sender.cloud.messages[messageId] = indexMessage;
              final caption =
                  (mediaMessage['content'] as Map)['caption'] as Map;
              final link =
                  ((caption['entities'] as List).single as Map)['type'] as Map;
              link['url'] = 'https://t.me/c/100/$messageId';
            case 'second inconsistent response':
              moveFileId();
          }
          return nativeReply(aliasId);
        };
        final target = File(p.join(root.path, 'must-not-exist.mp4'));
        await expectLater(
          receiver.download(
            key: remote.key,
            destinationPath: target.path,
            cancellation: CancellationToken(),
            onProgress: (_) {},
          ),
          throwsA(
            isA<ProviderFailure>().having(
              (error) => error.message,
              'safe message',
              'Telegram returned an inconsistent shared file. Refresh the library.',
            ),
          ),
        );
        expect(intercepted, isTrue);
        expect(await target.exists(), isFalse);
        expect(
          peer.requests.where(
            (request) =>
                request['@type'] == 'downloadFile' &&
                [originalId, aliasId].contains(request['file_id']),
          ),
          isEmpty,
        );
        final links = peer.requests.where(
          (request) => request['@type'] == 'getMessageLink',
        );
        expect(
          links,
          hasLength(switch (mismatch) {
            'unknown unique ID' || 'changed unique ID' => 1,
            _ => 2,
          }),
        );
      },
    );
  }

  for (final complete in [false, true]) {
    test(
      'unexpected matching native ${complete ? 'completion' : 'progress'} cannot change the binding',
      () async {
        final blocked = Completer<void>();
        peer.releaseWholeDownload = blocked.future;
        final started = Completer<void>();
        final increments = <int>[];
        final cancellation = CancellationToken();
        final target = File(p.join(root.path, 'bound-file.mp4'));
        final operation = receiver.download(
          key: remote.key,
          destinationPath: target.path,
          cancellation: cancellation,
          onProgress: (progress) {
            increments.add(progress.transferredBytes);
            if (!started.isCompleted) started.complete();
          },
        );
        final result = complete
            ? expectLater(
                operation,
                throwsA(
                  isA<ProviderFailure>().having(
                    (error) => error.message,
                    'safe message',
                    'Telegram changed the referenced file identity. Refresh the library.',
                  ),
                ),
              )
            : expectLater(operation, completion(isA<RemoteFile>()));
        try {
          await started.future.timeout(const Duration(seconds: 3));
          final active = peer.files[originalId]!;
          peer.update({
            '@type': 'updateFile',
            'file': {
              ...active,
              'remote': {'unique_id': 'unverified-update-file'},
              'local': {
                ...(active['local'] as Map),
                'downloaded_size': complete ? remote.bytes : 123456,
                'is_downloading_completed': complete,
              },
            },
          });
          if (!complete) blocked.complete();
          await result.timeout(const Duration(seconds: 3));
          expect(increments, isNot(contains(123456)));
          expect(await target.exists(), !complete);
          if (!complete) expect(await sha256File(target), remote.sha256);
          expect(
            peer.requests.where(
              (request) => request['@type'] == 'getMessageLink',
            ),
            hasLength(1),
          );
        } finally {
          cancellation.cancel();
          if (!blocked.isCompleted) blocked.complete();
          await result;
        }
      },
    );
  }
}
