import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:studio_storage/studio_storage.dart';
import 'package:studio_telegram/studio_telegram.dart';
import 'package:test/test.dart';

import 'support.dart';

/// Protocol contract fixtures; real codec qualification is tested by the app
/// and native suites, not inferred from this deliberately synthetic payload.
void main() {
  late Directory root;
  late File source;
  late TestTdHost host;
  late TelegramAccount account;
  late TelegramStorageProvider provider;
  final accounts = <TelegramAccount>[];
  setUp(() async {
    root = await Directory.systemTemp.createTemp('studio-video-protocol-');
    source = await File(
      p.join(root.path, 'synthetic.mp4'),
    ).writeAsBytes(List.generate(65537, (i) => i % 251));
    host = TestTdHost(Directory(p.join(root.path, 'sender')));
    account = await openTestAccount(host, TestSecrets());
    accounts.add(account);
    provider = TelegramStorageProvider(
      newPublicationVersion: 1,
      id: 'sender',
      account: account,
      chatId: -100100,
      workDirectory: Directory(p.join(root.path, 'work')),
      operationTimeout: const Duration(seconds: 5),
    );
  });
  tearDown(() async {
    for (final account in accounts.reversed) {
      await account.close();
    }
    accounts.clear();
    await root.delete(recursive: true);
  });
  Future<Map<String, Object?>> metadata({
    bool video = true,
    bool streamable = false,
  }) async => {
    'schemaVersion': 1,
    'kind': 'sharedFile',
    'displayName': 'Synthetic.mp4',
    if (video)
      telegramVideoPresentationKey: TelegramVideoPresentation(
        sourceBytes: await source.length(),
        sourceSha256: await sha256File(source),
        width: 64,
        height: 32,
        durationSeconds: 1,
        supportsStreaming: streamable,
      ).toJson(),
  };
  Future<RemoteFile> upload(
    Map<String, Object?> metadata, {
    TelegramStorageProvider? target,
  }) => (target ?? provider).upload(
    sourcePath: source.path,
    key: 'shared-files/synthetic/Synthetic.mp4',
    cancellation: CancellationToken(),
    onProgress: (_) {},
    metadata: metadata,
  );

  test(
    'verified progressive layout enables streaming without publishing local facts',
    () async {
      final facts = await metadata(streamable: true);
      final remote = await upload(facts);
      final send = host.requests.firstWhere((r) => r['@type'] == 'sendMessage');
      expect(
        (send['input_message_content'] as Map)['video'],
        containsPair('supports_streaming', true),
      );
      expect(
        remote.metadata.containsKey(telegramVideoPresentationKey),
        isFalse,
      );
    },
  );
  test(
    'video API preserves original bytes and publishes no private presentation hint',
    () async {
      final facts = await metadata();
      final remote = await upload(facts);
      final sends = host.requests
          .where((r) => r['@type'] == 'sendMessage')
          .toList();
      final video = sends.first['input_message_content'] as Map;
      expect(video['@type'], 'inputMessageVideo');
      expect(
        remote.metadata.containsKey(telegramVideoPresentationKey),
        isFalse,
      );
      expect(video['self_destruct_type'], isNull);
      expect(video['has_spoiler'], isFalse);
      expect(video['video'], containsPair('supports_streaming', false));
      expect(video['video'], containsPair('duration', 1));
      expect(video['video'], containsPair('width', 64));
      expect(video['video'], containsPair('height', 32));
      expect(
        (sends.last['input_message_content'] as Map)['@type'],
        'inputMessageDocument',
      );
      expect(
        host.requests
            .where((r) => r['@type'] == 'preliminaryUploadFile')
            .map((r) => (r['file_type'] as Map)['@type']),
        ['fileTypeVideo', 'fileTypeDocument'],
      );
      final index = host.cloud.bytes.entries.singleWhere(
        (e) => host.cloud.names[e.key]!.endsWith('.json'),
      );
      expect(
        utf8.decode(index.value),
        isNot(contains(telegramVideoPresentationKey)),
      );
      final peer = TestTdHost(
        Directory(p.join(root.path, 'receiver')),
        cloud: host.cloud,
      )..readOnly = true;
      final peerAccount = await openTestAccount(peer, TestSecrets());
      accounts.add(peerAccount);
      final receiver = TelegramStorageProvider(
        newPublicationVersion: 1,
        id: 'receiver',
        account: peerAccount,
        chatId: -100100,
        workDirectory: Directory(p.join(root.path, 'peer-work')),
      );
      final listed = (await receiver.list().toList()).single;
      expect(
        listed.metadata.containsKey(telegramVideoPresentationKey),
        isFalse,
      );
      final target = File(p.join(root.path, 'received.mp4'));
      await receiver.download(
        key: listed.key,
        destinationPath: target.path,
        cancellation: CancellationToken(),
        onProgress: (_) {},
      );
      expect(await sha256File(target), await sha256File(source));
      expect(await target.length(), await source.length());
    },
  );

  test(
    'a received index cannot manufacture private local presentation facts',
    () async {
      final facts = await metadata();
      await upload(facts);
      final id = host.cloud.names.keys.singleWhere(
        (id) => host.cloud.names[id]!.endsWith('.json'),
      );
      final envelope = jsonDecode(utf8.decode(host.cloud.bytes[id]!)) as Map;
      ((envelope['file'] as Map)['metadata']
              as Map)[telegramVideoPresentationKey] =
          facts[telegramVideoPresentationKey];
      host.cloud.bytes[id] = utf8.encode(jsonEncode(envelope));
      final peer = TestTdHost(
        Directory(p.join(root.path, 'untrusted-receiver')),
        cloud: host.cloud,
      )..readOnly = true;
      final peerAccount = await openTestAccount(peer, TestSecrets());
      accounts.add(peerAccount);
      final receiver = TelegramStorageProvider(
        newPublicationVersion: 1,
        id: 'receiver',
        account: peerAccount,
        chatId: -100100,
        workDirectory: Directory(p.join(root.path, 'untrusted-work')),
      );
      final errors = <Object>[];
      final files = await receiver.list().handleError((Object error) {
        errors.add(error);
      }).toList();
      expect(files, isEmpty);
      expect(errors, hasLength(1));
      expect(errors.single, isA<ProviderFailure>());
    },
  );

  test(
    'changed or malformed local facts fail before native preliminary upload',
    () async {
      final good = await metadata();
      for (final change in <String, Object>{
        'sourceBytes': 1,
        'sourceSha256': '0' * 64,
        'width': 0,
        'durationSeconds': 1.5,
        'supportsStreaming': true,
      }.entries) {
        final invalid = {
          ...good,
          telegramVideoPresentationKey: {
            ...(good[telegramVideoPresentationKey] as Map),
            change.key: change.value,
          },
        };
        await expectLater(upload(invalid), throwsA(isA<ProviderFailure>()));
      }
      expect(
        host.requests.any((r) => r['@type'] == 'preliminaryUploadFile'),
        isFalse,
      );
      expect(host.cloud.messages, isEmpty);
      expect(await source.length(), 65537);
    },
  );

  test(
    'acknowledged old documents are reused instead of converted into duplicate videos',
    () async {
      final remote = await upload(await metadata(video: false));
      final before = host.requests
          .where((r) => r['@type'] == 'sendMessage')
          .length;
      expect(
        (host.cloud.messages.values.first['content'] as Map)['@type'],
        'messageDocument',
      );
      expect((await upload(await metadata())).sha256, remote.sha256);
      expect(host.cloud.messages, hasLength(2));
      expect(
        host.requests.where((r) => r['@type'] == 'sendMessage'),
        hasLength(before),
      );
      expect(
        host.cloud.messages.values.where(
          (m) => (m['content'] as Map)['@type'] == 'messageVideo',
        ),
        isEmpty,
      );
    },
  );

  test(
    'partial video publication reopens its journal and retries only the missing index',
    () async {
      final facts = await metadata();
      host.failIndexSendOnce = true;
      await expectLater(upload(facts), throwsA(isA<ProviderFailure>()));
      expect(host.cloud.messages, hasLength(1));
      expect(
        (host.cloud.messages.values.single['content'] as Map)['@type'],
        'messageVideo',
      );
      final reopened = TelegramStorageProvider(
        newPublicationVersion: 1,
        id: provider.id,
        account: account,
        chatId: -100100,
        workDirectory: provider.workDirectory,
      );
      final remote = await upload(facts, target: reopened);
      expect(host.cloud.messages, hasLength(2));
      expect((await reopened.list().toList()).single.sha256, remote.sha256);
      await upload(facts, target: reopened);
      expect(host.cloud.messages, hasLength(2));
    },
  );

  test(
    'an old ambiguous document journal never dispatches a new video for its token',
    () async {
      final facts = await metadata();
      final hash = await sha256File(source);
      final token = sha256
          .convert(
            utf8.encode('-100100\nshared-files/synthetic/Synthetic.mp4\n$hash'),
          )
          .toString();
      final caption = 'Synthetic.mp4\nStudio file v1 $token $hash';
      await provider.workDirectory.create(recursive: true);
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
        upload(facts),
        throwsA(
          isA<ProviderFailure>().having(
            (e) => e.retryable,
            'retryable',
            isTrue,
          ),
        ),
      );
      expect(host.requests.any((r) => r['@type'] == 'sendMessage'), isFalse);
      expect(await journal.exists(), isTrue);
    },
  );

  test(
    'paused durable video facts survive SQLite reopen and resume with original hash',
    () async {
      final facts = await metadata(streamable: true);
      final path = p.join(root.path, 'queue.sqlite');
      var db = TransferDatabase.open(path);
      var queue = TransferQueue(
        database: db,
        providers: {provider.id: provider},
      );
      final job = queue.enqueueUpload(
        id: 'synthetic-video',
        providerId: provider.id,
        sourcePath: source.path,
        remoteKey: 'shared-files/synthetic/Synthetic.mp4',
        metadata: facts,
      );
      queue.pause(job.id);
      await queue.close();
      db.close();
      db = TransferDatabase.open(path);
      queue = TransferQueue(database: db, providers: {provider.id: provider});
      try {
        queue.recoverInterrupted();
        expect(db.get(job.id)!.metadata, facts);
        expect(db.get(job.id)!.status, TransferStatus.paused);
        queue.resume(job.id);
        queue.start();
        await queue.awaitCompleted([
          job.id,
        ], timeout: const Duration(seconds: 10));
        final send = host.requests.firstWhere(
          (r) => r['@type'] == 'sendMessage',
        );
        expect(
          (send['input_message_content'] as Map)['video'],
          containsPair('supports_streaming', true),
        );
        expect(
          (host.cloud.messages.values.first['content'] as Map)['@type'],
          'messageVideo',
        );
        expect(
          (await provider.list().toList()).single.sha256,
          await sha256File(source),
        );
      } finally {
        await queue.close();
        db.close();
      }
    },
  );
}
