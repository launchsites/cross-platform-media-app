import 'dart:convert';
import 'dart:io';
import 'dart:async';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:studio_storage/studio_storage.dart';
import 'package:studio_telegram/studio_telegram.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  late Directory root;
  late TestTdHost host;
  late TelegramAccount account;
  late TelegramStorageProvider provider;
  late File source;
  final accounts = <TelegramAccount>[];
  setUp(() async {
    root = await Directory.systemTemp.createTemp('studio-telegram-provider-');
    host = TestTdHost(Directory(p.join(root.path, 'sender')));
    account = await openTestAccount(host, TestSecrets());
    accounts.add(account);
    provider = TelegramStorageProvider(
      newPublicationVersion: 1,
      id: 'sender-workspace',
      account: account,
      chatId: -100100,
      workDirectory: Directory(p.join(root.path, 'work')),
      operationTimeout: const Duration(seconds: 5),
    );
    source = await File(
      p.join(root.path, 'ordinary.mp4'),
    ).writeAsBytes(List.generate(700000, (i) => i % 251));
  });
  tearDown(() async {
    for (final a in accounts.reversed) {
      await a.close();
    }
    accounts.clear();
    await root.delete(recursive: true);
  });
  Future<RemoteFile> upload({CancellationToken? cancellation}) =>
      provider.upload(
        sourcePath: source.path,
        key: 'capture/Part000.mp4',
        cancellation: cancellation ?? CancellationToken(),
        onProgress: (_) {},
        metadata: {
          'schemaVersion': 1,
          'kind': 'sharedFile',
          'displayName': 'Gameplay.mp4',
        },
      );

  Future<({TestTdHost host, TelegramStorageProvider provider})> receiverFor(
    String name, {
    Duration operationTimeout = const Duration(hours: 12),
  }) async {
    final peer = TestTdHost(
      Directory(p.join(root.path, name)),
      cloud: host.cloud,
    )..readOnly = true;
    final peerAccount = await openTestAccount(peer, TestSecrets());
    accounts.add(peerAccount);
    return (
      host: peer,
      provider: TelegramStorageProvider(
        newPublicationVersion: 1,
        id: name,
        account: peerAccount,
        chatId: -100100,
        workDirectory: Directory(p.join(root.path, '$name-work')),
        operationTimeout: operationTimeout,
      ),
    );
  }

  String captionOf(Map<String, Object?> message) =>
      ((message['content'] as Map)['caption'] as Map)['text'] as String;

  Map<String, Object?> legacyMedia(Map<String, Object?> original) => {
    ...Map<String, Object?>.from(jsonDecode(jsonEncode(original)) as Map),
    'can_be_saved': true,
  };

  Map documentFileOf(Map<String, Object?> message) =>
      ((message['content'] as Map)['document'] as Map)['document'] as Map;

  test('scrub packs stay outside the index and load only on demand', () async {
    final digest = sha256.convert([1]).toString();
    await provider.sendScrubPack(digest, source, CancellationToken());
    await provider.sendScrubPack(digest, source, CancellationToken());
    final sent = host.cloud.messages.values.single;
    expect(captionOf(sent), 'Playback previews');
    final peer = await receiverFor('scrub');
    expect(await peer.provider.list().toList(), isEmpty);
    expect(
      await peer.provider.fetchScrubPack(
        sha256.convert([2]).toString(),
        CancellationToken(),
      ),
      isNull,
    );
    final file = await peer.provider.fetchScrubPack(
      digest,
      CancellationToken(),
    );
    expect(await sha256File(file!), await sha256File(source));
  });

  test('scrub packs ignore a mismatched digest and oversized file', () async {
    final digest = sha256.convert([1]).toString();
    await provider.sendScrubPack(digest, source, CancellationToken());
    final sent = host.cloud.messages.values.single;
    final doc = (sent['content'] as Map)['document'] as Map;
    doc['file_name'] = 'StudioPreview-$digest-$digest.bin';
    final peer = await receiverFor('corrupt');
    expect(
      await peer.provider.fetchScrubPack(digest, CancellationToken()),
      isNull,
    );
    documentFileOf(sent)['size'] = 134217729;
    final peer2 = await receiverFor('oversize');
    expect(
      await peer2.provider.fetchScrubPack(digest, CancellationToken()),
      isNull,
    );
  });

  test(
    'short Telegram preview names allow checked ranges and avoid duplicate uploads',
    () async {
      host.shortenScrubName = true;
      final digest = sha256.convert([5]).toString();
      await provider.sendScrubPack(digest, source, CancellationToken());
      final peer = await receiverFor('short-scrub');
      final token = CancellationToken();
      expect(await peer.provider.fetchScrubPack(digest, token), isNull);
      expect(
        await peer.provider.fetchScrubRange(digest, 0, 16, token),
        (await source.readAsBytes()).sublist(0, 16),
      );
      await peer.provider.sendScrubPack(digest, source, token);
      final sent = host.cloud.messages.values.single;
      final doc = (sent['content'] as Map)['document'] as Map;
      doc['file_name'] = 'StudioPreview_${digest.substring(1)}.bin';
      final other = await receiverFor('invalid-short');
      expect(
        await other.provider.fetchScrubRange(digest, 0, 16, token),
        isNull,
      );
    },
  );

  test('scrub archive reads bounded ranges without a full download', () async {
    final digest = sha256.convert([5]).toString();
    final bytes = List.generate(6 * 1024 * 1024, (i) => i % 251);
    await source.writeAsBytes(bytes);
    await provider.sendScrubPack(digest, source, CancellationToken());
    final sent = host.cloud.messages.values.single;
    final doc = (sent['content'] as Map)['document'] as Map;
    expect(
      doc['file_name'],
      'StudioPreview-$digest-${sha256.convert(bytes)}.bin',
    );
    final peer = await receiverFor('ranges');
    final token = CancellationToken();
    expect(await peer.provider.list().toList(), isEmpty);
    expect(
      await peer.provider.fetchScrubRange(digest, 0, 16, token),
      bytes.sublist(0, 16),
    );
    final length = 1024 * 1024 + 15;
    expect(
      await peer.provider.fetchScrubRange(digest, 128, length, token),
      bytes.sublist(128, 128 + length),
    );
    expect(await peer.provider.fetchScrubRange(digest, -1, 16, token), isNull);
    expect(
      await peer.provider.fetchScrubRange(
        digest,
        0,
        4 * 1024 * 1024 + 1,
        token,
      ),
      isNull,
    );
    expect(
      await peer.provider.fetchScrubRange(digest, bytes.length, 16, token),
      isNull,
    );
    final queries = peer.host.requests.where(
      (q) => q['@type'] == 'downloadFile',
    );
    expect(queries.map((q) => q['limit']), [16, 1024 * 1024, 15]);
    expect(queries.map((q) => q['priority']), everyElement(1));
  });

  Map<String, Object?> staleLegacyMedia(Map<String, Object?> original) {
    final stale = legacyMedia(original);
    (documentFileOf(stale)['remote'] as Map)['unique_id'] = 'stale-unique';
    return stale;
  }

  test('legacy server search restores only the exact saved identity', () async {
    final remote = await upload();
    final original = host.cloud.messages.values.singleWhere(
      (message) => captionOf(message).contains('Studio file v1 '),
    );
    final peer = await receiverFor('refreshed-legacy');
    peer.host.responseOverride = (request) {
      if (request['@type'] == 'getMessage') return staleLegacyMedia(original);
      if (request['@type'] == 'searchChatMessages') {
        return {
          '@type': 'foundChatMessages',
          'messages': [
            legacyMedia(original)..['id'] = (original['id'] as int) + 1,
            legacyMedia(original),
          ],
        };
      }
      return null;
    };
    final listed = (await peer.provider.list().toList()).single;
    expect(listed.key, remote.key);
    expect(listed.sha256, remote.sha256);
    final request = peer.host.requests.singleWhere(
      (request) => request['@type'] == 'searchChatMessages',
    );
    expect(request, {
      '@type': 'searchChatMessages',
      '@extra': isA<String>(),
      'chat_id': original['chat_id'],
      'query': 'Studio',
      'from_message_id': original['id'],
      'offset': -1,
      'limit': 2,
    });
    final schema =
        jsonDecode(await File('upstream/td_api.selected.json').readAsString())
            as Map;
    final search = (schema['definitions'] as Map)['searchChatMessages'] as Map;
    expect(search['returnType'], 'FoundChatMessages');
    expect(
      (search['fields'] as Map).keys,
      containsAll(request.keys.where((key) => !key.startsWith('@'))),
    );

    final destination = p.join(root.path, 'restored-legacy.mp4');
    await peer.provider.download(
      key: listed.key,
      destinationPath: destination,
      cancellation: CancellationToken(),
      onProgress: (_) {},
    );
    expect(await sha256File(File(destination)), await sha256File(source));
  });

  test('legacy server search preserves all original exclusions', () async {
    await upload();
    final original = host.cloud.messages.values.singleWhere(
      (message) => captionOf(message).contains('Studio file v1 '),
    );
    final peer = await receiverFor('rejected-legacy-refresh');
    final mutations = <String, void Function(Map<String, Object?>)>{
      'message ID': (message) => message['id'] = -1,
      'channel': (message) => message['chat_id'] = -101100,
      'save permission': (message) => message['can_be_saved'] = false,
      'unknown permission': (message) => message.remove('can_be_saved'),
      'size': (message) => documentFileOf(message)['size'] = 1,
      'caption': (message) =>
          ((message['content'] as Map)['caption'] as Map)['text'] = 'Edited',
      'pending state': (message) => message['sending_state'] = {},
    };
    Future<void> expectExcluded({required bool searched}) async {
      peer.host.requests.clear();
      final errors = <Object>[];
      final listed = await peer.provider.list().handleError((Object error) {
        errors.add(error);
      }).toList();
      expect(listed, isEmpty);
      expect(errors, [isA<ProviderFailure>()]);
      expect(
        peer.host.requests.where(
          (request) => request['@type'] == 'searchChatMessages',
        ),
        hasLength(searched ? 1 : 0),
      );
    }

    for (final entry in mutations.entries) {
      final stale = staleLegacyMedia(original);
      entry.value(stale);
      peer.host.responseOverride = (request) =>
          request['@type'] == 'getMessage' ? stale : null;
      await expectExcluded(searched: false);
    }
    Map<String, Object?> changedMedia(
      void Function(Map<String, Object?>) mutate,
    ) {
      final message = legacyMedia(original);
      mutate(message);
      return message;
    }

    final badRows = [
      [],
      [legacyMedia(original), legacyMedia(original)],
      [legacyMedia(original), null, null],
      [staleLegacyMedia(original)],
      for (final mutate in mutations.values) [changedMedia(mutate)],
      [legacyMedia(original)..['@type'] = 'other'],
      [changedMedia((message) => documentFileOf(message)['@type'] = 'other')],
      [changedMedia((message) => documentFileOf(message)['id'] = 0)],
      [
        changedMedia((message) {
          final caption = (message['content'] as Map)['caption'] as Map;
          caption['text'] = 'Edited ${caption['text']}';
        }),
      ],
      [
        changedMedia((message) {
          (documentFileOf(message)['remote'] as Map).remove('unique_id');
        }),
      ],
    ];
    for (final rows in badRows) {
      peer.host.responseOverride = (request) => switch (request['@type']) {
        'getMessage' => staleLegacyMedia(original),
        'searchChatMessages' => {
          '@type': 'foundChatMessages',
          'messages': rows,
        },
        _ => null,
      };
      await expectExcluded(searched: true);
    }
  });

  test(
    'legacy server search has a per-scan budget and never repeats a message',
    () async {
      await source.writeAsString('small legacy test bytes');
      for (var i = 0; i < 10; i++) {
        await provider.upload(
          sourcePath: source.path,
          key: 'capture/legacy-$i.mp4',
          cancellation: CancellationToken(),
          onProgress: (_) {},
          metadata: {'schemaVersion': 1, 'kind': 'sharedFile'},
        );
      }
      final duplicateIndex = host.cloud.messages.values.last;
      final duplicateId = host.cloud.nextMessageId++;
      host.cloud.messages[duplicateId] = {...duplicateIndex, 'id': duplicateId};
      final peer = await receiverFor('bounded-legacy-refresh');
      peer.host.responseOverride = (request) => switch (request['@type']) {
        'getMessage' => staleLegacyMedia(
          host.cloud.messages[request['message_id']]!,
        ),
        'searchChatMessages' => {
          '@type': 'error',
          'code': 503,
          'message': 'TEST_OPTIONAL_SEARCH_UNAVAILABLE',
        },
        _ => null,
      };
      final errors = <Object>[];
      final listed = await peer.provider.list().handleError((Object error) {
        errors.add(error);
      }).toList();
      expect(listed, isEmpty);
      expect(errors, hasLength(11));
      expect(errors, everyElement(isA<ProviderFailure>()));
      final searched = peer.host.requests
          .where((request) => request['@type'] == 'searchChatMessages')
          .map((request) => request['from_message_id'])
          .toList();
      expect(searched, hasLength(8));
      expect(searched.toSet(), hasLength(8));
    },
  );

  test(
    'independent peers index normalized truncated legacy names and download exact originals',
    () async {
      final remote = await upload();
      final indexMessage = host.cloud.messages.values.singleWhere(
        (message) =>
            (((message['content'] as Map)['caption'] as Map)['text'] as String)
                .startsWith('Studio index v1 '),
      );
      final content = indexMessage['content'] as Map;
      final document = content['document'] as Map;
      final fileId = (document['document'] as Map)['id'] as int;
      final token = ((content['caption'] as Map)['text'] as String).substring(
        'Studio index v1 '.length,
      );
      final names = [
        'Recording_Index_${token.substring(0, 47)}.json',
        'Recording Index-${token.substring(0, 48)}.json',
        'Recording Index-${token.substring(0, 47)}.json',
        'Recording_Index_${token.substring(0, 48)}.json',
        'Recording Index-$token.json',
        'Recording_Index_$token.json',
        'StudioIndex${token.substring(0, 32)}.json',
      ];
      for (var i = 0; i < names.length; i++) {
        // The received message field is authoritative, not the sender's local
        // filename. Model the real normalized/truncated native response here.
        document['file_name'] = names[i];
        host.cloud.names[fileId] = names[i];
        final peer = await receiverFor('legacy-peer-$i');
        final errors = <Object>[];
        final listed = await peer.provider.list().handleError((Object error) {
          errors.add(error);
        }).toList();
        expect(errors, isEmpty, reason: names[i]);
        expect(listed.single.sha256, remote.sha256, reason: names[i]);
        final target = p.join(root.path, 'legacy-download-$i.mp4');
        await peer.provider.download(
          key: remote.key,
          destinationPath: target,
          cancellation: CancellationToken(),
          onProgress: (_) {},
        );
        expect(await sha256File(File(target)), await sha256File(source));
      }
      expect(host.cloud.messages, hasLength(2));
      expect(await source.length(), 700000);
    },
  );

  test('index names accept only bounded caption-derived aliases', () async {
    await upload();
    final indexMessage = host.cloud.messages.values.singleWhere(
      (message) =>
          (((message['content'] as Map)['caption'] as Map)['text'] as String)
              .startsWith('Studio index v1 '),
    );
    final content = indexMessage['content'] as Map;
    final document = content['document'] as Map;
    final token = ((content['caption'] as Map)['text'] as String).substring(
      'Studio index v1 '.length,
    );
    final otherToken = '${token[0] == 'a' ? 'b' : 'a'}${token.substring(1)}';
    final names = [
      for (final length in [0, 31, 32, 46, 49, 63])
        'Recording_Index_${token.substring(0, length)}.json',
      'Recording_Index_${otherToken.substring(0, 47)}.json',
      'Recording Index-$token.JSON',
      '../Recording Index-$token.json',
      'OtherIndex${token.substring(0, 32)}.json',
      'StudioIndex${token.substring(0, 31)}.json',
      'StudioIndex${otherToken.substring(0, 32)}.json',
    ];
    for (var i = 0; i < names.length; i++) {
      document['file_name'] = names[i];
      final peer = await receiverFor('invalid-name-peer-$i');
      final errors = <Object>[];
      final listed = await peer.provider.list().handleError((Object error) {
        errors.add(error);
      }).toList();
      expect(listed, isEmpty, reason: names[i]);
      expect(errors, hasLength(1), reason: names[i]);
      expect(errors.single, isA<ProviderFailure>());
      expect(
        peer.host.requests.any((r) => r['@type'] == 'downloadFile'),
        isFalse,
        reason: 'Reject an unknown filename before downloading its contents.',
      );
    }
  });

  test(
    'legacy index aliases still require the full caption token and exact media reference',
    () async {
      await upload();
      final indexMessage = host.cloud.messages.values.singleWhere(
        (message) =>
            (((message['content'] as Map)['caption'] as Map)['text'] as String)
                .startsWith('Studio index v1 '),
      );
      final content = indexMessage['content'] as Map;
      final document = content['document'] as Map;
      final fileId = (document['document'] as Map)['id'] as int;
      final token = ((content['caption'] as Map)['text'] as String).substring(
        'Studio index v1 '.length,
      );
      final originalEnvelope = utf8.decode(host.cloud.bytes[fileId]!);
      document['file_name'] = 'Recording_Index_${token.substring(0, 47)}.json';
      final caption = content['caption'] as Map;
      final otherToken =
          '${token.substring(0, 63)}${token[63] == 'a' ? 'b' : 'a'}';
      for (var i = 0; i < 4; i++) {
        caption['text'] = 'Studio index v1 ${i == 0 ? otherToken : token}';
        final envelope = jsonDecode(originalEnvelope) as Map;
        if (i == 1)
          (envelope['telegram'] as Map)['uniqueId'] = 'wrong-unique-id';
        if (i == 2) (envelope['telegram'] as Map)['chatId'] = -100999;
        if (i == 3) {
          final file = envelope['file'] as Map;
          final hash = file['sha256'] as String;
          file['sha256'] = '${hash[0] == 'a' ? 'b' : 'a'}${hash.substring(1)}';
        }
        host.cloud.bytes[fileId] = utf8.encode(jsonEncode(envelope));
        final peer = await receiverFor('invalid-binding-peer-$i');
        final errors = <Object>[];
        final listed = await peer.provider.list().handleError((Object error) {
          errors.add(error);
        }).toList();
        expect(listed, isEmpty, reason: 'Binding mutation $i');
        expect(errors, hasLength(1), reason: 'Binding mutation $i');
        expect(errors.single, isA<ProviderFailure>());
        expect(
          peer.host.requests
              .where((r) => r['@type'] == 'getMessage')
              .every((r) => r['chat_id'] == -100100),
          isTrue,
        );
      }
    },
  );

  test(
    'confirmed ordinary documents and readable JSON survive independent peer indexing and exact download',
    () async {
      final progress = <TransferProgress>[];
      final remote = await provider.upload(
        sourcePath: source.path,
        key: 'capture/Part000.mp4',
        cancellation: CancellationToken(),
        onProgress: progress.add,
        metadata: {
          'schemaVersion': 1,
          'kind': 'sharedFile',
          'displayName': 'Gameplay.mp4',
        },
      );
      expect(remote.sha256, await sha256File(source));
      expect(progress.last.transferredBytes, await source.length());
      expect(host.cloud.messages, hasLength(2));
      expect(provider.capabilities.independentIntegrityVerification, isFalse);
      final sendRequests = host.requests.where(
        (r) => r['@type'] == 'sendMessage',
      );
      expect(
        sendRequests.every(
          (r) =>
              (r['input_message_content'] as Map)['@type'] ==
              'inputMessageDocument',
        ),
        isTrue,
      );
      expect(
        sendRequests.every(
          (r) =>
              (((r['input_message_content'] as Map)['document'])
                  as Map)['disable_content_type_detection'] ==
              true,
        ),
        isTrue,
      );
      final jsonId = host.cloud.names.keys.singleWhere(
        (id) => host.cloud.names[id]!.endsWith('.json'),
      );
      final indexName = host.cloud.names[jsonId]!;
      expect(
        p.basenameWithoutExtension(indexName).length,
        lessThanOrEqualTo(64),
      );
      expect(indexName, matches(RegExp(r'^[A-Za-z0-9]+\.json$')));
      final envelope =
          jsonDecode(utf8.decode(host.cloud.bytes[jsonId]!)) as Map;
      expect(envelope['kind'], 'studioTelegramFile');
      expect((envelope['file'] as Map)['key'], remote.key);
      final receiverHost = TestTdHost(
        Directory(p.join(root.path, 'receiver')),
        cloud: host.cloud,
      )..readOnly = true;
      final receiverAccount = await openTestAccount(
        receiverHost,
        TestSecrets(),
      );
      accounts.add(receiverAccount);
      final receiver = TelegramStorageProvider(
        newPublicationVersion: 1,
        id: 'independent-receiver-workspace',
        account: receiverAccount,
        chatId: -100100,
        workDirectory: Directory(p.join(root.path, 'receiver-work')),
      );
      final listed = await receiver.list().toList();
      expect(listed.single.providerId, 'independent-receiver-workspace');
      expect(listed.single.sha256, remote.sha256);
      final target = p.join(root.path, 'downloaded.mp4');
      await receiver.download(
        key: remote.key,
        destinationPath: target,
        cancellation: CancellationToken(),
        onProgress: (_) {},
      );
      expect(await File(target).readAsBytes(), await source.readAsBytes());
      final chunks = receiverHost.requests
          .where((r) => r['@type'] == 'downloadFile' && r['file_id'] != jsonId)
          .toList();
      expect(chunks, hasLength(1));
      expect(chunks.single['offset'], 0);
      expect(chunks.single['limit'], 0);
      final index = receiverHost.requests.singleWhere(
        (r) => r['@type'] == 'downloadFile' && r['file_id'] == jsonId,
      );
      expect(index['limit'], inInclusiveRange(1, 256 * 1024));
      expect(await source.exists(), isTrue);
      expect(host.requests.any((r) => r['@type'] == 'deleteMessages'), isFalse);
    },
  );

  test(
    'partial publication retries reconcile acknowledged media without a duplicate document',
    () async {
      host.failIndexSendOnce = true;
      await expectLater(
        upload(),
        throwsA(
          isA<ProviderFailure>().having(
            (e) => e.retryable,
            'retryable',
            isTrue,
          ),
        ),
      );
      expect(host.cloud.messages, hasLength(1));
      final reopened = TelegramStorageProvider(
        newPublicationVersion: 1,
        id: 'sender-workspace',
        account: account,
        chatId: -100100,
        workDirectory: provider.workDirectory,
      );
      final remote = await reopened.upload(
        sourcePath: source.path,
        key: 'capture/Part000.mp4',
        cancellation: CancellationToken(),
        onProgress: (_) {},
        metadata: {
          'schemaVersion': 1,
          'kind': 'sharedFile',
          'displayName': 'Gameplay.mp4',
        },
      );
      expect(host.cloud.messages, hasLength(2));
      expect((await reopened.list().toList()).single.sha256, remote.sha256);
      await upload();
      expect(host.cloud.messages, hasLength(2));
      expect(await source.length(), 700000);
    },
  );

  test(
    'native file updates preceding stale download responses retain completed and range state',
    () async {
      final remote = await upload();
      final receiverHost = TestTdHost(
        Directory(p.join(root.path, 'receiver')),
        cloud: host.cloud,
      )..staleDownloadResponses = true;
      final receiverAccount = await openTestAccount(
        receiverHost,
        TestSecrets(),
      );
      accounts.add(receiverAccount);
      final receiver = TelegramStorageProvider(
        newPublicationVersion: 1,
        id: 'receiver',
        account: receiverAccount,
        chatId: -100100,
        workDirectory: Directory(p.join(root.path, 'receiver-work')),
        operationTimeout: const Duration(seconds: 2),
      );
      final target = p.join(root.path, 'outdated-response.mp4');
      await receiver.download(
        key: remote.key,
        destinationPath: target,
        cancellation: CancellationToken(),
        onProgress: (_) {},
      );
      expect(await sha256File(File(target)), remote.sha256);
      expect(receiverHost.requests.any((r) => r['@type'] == 'getFile'), isTrue);
    },
  );

  test(
    'unrestricted media waits for native updates and cancellation owns one request',
    () async {
      final remote = await upload();
      final peer = await receiverFor('unrestricted-peer');
      final mediaId = host.cloud.names.keys.singleWhere(
        (id) => host.cloud.names[id] == 'Part000.mp4',
      );
      final blocked = Completer<void>();
      peer.host.releaseWholeDownload = blocked.future;
      final observed = <int>[];
      final firstUpdate = Completer<void>();
      final cancellation = CancellationToken(
        beforeBytes: (bytes) async {
          // The small details read keeps a bounded request. The whole file
          // does not charge the unlimited queue's byte hook per range.
          expect(bytes, lessThan(256 * 1024));
        },
        bytesPerSecond: () => null,
      );
      final target = File(p.join(root.path, 'unrestricted.mp4'));
      final operation = peer.provider.download(
        key: remote.key,
        destinationPath: target.path,
        cancellation: cancellation,
        onProgress: (progress) {
          observed.add(progress.transferredBytes);
          if (!firstUpdate.isCompleted) firstUpdate.complete();
        },
      );
      final cancelled = expectLater(
        operation,
        throwsA(isA<TransferCancellation>()),
      );
      try {
        await firstUpdate.future.timeout(const Duration(seconds: 3));
        final same = peer.host.files[mediaId]!;
        for (var repeat = 0; repeat < 3; repeat++) {
          peer.host.update({'@type': 'updateFile', 'file': same});
        }
        await Future<void>.delayed(const Duration(milliseconds: 120));
        expect(observed, [0]);
        expect(await target.exists(), isFalse);
        cancellation.cancel();
        await cancelled;
        final first = peer.host.requests.where(
          (r) => r['@type'] == 'downloadFile' && r['file_id'] == mediaId,
        );
        expect(first, hasLength(1));
        expect(first.single['limit'], 0);
        expect(
          peer.host.requests.where(
            (r) =>
                r['@type'] == 'cancelDownloadFile' && r['file_id'] == mediaId,
          ),
          hasLength(1),
        );
        expect(await target.exists(), isFalse);

        peer.host.releaseWholeDownload = null;
        blocked.complete();
        await peer.provider.download(
          key: remote.key,
          destinationPath: target.path,
          cancellation: CancellationToken(),
          onProgress: (_) {},
        );
        expect(await sha256File(target), remote.sha256);
        expect(first, hasLength(2));
      } finally {
        cancellation.cancel();
        if (!blocked.isCompleted) blocked.complete();
        await cancelled;
      }
    },
  );

  test(
    'a whole download without native updates times out and releases its request',
    () async {
      final remote = await upload();
      final peer = await receiverFor(
        'timed-out-whole-file',
        operationTimeout: const Duration(milliseconds: 300),
      );
      final blocked = Completer<void>();
      peer.host.releaseWholeDownload = blocked.future;
      final target = File(p.join(root.path, 'timed-out-file.mp4'));
      final mediaId = host.cloud.names.keys.singleWhere(
        (id) => host.cloud.names[id] == 'Part000.mp4',
      );
      try {
        await expectLater(
          peer.provider
              .download(
                key: remote.key,
                destinationPath: target.path,
                cancellation: CancellationToken(),
                onProgress: (_) {},
              )
              .timeout(const Duration(seconds: 3)),
          throwsA(
            isA<ProviderFailure>().having(
              (error) => error.message,
              'timeout message',
              contains('download timed out'),
            ),
          ),
        );
        expect(
          peer.host.requests.where(
            (r) =>
                r['@type'] == 'cancelDownloadFile' && r['file_id'] == mediaId,
          ),
          hasLength(1),
        );
        expect(await target.exists(), isFalse);
      } finally {
        blocked.complete();
      }
    },
  );

  test(
    'a cancelled queued cache reader never cancels another reader native download',
    () async {
      final remote = await upload();
      final receiverHost = TestTdHost(
        Directory(p.join(root.path, 'receiver')),
        cloud: host.cloud,
      );
      final receiverAccount = await openTestAccount(
        receiverHost,
        TestSecrets(),
      );
      accounts.add(receiverAccount);
      final receiver = TelegramStorageProvider(
        newPublicationVersion: 1,
        id: 'receiver',
        account: receiverAccount,
        chatId: -100100,
        workDirectory: Directory(p.join(root.path, 'receiver-work')),
      );
      final entered = Completer<void>(), release = Completer<void>();
      final firstToken = CancellationToken(
        beforeBytes: (bytes) async {
          if (bytes >= 256 * 1024 && !entered.isCompleted) {
            entered.complete();
            await release.future;
          }
        },
      );
      final first = receiver.download(
        key: remote.key,
        destinationPath: p.join(root.path, 'first.mp4'),
        cancellation: firstToken,
        onProgress: (_) {},
      );
      try {
        await entered.future.timeout(const Duration(seconds: 3));
        final secondToken = CancellationToken();
        final second = receiver.download(
          key: remote.key,
          destinationPath: p.join(root.path, 'second.mp4'),
          cancellation: secondToken,
          onProgress: (_) {},
        );
        await Future<void>.delayed(const Duration(milliseconds: 30));
        secondToken.cancel();
        await expectLater(second, throwsA(isA<TransferCancellation>()));
        expect(await File(p.join(root.path, 'second.mp4')).exists(), isFalse);
        release.complete();
        await first;
        expect(
          await sha256File(File(p.join(root.path, 'first.mp4'))),
          remote.sha256,
        );
        final mediaId = host.cloud.names.keys.singleWhere(
          (id) => host.cloud.names[id] == 'Part000.mp4',
        );
        final ranges = receiverHost.requests.where(
          (r) => r['@type'] == 'downloadFile' && r['file_id'] == mediaId,
        );
        expect(ranges.map((r) => r['offset']), [0, 262144, 524288]);
        expect(ranges.map((r) => r['limit']), [262144, 262144, 175712]);
        expect(
          receiverHost.requests.where(
            (r) =>
                r['@type'] == 'cancelDownloadFile' && r['file_id'] == mediaId,
          ),
          hasLength(1),
        );
      } finally {
        if (!release.isCompleted) release.complete();
        await first;
      }
    },
  );

  test(
    'generation byte pacing cancels before publication and leaves original intact',
    () async {
      var fed = 0;
      final cancellation = CancellationToken(
        beforeBytes: (bytes) async {
          fed += bytes;
        },
        bytesPerSecond: () => 64000,
      );
      host.beforeRequest = (request) {
        if (request['@type'] == 'setFileGenerationProgress') {
          cancellation.cancel();
        }
      };
      final hash = await sha256File(source);
      await expectLater(
        upload(cancellation: cancellation),
        throwsA(isA<TransferCancellation>()),
      );
      expect(fed, greaterThan(0));
      expect(
        host.requests.any((r) => r['@type'] == 'setFileGenerationProgress'),
        isTrue,
      );
      expect(host.requests.any((r) => r['@type'] == 'sendMessage'), isFalse);
      expect(
        host.requests.any((r) => r['@type'] == 'cancelPreliminaryUploadFile'),
        isTrue,
      );
      expect(host.cloud.messages, isEmpty);
      expect(await sha256File(source), hash);
    },
  );

  test(
    'normal native generation-stop before finish acknowledgement is not a failure',
    () async {
      host.beforeRequest = (q) {
        if (q['@type'] == 'finishFileGeneration' && q['error'] == null) {
          host.update({
            '@type': 'updateFileGenerationStop',
            'generation_id': q['generation_id'],
          });
        }
      };
      expect((await upload()).bytes, 700000);
      expect(host.cloud.messages, hasLength(2));
    },
  );

  test(
    'local completion update cannot race the generation acknowledgement',
    () async {
      final gate = Completer<void>();
      host.finishGenerationAck = gate.future;
      final sending = upload();
      bool dispatchedEarly = false;
      try {
        final limit = DateTime.now().add(const Duration(seconds: 3));
        while (host.completedGeneration.isEmpty) {
          if (DateTime.now().isAfter(limit)) fail('Generation did not finish.');
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        await Future<void>.delayed(const Duration(milliseconds: 200));
        dispatchedEarly = host.requests.any((r) => r['@type'] == 'sendMessage');
      } finally {
        gate.complete();
      }
      expect((await sending).bytes, 700000);
      expect(dispatchedEarly, isFalse);
      expect(host.cloud.messages, hasLength(2));
    },
  );

  test(
    'full preliminary payload confirmation precedes dispatch without requiring completed-message flag',
    () async {
      host.withholdUploadPayload = true;
      final sending = upload();
      final deadline = DateTime.now().add(const Duration(seconds: 3));
      while (host.completedGeneration.isEmpty) {
        if (DateTime.now().isAfter(deadline))
          fail('Native generation did not finish.');
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      await Future<void>.delayed(const Duration(milliseconds: 75));
      expect(host.requests.any((r) => r['@type'] == 'sendMessage'), isFalse);
      final fileId = host.completedGeneration.single;
      final file = host.files[fileId]!;
      expect((file['remote'] as Map)['is_uploading_completed'], isFalse);
      file['remote'] = {...(file['remote'] as Map), 'uploaded_size': 700000};
      host.withholdUploadPayload = false;
      host.update({'@type': 'updateFile', 'file': file});
      expect((await sending).bytes, 700000);
      expect(host.cloud.messages, hasLength(2));
    },
  );

  test(
    'a fully cached generated file can retry without another generation-start update',
    () async {
      host.reuseGeneratedFiles = true;
      host.failNextDocumentSend = true;
      await expectLater(upload(), throwsA(isA<ProviderFailure>()));
      expect(host.cloud.messages, isEmpty);
      final generationStarts = host.requests
          .where((r) => r['@type'] == 'finishFileGeneration')
          .length;
      final remote = await upload();
      expect(remote.bytes, 700000);
      expect(host.cloud.messages, hasLength(2));
      expect(
        host.requests.where((r) => r['@type'] == 'finishFileGeneration'),
        hasLength(generationStarts + 1),
        reason:
            'Only the new metadata document requires generation; the media bytes were cached.',
      );
    },
  );

  test(
    'retry reports the latest native progress after checking cached bytes',
    () async {
      host.reuseGeneratedFiles = true;
      host.failNextDocumentSend = true;
      await expectLater(upload(), throwsA(isA<ProviderFailure>()));
      final cached = host.files[host.completedGeneration.single]!;
      final seen = <int>[];
      var resumed = false;
      host.responseOverride = (q) {
        if (q['@type'] != 'preliminaryUploadFile' || resumed) return null;
        resumed = true;
        // A new update arrives while the provider is awaiting local SHA-256.
        Timer.run(() => host.update({'@type': 'updateFile', 'file': cached}));
        return {
          ...cached,
          'remote': {...(cached['remote'] as Map), 'uploaded_size': 1024},
        };
      };
      await provider.upload(
        sourcePath: source.path,
        key: 'capture/Part000.mp4',
        cancellation: CancellationToken(),
        onProgress: (p) => seen.add(p.transferredBytes),
        metadata: {
          'schemaVersion': 1,
          'kind': 'sharedFile',
          'displayName': 'Gameplay.mp4',
        },
      );
      expect(resumed, isTrue);
      expect(seen.first, 700000);
      expect(host.cloud.messages, hasLength(2));
    },
  );

  test(
    'persistent SQLite transfer queue recovers a paused Telegram upload with confirmed real byte progress',
    () async {
      final path = p.join(root.path, 'transfers.sqlite');
      var database = TransferDatabase.open(path);
      var queue = TransferQueue(
        database: database,
        providers: {provider.id: provider},
      );
      final job = queue.enqueueUpload(
        id: 'durable-telegram-part',
        providerId: provider.id,
        sourcePath: source.path,
        remoteKey: 'capture/Part000.mp4',
        metadata: {
          'schemaVersion': 1,
          'kind': 'sharedFile',
          'displayName': 'Gameplay.mp4',
        },
      );
      queue.pause(job.id);
      await queue.close();
      database.close();
      database = TransferDatabase.open(path);
      queue = TransferQueue(
        database: database,
        providers: {provider.id: provider},
      );
      try {
        queue.recoverInterrupted();
        expect(database.get(job.id)!.status, TransferStatus.paused);
        queue.resume(job.id);
        queue.start();
        await queue.awaitCompleted([
          job.id,
        ], timeout: const Duration(seconds: 10));
        final completed = database.get(job.id)!;
        expect(completed.transferredBytes, await source.length());
        expect(completed.remoteFile!.sha256, await sha256File(source));
        expect(host.cloud.messages, hasLength(2));
        expect(await source.exists(), isTrue);
      } finally {
        await queue.close();
        database.close();
      }
    },
  );

  test(
    'signed-out account waits for its actual ready event without spending retry attempts',
    () async {
      host.nextErrorCode = 401;
      host.nextErrorMessage = 'SESSION_EXPIRED';
      await expectLater(
        provider.checkAvailable(),
        throwsA(
          isA<ProviderFailure>().having(
            (e) => e.requiresAuthentication,
            'explicit account event required',
            isTrue,
          ),
        ),
      );
      host.auth('authorizationStateWaitPhoneNumber');
      final database = TransferDatabase.open(
        p.join(root.path, 'auth-transfers.sqlite'),
      );
      final queue = TransferQueue(
        database: database,
        providers: {provider.id: provider},
        maximumAttempts: 1,
        baseRetryDelay: const Duration(milliseconds: 1),
      );
      try {
        final job = queue.enqueueUpload(
          providerId: provider.id,
          sourcePath: source.path,
          remoteKey: 'capture/Part000.mp4',
          id: 'login-required',
          metadata: {
            'schemaVersion': 1,
            'kind': 'sharedFile',
            'displayName': 'Gameplay.mp4',
          },
        );
        queue.start();
        final deadline = DateTime.now().add(const Duration(seconds: 3));
        while (database.get(job.id)!.status !=
            TransferStatus.waitingForProvider) {
          if (DateTime.now().isAfter(deadline))
            fail('Account authentication wait was not persisted.');
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        await Future<void>.delayed(const Duration(milliseconds: 60));
        final waiting = database.get(job.id)!;
        expect(waiting.attempts, 0);
        expect(waiting.nextAttemptUtc, isNull);
        expect(waiting.status, TransferStatus.waitingForProvider);
        expect(host.cloud.messages, isEmpty);
        host.auth('authorizationStateReady');
        queue.providerAvailable(provider.id);
        await queue.awaitCompleted([
          job.id,
        ], timeout: const Duration(seconds: 5));
        expect(database.get(job.id)!.attempts, 1);
        expect(
          database.get(job.id)!.remoteFile!.sha256,
          await sha256File(source),
        );
        expect(host.cloud.messages, hasLength(2));
      } finally {
        await queue.close();
        database.close();
      }
    },
  );

  test(
    'same-length source mutation during generation is rejected before send',
    () async {
      var mutated = false;
      final token = CancellationToken(
        beforeBytes: (_) async {
          if (!mutated) {
            mutated = true;
            await source.writeAsBytes(List.filled(700000, 42), flush: true);
          }
        },
      );
      await expectLater(
        upload(cancellation: token),
        throwsA(isA<ProviderFailure>()),
      );
      expect(host.cloud.messages, isEmpty);
      expect(host.requests.any((r) => r['@type'] == 'sendMessage'), isFalse);
    },
  );

  test(
    'removed original is unavailable even when its metadata message remains',
    () async {
      final remote = await upload();
      final originalId = host.cloud.messages.entries
          .singleWhere(
            (e) =>
                !(((e.value['content'] as Map)['caption'] as Map)['text']
                        as String)
                    .startsWith('Studio index'),
          )
          .key;
      host.cloud.messages.remove(originalId);
      expect(await provider.list().toList(), isEmpty);
      expect(await provider.metadata(remote.key), isNull);
      await expectLater(
        provider.download(
          key: remote.key,
          destinationPath: p.join(root.path, 'missing.mp4'),
          cancellation: CancellationToken(),
          onProgress: (_) {},
        ),
        throwsA(isA<ProviderFailure>()),
      );
      expect(await source.exists(), isTrue);
    },
  );

  test(
    'corrupt downloaded bytes fail SHA validation and never replace another local file',
    () async {
      final remote = await upload();
      final dataId = host.cloud.names.keys.singleWhere(
        (id) => host.cloud.names[id] == 'Part000.mp4',
      );
      host.cloud.bytes[dataId] = List.filled(700000, 99);
      final receiverHost = TestTdHost(
        Directory(p.join(root.path, 'receiver')),
        cloud: host.cloud,
      );
      final receiverAccount = await openTestAccount(
        receiverHost,
        TestSecrets(),
      );
      accounts.add(receiverAccount);
      final receiver = TelegramStorageProvider(
        newPublicationVersion: 1,
        id: 'receiver',
        account: receiverAccount,
        chatId: -100100,
        workDirectory: Directory(p.join(root.path, 'receiver-work')),
      );
      final target = p.join(root.path, 'corrupt.mp4');
      await expectLater(
        receiver.download(
          key: remote.key,
          destinationPath: target,
          cancellation: CancellationToken(),
          onProgress: (_) {},
        ),
        throwsA(isA<ProviderFailure>()),
      );
      expect(await File(target).exists(), isFalse);
      final occupied = await File(
        p.join(root.path, 'occupied.mp4'),
      ).writeAsString('Keep my original');
      await expectLater(
        receiver.download(
          key: remote.key,
          destinationPath: occupied.path,
          cancellation: CancellationToken(),
          onProgress: (_) {},
        ),
        throwsA(isA<ProviderFailure>()),
      );
      expect(await occupied.readAsString(), 'Keep my original');
    },
  );

  test(
    'private destinations and flood waits fail honestly without unrelated account actions',
    () async {
      host.readOnly = true;
      await expectLater(upload(), throwsA(isA<ProviderFailure>()));
      host.readOnly = false;
      host.nextErrorCode = 429;
      host.nextErrorMessage = 'FLOOD_WAIT_42';
      await expectLater(
        upload(),
        throwsA(
          isA<ProviderFailure>().having(
            (e) => e.retryAfter,
            'flood wait',
            const Duration(seconds: 42),
          ),
        ),
      );
      expect(host.cloud.messages, isEmpty);
      expect(
        host.requests.any(
          (r) => {
            'createNewSupergroupChat',
            'addChatMember',
            'checkAuthenticationBotToken',
            'deleteMessages',
          }.contains(r['@type']),
        ),
        isFalse,
      );
      await expectLater(
        provider.upload(
          sourcePath: source.path,
          key: '../private.mp4',
          cancellation: CancellationToken(),
          onProgress: (_) {},
        ),
        throwsA(isA<ProviderFailure>()),
      );
    },
  );

  test(
    'durable ambiguous-send journal refuses a second send when delivery cannot be confirmed',
    () async {
      await provider.workDirectory.create(recursive: true);
      final hash = await sha256File(source);
      final token = sha256
          .convert(utf8.encode('-100100\ncapture/Part000.mp4\n$hash'))
          .toString();
      final caption = 'Gameplay.mp4\nStudio file v1 $token $hash';
      final journal = File(
        p.join(
          provider.workDirectory.path,
          'Delivery-${sha256.convert(utf8.encode('-100100:$token'))}.json',
        ),
      );
      await journal.writeAsString(
        jsonEncode({
          'schemaVersion': 1,
          'chatId': -100100,
          'conversion': token,
          'captionHash': sha256.convert(utf8.encode(caption)).toString(),
          'messageId': null,
        }),
      );
      await expectLater(
        upload(),
        throwsA(
          isA<ProviderFailure>()
              .having((e) => e.retryable, 'reconcile', isTrue)
              .having(
                (e) => e.message,
                'duplicate withheld',
                contains('no duplicate'),
              ),
        ),
      );
      expect(host.requests.any((r) => r['@type'] == 'sendMessage'), isFalse);
      expect(await journal.exists(), isTrue);
      expect(await source.exists(), isTrue);
    },
  );

  test(
    'malformed index field types are isolated and cannot select another channel',
    () async {
      await upload();
      await provider.upload(
        sourcePath: source.path,
        key: 'capture/Part001.mp4',
        cancellation: CancellationToken(),
        onProgress: (_) {},
        metadata: {
          'schemaVersion': 1,
          'kind': 'sharedFile',
          'displayName': 'Second.mp4',
        },
      );
      final indexes = host.cloud.names.keys
          .where((id) => host.cloud.names[id]!.endsWith('.json'))
          .toList();
      final bad =
          jsonDecode(utf8.decode(host.cloud.bytes[indexes.first]!)) as Map;
      (bad['file'] as Map)['providerId'] = 123;
      (bad['telegram'] as Map)['chatId'] = -100999;
      host.cloud.bytes[indexes.first] = utf8.encode(jsonEncode(bad));
      final receiverHost = TestTdHost(
        Directory(p.join(root.path, 'receiver')),
        cloud: host.cloud,
      );
      final receiverAccount = await openTestAccount(
        receiverHost,
        TestSecrets(),
      );
      accounts.add(receiverAccount);
      final receiver = TelegramStorageProvider(
        newPublicationVersion: 1,
        id: 'receiver',
        account: receiverAccount,
        chatId: -100100,
        workDirectory: Directory(p.join(root.path, 'receiver-work')),
      );
      final errors = <Object>[];
      final good = await receiver.list().handleError((Object error) {
        errors.add(error);
      }).toList();
      expect(errors, hasLength(1));
      expect(errors.single, isA<ProviderFailure>());
      expect(good.single.key, 'capture/Part001.mp4');
      expect(
        receiverHost.requests
            .where((r) => r['@type'] == 'getMessage')
            .every((r) => r['chat_id'] == -100100),
        isTrue,
      );
    },
  );

  test(
    'a real H264 AAC MP4 remains ordinary playable original bytes after sharing',
    () async {
      final video = File(p.join(root.path, 'real-gameplay.mp4'));
      final generated = await Process.run('ffmpeg', [
        '-v',
        'error',
        '-nostdin',
        '-n',
        '-f',
        'lavfi',
        '-i',
        'testsrc2=size=64x64:rate=30:duration=0.2',
        '-f',
        'lavfi',
        '-i',
        'sine=frequency=440:sample_rate=48000:duration=0.2',
        '-c:v',
        'libx264',
        '-threads',
        '1',
        '-preset',
        'ultrafast',
        '-pix_fmt',
        'yuv420p',
        '-c:a',
        'aac',
        '-shortest',
        video.path,
      ]);
      expect(generated.exitCode, 0, reason: generated.stderr.toString());
      final remote = await provider.upload(
        sourcePath: video.path,
        key: 'capture/actual.mp4',
        cancellation: CancellationToken(),
        onProgress: (_) {},
        metadata: {
          'schemaVersion': 1,
          'kind': 'sharedFile',
          'displayName': 'Actual gameplay.mp4',
        },
      );
      final dataId = host.cloud.names.keys.singleWhere(
        (id) => host.cloud.names[id] == 'actual.mp4',
      );
      expect(host.cloud.bytes[dataId], await video.readAsBytes());
      final target = p.join(root.path, 'verified.mp4');
      await provider.download(
        key: remote.key,
        destinationPath: target,
        cancellation: CancellationToken(),
        onProgress: (_) {},
      );
      final probe = await Process.run('ffprobe', [
        '-v',
        'error',
        '-show_streams',
        '-of',
        'json',
        target,
      ]);
      expect(probe.exitCode, 0, reason: probe.stderr.toString());
      final streams =
          (jsonDecode(probe.stdout as String) as Map)['streams'] as List;
      expect(streams.map((s) => (s as Map)['codec_name']), ['h264', 'aac']);
      expect(await sha256File(File(target)), await sha256File(video));
      expect(await video.exists(), isTrue);
    },
  );
}
