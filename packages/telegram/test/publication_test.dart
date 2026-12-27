import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:studio_storage/studio_storage.dart';
import 'package:studio_telegram/studio_telegram.dart';
import 'package:test/test.dart';

import 'support.dart';

// Synthetic protocol peers exercise real files/durable journals, not real codecs
// or a live Telegram service. Media qualification is owned by the native suite.
void main() {
  late Directory root;
  late TestTdHost host;
  late TelegramAccount account;
  late TestSecrets secrets;
  late File source;
  final accounts = <TelegramAccount>[];
  setUp(() async {
    root = await Directory.systemTemp.createTemp('studio-publication-v2-');
    host = TestTdHost(Directory(p.join(root.path, 'sender')));
    secrets = TestSecrets();
    account = await openTestAccount(host, secrets);
    accounts.add(account);
    source = await File(
      p.join(root.path, 'synthetic.mp4'),
    ).writeAsBytes(List.generate(8193, (i) => i % 251));
  });
  tearDown(() async {
    for (final a in accounts.reversed) {
      await a.close();
    }
    accounts.clear();
    await root.delete(recursive: true);
  });
  const sharedKey = 'shared/🎥 clip.mp4';
  TelegramStorageProvider provider({
    int budget = 16 * 1024 * 1024,
    int version = 2,
    TelegramSegmentProbe? probe,
  }) => TelegramStorageProvider(
    id: 'sender',
    account: account,
    chatId: -100100,
    workDirectory: Directory(p.join(root.path, 'work')),
    maximumScanBytes: budget,
    newPublicationVersion: version,
    segmentProbe: probe,
  );
  Future<Map<String, Object?>> facts({
    bool video = true,
    int padding = 0,
  }) async => {
    'schemaVersion': 1,
    'kind': 'sharedFile',
    'displayName': 'Test 🎥 clip.mp4',
    if (padding > 0) 'padding': 'a' * padding,
    if (video)
      telegramVideoPresentationKey: TelegramVideoPresentation(
        sourceBytes: await source.length(),
        sourceSha256: await sha256File(source),
        width: 64,
        height: 48,
        durationSeconds: 1,
      ).toJson(),
  };
  Future<Map<String, Object?>> recordingFacts({
    String creator = 'Zoë 🎮',
    String start = '2026-12-17T23:59:57.125Z',
    bool video = false,
  }) async => {
    'schemaVersion': 1,
    'recording': {
      'id': 'synthetic-recording',
      'creatorName': creator,
      'sourceName': 'Synthetic source',
      'startUtc': start,
      'width': 64,
      'height': 48,
      'fps': 30,
    },
    'segment': {
      'id': 'synthetic-part',
      'recordingId': 'synthetic-recording',
      'sequence': 2,
      'startOffsetUs': 2000000,
      'endOffsetUs': 5000000,
      'sizeBytes': await source.length(),
      'sha256': await sha256File(source),
      'path': 'synthetic.mp4',
    },
    if (video)
      telegramVideoPresentationKey:
          (await facts())[telegramVideoPresentationKey],
  };
  Future<RemoteFile> upload({
    TelegramStorageProvider? target,
    String key = sharedKey,
    bool video = true,
    CancellationToken? token,
    ProgressCallback? progress,
    int padding = 0,
    Map<String, Object?>? metadata,
  }) async => (target ?? provider()).upload(
    sourcePath: source.path,
    key: key,
    cancellation: token ?? CancellationToken(),
    onProgress: progress ?? (_) {},
    metadata: metadata ?? await facts(video: video, padding: padding),
  );
  Map getCaption(Map message) => (message['content'] as Map)['caption'] as Map;
  Map getMedia(Map message) {
    final c = message['content'] as Map;
    return c[c['@type'] == 'messageVideo' ? 'video' : 'document'] as Map;
  }

  int getFileId(Map message) {
    final c = message['content'] as Map;
    final m = getMedia(message);
    return (m[c['@type'] == 'messageVideo' ? 'video' : 'document'] as Map)['id']
        as int;
  }

  List<Map<String, Object?>> sends() =>
      host.requests.where((r) => r['@type'] == 'sendMessage').toList();

  test(
    'lost final upload notification is recovered without a second publication',
    () async {
      host.missFinalFileUpdate = true;
      final remote = await upload();
      expect(remote.bytes, await source.length());
      expect(host.cloud.messages, hasLength(2));
    },
  );

  test(
    'uncapped media prepares in full and can reuse native-confirmed bytes after reopening',
    () async {
      final cancellation = CancellationToken();
      final digest = await sha256File(source);
      var acknowledged = 0;
      host.beforeRequest = (request) {
        if (request['@type'] == 'preliminaryUploadFile') {
          final generated = request['file'] as Map;
          host.withholdUploadPayload =
              p.basename(generated['original_path'] as String) !=
              'StudioDetails.json';
        }
      };
      await expectLater(
        upload(
          token: cancellation,
          progress: (value) {
            if (value.transferredBytes > 0 &&
                value.transferredBytes < value.totalBytes) {
              acknowledged = value.transferredBytes;
              cancellation.cancel();
            }
          },
        ),
        throwsA(isA<TransferCancellation>()),
      );
      expect(acknowledged, greaterThan(0));
      expect(sends(), hasLength(1));
      expect(host.cloud.messages, hasLength(1));
      expect(
        host.requests.where((r) => r['@type'] == 'setFileGenerationProgress'),
        isEmpty,
      );
      final lastPreliminary = host.requests.lastWhere(
        (r) => r['@type'] == 'preliminaryUploadFile',
      );
      final conversion =
          (lastPreliminary['file'] as Map)['conversion'] as String;
      final oldHost = host;
      final oldId = oldHost.generatedConversions[conversion]!;
      expect(oldHost.completedGeneration, contains(oldId));
      expect(await sha256File(File(oldHost.generationPaths[oldId]!)), digest);
      await account.close();
      accounts.remove(account);
      host = TestTdHost(oldHost.directory, cloud: oldHost.cloud);
      final resumedId = host.restoreCompletedGeneration(oldHost, conversion);
      expect(resumedId, isNot(oldId));
      account = await openTestAccount(host, secrets);
      accounts.add(account);

      final observed = <int>[];
      final remote = await upload(
        progress: (value) {
          observed.add(value.transferredBytes);
          if (value.transferredBytes != acknowledged) return;
          final file = host.files[resumedId]!;
          file['remote'] = {
            ...(file['remote'] as Map),
            'uploaded_size': value.totalBytes,
          };
          host.update({'@type': 'updateFile', 'file': file});
        },
      );
      expect(observed.first, acknowledged);
      expect(remote.sha256, digest);
      expect(host.cloud.messages, hasLength(2));
      expect(getFileId(host.cloud.messages.values.last), resumedId);
      expect(sends(), hasLength(1));
      expect(
        host.requests.where((r) => r['@type'] == 'finishFileGeneration'),
        isEmpty,
      );
      expect(await sha256File(source), digest);
    },
  );
  Future<void> interruptPendingPublication({
    bool index = false,
    String key = sharedKey,
    Map<String, Object?>? metadata,
  }) async {
    final cancellation = CancellationToken();
    host.pauseIndexAcknowledgement = index;
    host.pauseMediaAcknowledgement = !index;
    final subscription = host.messages.listen((message) {
      final state = message['sending_state'];
      if (message['@type'] != 'message' ||
          state is! Map ||
          state['@type'] != 'messageSendingStatePending') {
        return;
      }
      final caption = getCaption(message)['text'] as String;
      final sentIndex = caption.startsWith('Studio index v2 ');
      // The synthetic peer emits the pending reply only after saving the
      // message. Interrupt then, while the final acknowledgement is withheld.
      if (sentIndex == index) cancellation.cancel();
    });
    try {
      await expectLater(
        upload(key: key, metadata: metadata, token: cancellation),
        throwsA(isA<TransferCancellation>()),
      );
      final dispatched = index ? 1 : 2;
      expect(sends(), hasLength(dispatched));
      expect(host.cloud.messages, hasLength(dispatched));
    } finally {
      await subscription.cancel();
      host.pauseIndexAcknowledgement = false;
      host.pauseMediaAcknowledgement = false;
    }
  }

  Future<TelegramStorageProvider> receiver({
    int budget = 16 * 1024 * 1024,
    void Function(TestTdHost)? configure,
  }) async {
    final peer = TestTdHost(
      Directory(p.join(root.path, 'reader-${accounts.length}')),
      cloud: host.cloud,
    )..readOnly = true;
    configure?.call(peer);
    final a = await openTestAccount(peer, TestSecrets());
    accounts.add(a);
    return TelegramStorageProvider(
      id: 'reader',
      account: a,
      chatId: -100100,
      workDirectory: Directory(
        p.join(root.path, 'reader-work-${accounts.length}'),
      ),
      maximumScanBytes: budget,
    );
  }

  File planFile() => Directory(p.join(root.path, 'work'))
      .listSync()
      .whereType<File>()
      .singleWhere((f) => p.basename(f.path).startsWith('Publication-'));
  Future<void> mutateIndex(void Function(Map<String, dynamic>) mutate) async {
    final index = host.cloud.messages.values.first;
    final id = getFileId(index);
    final body =
        jsonDecode(utf8.decode(host.cloud.bytes[id]!)) as Map<String, dynamic>;
    mutate(body);
    host.cloud.bytes[id] = utf8.encode(jsonEncode(body));
    ((getMedia(index)['document']) as Map)['size'] =
        host.cloud.bytes[id]!.length;
  }

  test(
    'a late replay uses the recording clock and author on the video link',
    () async {
      final metadata = await facts(video: true);
      await upload(
        metadata: {
          ...metadata,
          'kind': 'sharedFile',
          'streamImport': {
            'schemaVersion': 1,
            'name': 'Guest',
            'recordedUtc': '2026-12-17T23:59:59Z',
            'offsetUs': 2000000,
          },
        },
      );
      final caption = getCaption(host.cloud.messages.values.last);
      expect(caption['text'], 'Guest · 2026-12-18 00:00:01 UTC');
      expect(caption['entities'], hasLength(1));
    },
  );
  for (final video in [false, true]) {
    test(
      'v2 sends JSON first and ${video ? 'video' : 'document'} with only a private details link',
      () async {
        final remote = await upload(video: video);
        final messages = host.cloud.messages.values.toList();
        expect(messages, hasLength(2));
        expect((messages.first['content'] as Map)['@type'], 'messageDocument');
        expect(getMedia(messages.first)['file_name'], 'StudioDetails.json');
        expect(
          getCaption(messages.first),
          containsPair('text', 'File details'),
        );
        expect(getCaption(messages.first)['entities'], isEmpty);
        expect(
          (messages.last['content'] as Map)['@type'],
          video ? 'messageVideo' : 'messageDocument',
        );
        expect(getCaption(messages.last)['text'], 'File details');
        final entity =
            (getCaption(messages.last)['entities'] as List).single as Map;
        expect(entity['@type'], 'textEntity');
        expect(entity['offset'], 0);
        expect(entity['length'], 12);
        expect(
          (entity['type'] as Map)['url'],
          endsWith('/${messages.first['id']}'),
        );
        expect(getMedia(messages.last)['file_name'], '🎥 clip.mp4');
        final body =
            jsonDecode(
                  utf8.decode(host.cloud.bytes[getFileId(messages.first)]!),
                )
                as Map;
        expect(body['schemaVersion'], 2);
        expect(body['token'], matches(r'^[a-f0-9]{64}$'));
        expect((body['telegram'] as Map).containsKey('messageId'), isFalse);
        expect((body['file'] as Map)['sha256'], remote.sha256);
        expect(
          (body['file'] as Map)['metadata'],
          isNot(contains(telegramVideoPresentationKey)),
        );
        final reader = await receiver();
        final listed = await reader.list().toList();
        expect(listed.single.sha256, remote.sha256);
        final output = File(p.join(root.path, 'download.mp4'));
        await reader.download(
          key: remote.key,
          destinationPath: output.path,
          cancellation: CancellationToken(),
          onProgress: (_) {},
        );
        expect(await output.readAsBytes(), await source.readAsBytes());
        expect(
          host.requests.any((r) => r['@type'] == 'deleteMessages'),
          isFalse,
        );
      },
    );
  }

  test(
    'gift tag survives independent channel indexing without changing the video',
    () async {
      final tag = {
        'schemaVersion': 1,
        'year': 2030,
        'salt': 'a' * 32,
        'recipientHash': 'b' * 64,
      };
      final remote = await upload(
        metadata: {...await facts(), 'studioGift': tag},
      );
      final reader = await receiver();
      final file = (await reader.list().toList()).single;
      expect(file.metadata['studioGift'], tag);
      expect(file.metadata, isNot(contains(telegramVideoPresentationKey)));
      final output = File(p.join(root.path, 'present.mp4'));
      await reader.download(
        key: remote.key,
        destinationPath: output.path,
        cancellation: CancellationToken(),
        onProgress: (_) {},
      );
      expect(await sha256File(output), await sha256File(source));
    },
  );

  const partKey = 'synthetic-recording/Part002.mp4';

  test(
    'mixed channel ignores chat, unrelated video and corrupt indexes across pages and offline',
    () async {
      await upload(key: partKey, metadata: await recordingFacts(video: true));
      final original = host.cloud.messages.values.last;
      for (var id = 90000; id < 90105; id++) {
        host.cloud.messages[id] = {
          ...original,
          'id': id,
          'content': {
            '@type': 'messageText',
            'text': {'text': 'hello'},
          },
        };
      }
      host.cloud.messages[90105] = {
        ...original,
        'id': 90105,
        'content': {
          ...original['content'] as Map,
          'caption': {'text': 'holiday clip', 'entities': []},
        },
      };
      final badLink = Map<String, Object?>.from(
        jsonDecode(jsonEncode(original)) as Map,
      )..['id'] = 90106;
      (getCaption(badLink)['entities'].single['type'] as Map)['url'] =
          'https://t.me/c/%FF/123';
      host.cloud.messages[90106] = badLink;
      await upload();
      final index = host.cloud.messages.values.toList().reversed.elementAt(1);
      final id = getFileId(index);
      final raw = utf8.decode(host.cloud.bytes[id]!);
      for (final broken in [
        '{',
        raw.replaceFirst('"metadata":{', '"metadata":{"overflow":1e999,'),
      ]) {
        expect(broken, isNot(raw));
        host.cloud.bytes[id] = utf8.encode(broken);
        final reader = await receiver();
        final result = await RemoteRecordingIndex(reader).scan();
        expect(result.destinationAvailable, isTrue);
        expect(result.issues, isEmpty);
        expect(result.sharedFiles, isEmpty);
        expect(result.recordings.single.id, 'synthetic-recording');
        final saved = RemoteIndexSnapshot.fromResult(
          result,
          providerId: reader.id,
          observedUtc: DateTime.now().toUtc(),
        );
        expect(saved.recordings.single.segments.single.remoteFile.key, partKey);
      }
    },
  );
  // Generated 16x16 solid-colour baseline JPEG, no real recording content.
  const jpeg =
      '/9j/4AAQSkZJRgABAgAAAQABAAD//gAPTGF2YzYzLjEuMTAyAP/bAEMACAQEBAQEBQUFBQUFBgYGBgYGBgYGBgYGBgcHBwgICAcHBwYGBwcICAgICQkJCAgICAkJCgoKDAwLCw4ODhERFP/EAEwAAQEAAAAAAAAAAAAAAAAAAAAGAQEBAAAAAAAAAAAAAAAAAAAFBxABAAAAAAAAAAAAAAAAAAAAABEBAAAAAAAAAAAAAAAAAAAAAP/AABEIABAAEAMBIgACEQADEQD/2gAMAwEAAhEDEQA/AJkAqn7/2Q==';
  const preview = {
    '@type': 'minithumbnail',
    'width': 16,
    'height': 16,
    'data': jpeg,
  };

  for (final version in [1, 2]) {
    for (final video in [false, true]) {
      test(
        'v$version video=$video: gallery gets only a transient inline JPEG without fetching the part',
        () async {
          await upload(
            target: provider(version: version),
            key: partKey,
            metadata: await recordingFacts(video: video),
          );
          final media = host.cloud.messages.values.singleWhere(
            (m) => (getMedia(m)['file_name'] as String).endsWith('.mp4'),
          );
          final mediaId = getFileId(media);
          getMedia(media)['minithumbnail'] = preview;
          late TestTdHost peer;
          final reader = await receiver(configure: (value) => peer = value);
          final result = await RemoteRecordingIndex(reader).scan();
          final file = result.recordings.single.segments.single.remoteFile;
          final thumbnail = telegramVideoThumbnail(file);
          expect(thumbnail, base64Decode(jpeg));
          expect(() => thumbnail![0] = 0, throwsUnsupportedError);
          expect(jsonEncode(file.toJson()), isNot(contains(jpeg)));
          expect(
            telegramVideoThumbnail(RemoteFile.fromJson(file.toJson())),
            isNull,
          );
          expect(
            peer.requests.where(
              (r) => r['@type'] == 'downloadFile' && r['file_id'] == mediaId,
            ),
            isEmpty,
          );
          getMedia(media).remove('minithumbnail');
          expect(
            telegramVideoThumbnail((await reader.list().toList()).single),
            isNull,
          );
        },
      );
    }
  }

  test(
    'broken or oversized miniatures leave the recording available without a preview',
    () async {
      await upload(key: partKey, metadata: await recordingFacts(video: true));
      final media = getMedia(host.cloud.messages.values.last);
      final reader = await receiver();
      for (final invalid in [
        {...preview, 'data': '%%%'},
        {...preview, 'data': 'a' * 9000},
        {
          ...preview,
          'data': base64Encode([0xff, 0xd8, 0xff, 0xd9]),
        },
        {...preview, 'width': 17},
        {...preview, 'height': 99999},
        {...preview, 'height': '16'},
        {...preview, 'data': base64Encode(base64Decode(jpeg)..[4] = 255)},
      ]) {
        media['minithumbnail'] = invalid;
        final file = (await reader.list().toList()).single;
        expect(file.key, partKey);
        expect(telegramVideoThumbnail(file), isNull);
      }
    },
  );

  for (final supported in [true, false]) {
    test(
      'automatic segment uses probed video or original document (supported: $supported)',
      () async {
        final metadata = await recordingFacts();
        var probes = 0;
        final sender = provider(
          probe: (path, digest, cancellation) async {
            probes++;
            expect(path, source.path);
            expect(digest, await sha256File(source));
            if (!supported) return null;
            return TelegramVideoPresentation(
              sourceBytes: await source.length(),
              sourceSha256: digest,
              width: 320,
              height: 240,
              durationSeconds: 3,
            );
          },
        );
        await upload(target: sender, key: partKey, metadata: metadata);
        await upload(target: sender, key: partKey, metadata: metadata);
        expect(probes, 1);
        expect(sends(), hasLength(2));
        final input = sends().last['input_message_content'] as Map;
        expect(
          input['@type'],
          supported ? 'inputMessageVideo' : 'inputMessageDocument',
        );
        if (supported) {
          expect(input['video'], containsPair('width', 320));
          expect(input['video'], containsPair('height', 240));
          expect(input['video'], containsPair('duration', 3));
        }
        final reader = await receiver();
        final listed = (await reader.list().toList()).single;
        expect(listed.key, partKey);
        expect(listed.metadata, metadata);
        final output = File(p.join(root.path, 'part.mp4'));
        await reader.download(
          key: partKey,
          destinationPath: output.path,
          cancellation: CancellationToken(),
          onProgress: (_) {},
        );
        expect(await output.readAsBytes(), await source.readAsBytes());
      },
    );
  }

  test(
    'mismatched automatic video probe cannot publish even an index',
    () async {
      final sender = provider(
        probe: (path, digest, cancellation) async => TelegramVideoPresentation(
          sourceBytes: await source.length(),
          sourceSha256: '0' * 64,
          width: 64,
          height: 48,
          durationSeconds: 1,
        ),
      );
      await expectLater(
        upload(target: sender, key: partKey, metadata: await recordingFacts()),
        throwsA(isA<ProviderFailure>()),
      );
      expect(sends(), isEmpty);
    },
  );

  for (final video in [false, true]) {
    test(
      'new recording ${video ? 'video' : 'document'} links the exact Unicode creator and part time',
      () async {
        final remote = await upload(
          key: partKey,
          metadata: await recordingFacts(
            start: video ? '2026-12-17T18:30:00Z' : '2026-12-17T23:59:57.125Z',
            video: video,
          ),
        );
        final messages = host.cloud.messages.values.toList();
        final index = messages.first;
        final media = messages.last;
        expect(getCaption(index)['text'], 'File details');
        expect(getCaption(index)['entities'], isEmpty);
        final caption = getCaption(media);
        final label = video
            ? 'Zoë 🎮 · 2026-12-17 18:30:02–18:30:05 UTC'
            : 'Zoë 🎮 · 2026-12-17 23:59:59–2026-12-18 00:00:02 UTC';
        expect(caption['text'], label);
        expect(caption['entities'], [
          {
            '@type': 'textEntity',
            'offset': 0,
            'length': label.length,
            'type': {
              '@type': 'textEntityTypeTextUrl',
              'url': 'https://t.me/c/100/${index['id']}',
            },
          },
        ]);
        expect(label.length, greaterThan(label.runes.length));
        final reader = await receiver();
        expect((await reader.list().toList()).single.key, partKey);
        final downloaded = File(p.join(root.path, 'downloaded-part.mp4'));
        await reader.download(
          key: partKey,
          destinationPath: downloaded.path,
          cancellation: CancellationToken(),
          onProgress: (_) {},
        );
        expect(await sha256File(downloaded), remote.sha256);
      },
    );
  }

  for (final corruption in [
    'text',
    'old label',
    'rune length',
    'link',
    'index metadata',
  ]) {
    test('new recording link excludes forged $corruption', () async {
      await upload(key: partKey, metadata: await recordingFacts());
      final media = host.cloud.messages.values.last;
      final caption = getCaption(media);
      final entity = (caption['entities'] as List).single as Map;
      switch (corruption) {
        case 'text':
          caption['text'] =
              'Another creator · 2026-12-17 23:59:59–00:00:02 UTC';
          entity['length'] = (caption['text'] as String).length;
        case 'old label':
          caption['text'] = 'File details';
          entity['length'] = 'File details'.length;
        case 'rune length':
          entity['length'] = (caption['text'] as String).runes.length;
        case 'link':
          (entity['type'] as Map)['url'] = 'https://t.me/c/100100/999999';
        case 'index metadata':
          await mutateIndex((body) {
            final file = body['file'] as Map;
            final metadata = file['metadata'] as Map;
            (metadata['recording'] as Map)['creatorName'] = 'Another creator';
          });
      }
      final reader = await receiver();
      expect(await reader.list().handleError((Object _) {}).toList(), isEmpty);
    });
  }

  test(
    'untrusted recording facts and bidi controls keep the generic link',
    () async {
      final unbound = await recordingFacts();
      (unbound['segment'] as Map)['sha256'] = '0' * 64;
      await upload(key: 'unbound.mp4', metadata: unbound);
      expect(
        getCaption(host.cloud.messages.values.last)['text'],
        'File details',
      );
      await upload(
        key: 'unsafe-label.mp4',
        metadata: await recordingFacts(creator: 'Studio \u202e label'),
      );
      expect(
        getCaption(host.cloud.messages.values.last)['text'],
        'File details',
      );
    },
  );

  test(
    'a pending original v2 recording plan preserves its caption and retries without a duplicate',
    () async {
      final metadata = await recordingFacts();
      host.beforeRequest = (request) {
        if (request['@type'] == 'preliminaryUploadFile') {
          throw StateError('Stop before the first dispatch.');
        }
      };
      await expectLater(
        upload(key: partKey, metadata: metadata),
        throwsA(isA<ProviderFailure>()),
      );
      expect(sends(), isEmpty);
      final persisted = planFile();
      final legacy =
          jsonDecode(await persisted.readAsString()) as Map<String, dynamic>;
      // Recreate the exact v2 plan shape preceding the caption feature. This was
      // saved before preparing index bytes or creating native delivery evidence.
      legacy.remove('association');
      legacy['indexSha256'] = null;
      legacy['indexBytes'] = null;
      await persisted.writeAsString(jsonEncode(legacy));
      await File(
        p.join(
          persisted.parent.path,
          'Publication-${legacy['token']}',
          'StudioDetails.json',
        ),
      ).delete();

      host.beforeRequest = null;
      await interruptPendingPublication(key: partKey, metadata: metadata);
      final media = host.cloud.messages.values.last;
      expect(getCaption(media)['text'], 'File details');
      final priorIndex = List<int>.from(
        host.cloud.bytes[getFileId(host.cloud.messages.values.first)]!,
      );
      final previousCaption = jsonEncode(getCaption(media));
      await upload(key: partKey, metadata: metadata);
      expect(sends(), hasLength(2));
      expect(jsonEncode(getCaption(media)), previousCaption);
      expect(
        host.cloud.bytes[getFileId(host.cloud.messages.values.first)],
        priorIndex,
      );
      expect((await (await receiver()).list().toList()).single.key, partKey);
    },
  );

  test('a pending timed caption only reconciles its exact delivery', () async {
    final metadata = await recordingFacts();
    await interruptPendingPublication(key: partKey, metadata: metadata);
    final caption = getCaption(host.cloud.messages.values.last);
    final original = caption['text'] as String;
    final entity = (caption['entities'] as List).single as Map;
    caption['text'] = 'File details';
    entity['length'] = 'File details'.length;
    await expectLater(
      upload(key: partKey, metadata: metadata),
      throwsA(isA<ProviderFailure>()),
    );
    expect(sends(), hasLength(2));
    caption['text'] = original;
    entity['length'] = original.length;
    await upload(key: partKey, metadata: metadata);
    expect(sends(), hasLength(2));
    expect((await (await receiver()).list().toList()).single.key, partKey);
  });

  test(
    'completed publication retry keeps canonical JSON, time and message count',
    () async {
      final original = await upload();
      final before = await planFile().readAsString();
      final bytes = host.cloud.bytes.values
          .map((b) => List<int>.from(b))
          .toList();
      final again = await upload();
      expect(again.createdUtc, original.createdUtc);
      expect(sends(), hasLength(2));
      expect(await planFile().readAsString(), before);
      expect(host.cloud.bytes.values.toList(), bytes);
    },
  );

  test(
    'index-only publication stays hidden and resumes after edit permission returns',
    () async {
      host.denyEdit = true;
      await expectLater(
        upload(),
        throwsA(
          isA<ProviderFailure>().having((e) => e.retryable, 'retryable', true),
        ),
      );
      expect(sends(), hasLength(1));
      expect(await (await receiver()).list().toList(), isEmpty);
      host.denyEdit = false;
      await upload();
      expect(sends(), hasLength(2));
      expect(await (await receiver()).list().toList(), hasLength(1));
    },
  );

  test(
    'link permission failure sends no media and resumes without duplicating index',
    () async {
      host.denyLink = true;
      await expectLater(upload(), throwsA(isA<ProviderFailure>()));
      expect(sends(), hasLength(1));
      host.denyLink = false;
      await upload();
      expect(sends(), hasLength(2));
    },
  );

  test(
    'lost edit acknowledgement is reconciled from known clean caption',
    () async {
      host.lostEditAcknowledgementOnce = true;
      await upload();
      expect(sends(), hasLength(2));
      expect(
        host.requests.where((r) => r['@type'] == 'editMessageCaption'),
        hasLength(1),
      );
      await upload();
      expect(sends(), hasLength(2));
    },
  );

  test(
    'failed edit preserves provisional message and retries only its caption',
    () async {
      host.failEditOnce = true;
      await expectLater(upload(), throwsA(isA<ProviderFailure>()));
      expect(sends(), hasLength(1));
      expect(
        getCaption(host.cloud.messages.values.single)['text'],
        startsWith('Studio index v2 '),
      );
      await upload();
      expect(sends(), hasLength(2));
    },
  );

  test(
    'manual index caption is never overwritten and no media is sent',
    () async {
      host.denyEdit = true;
      await expectLater(upload(), throwsA(isA<ProviderFailure>()));
      final message = host.cloud.messages.values.single;
      getCaption(message)['text'] = 'My own annotation';
      message['edit_date'] = 123;
      host.denyEdit = false;
      await expectLater(upload(), throwsA(isA<ProviderFailure>()));
      expect(getCaption(message)['text'], 'My own annotation');
      expect(sends(), hasLength(1));
    },
  );

  test('cancel after acknowledged index resumes from durable proof', () async {
    final cancellation = CancellationToken();
    host.beforeRequest = (request) {
      if (request['@type'] == 'getMessageProperties') cancellation.cancel();
    };
    await expectLater(
      upload(token: cancellation),
      throwsA(isA<TransferCancellation>()),
    );
    expect(sends(), hasLength(1));
    host.beforeRequest = null;
    await upload();
    expect(sends(), hasLength(2));
  });

  test(
    'source mutation while JSON is pending cannot upload changed media',
    () async {
      host.denyEdit = true;
      await expectLater(upload(), throwsA(isA<ProviderFailure>()));
      final before = await source.readAsBytes();
      host.denyEdit = false;
      host.beforeRequest = (request) {
        if (request['@type'] == 'editMessageCaption')
          source.writeAsBytesSync(List.filled(before.length, 7));
      };
      await expectLater(upload(), throwsA(isA<ProviderFailure>()));
      expect(sends(), hasLength(1));
      expect(await source.exists(), true);
    },
  );

  test(
    'foreign reader never edits or adopts incomplete v2 publication',
    () async {
      host.denyEdit = true;
      await expectLater(upload(), throwsA(isA<ProviderFailure>()));
      final peer = TestTdHost(
        Directory(p.join(root.path, 'foreign')),
        cloud: host.cloud,
      );
      final a = await openTestAccount(peer, TestSecrets());
      accounts.add(a);
      final foreign = TelegramStorageProvider(
        id: 'foreign',
        account: a,
        chatId: -100100,
        workDirectory: Directory(p.join(root.path, 'foreign-work')),
      );
      await expectLater(
        upload(target: foreign),
        throwsA(isA<ProviderFailure>()),
      );
      expect(
        peer.requests.where(
          (r) => {'sendMessage', 'editMessageCaption'}.contains(r['@type']),
        ),
        isEmpty,
      );
    },
  );

  test(
    'conflicting linked media excludes entry rather than picking first',
    () async {
      await upload();
      final media = host.cloud.messages.values.last;
      final copy = Map<String, Object?>.from(
        jsonDecode(jsonEncode(media)) as Map,
      );
      copy['id'] = host.cloud.nextMessageId++;
      host.cloud.messages[copy['id'] as int] = copy;
      final errors = <Object>[];
      final listed = await (await receiver()).list().handleError((Object e) {
        errors.add(e);
      }).toList();
      expect(listed, isEmpty);
      expect(errors, isNotEmpty);
    },
  );

  for (final corruption in [
    'token',
    'chat',
    'type',
    'hint',
    'offset',
    'link',
    'unique',
    'bytes',
  ]) {
    test('v2 reader rejects forged $corruption binding', () async {
      await upload();
      final media = host.cloud.messages.values.last;
      if (corruption == 'token') {
        await mutateIndex((b) => b['token'] = '0' * 64);
      }
      if (corruption == 'chat') {
        await mutateIndex((b) => (b['telegram'] as Map)['chatId'] = -999);
      }
      if (corruption == 'type') {
        await mutateIndex(
          (b) => (b['telegram'] as Map)['mediaType'] = 'document',
        );
      }
      if (corruption == 'hint') {
        await mutateIndex(
          (b) =>
              ((b['file'] as Map)['metadata']
                      as Map)[telegramVideoPresentationKey] =
                  {},
        );
      }
      final entity = (getCaption(media)['entities'] as List).single as Map;
      if (corruption == 'offset') entity['offset'] = 1;
      if (corruption == 'link')
        (entity['type'] as Map)['url'] = 'https://t.me/c/100100/999999';
      if (corruption == 'bytes') {
        await mutateIndex(
          (b) => (b['file'] as Map)['bytes'] = (b['file'] as Map)['bytes'] + 1,
        );
      }
      final reader = await receiver(
        configure: (peer) {
          if (corruption == 'unique') {
            final file = Map<String, Object?>.from(
              jsonDecode(jsonEncode(getMedia(media)['video'])) as Map,
            );
            (file['remote'] as Map)['unique_id'] = '';
            peer.files[getFileId(media)] = file;
          }
        },
      );
      final listed = await reader.list().handleError((Object _) {}).toList();
      expect(listed, isEmpty);
    });
  }

  for (final index in [true, false]) {
    test(
      'lost ${index ? 'index' : 'media'} acknowledgement resumes without a second dispatch',
      () async {
        await interruptPendingPublication(index: index);
        await upload();
        expect(sends(), hasLength(2));
        expect(await (await receiver()).list().toList(), hasLength(1));
      },
    );
  }

  test(
    'crash after edit before clean checkpoint recognizes known clean JSON without re-edit',
    () async {
      final cancellation = CancellationToken();
      host.beforeRequest = (q) {
        if (q['@type'] == 'editMessageCaption') cancellation.cancel();
      };
      await expectLater(
        upload(token: cancellation),
        throwsA(isA<TransferCancellation>()),
      );
      expect(sends(), hasLength(1));
      final plan = jsonDecode(await planFile().readAsString()) as Map;
      expect(plan['indexCaptionCleaned'], false);
      expect(
        getCaption(host.cloud.messages.values.single)['text'],
        'File details',
      );
      host.beforeRequest = null;
      await upload();
      expect(sends(), hasLength(2));
      expect(
        host.requests.where((q) => q['@type'] == 'editMessageCaption'),
        hasLength(1),
      );
    },
  );

  test(
    'ambiguous media never reconciles generic File details text with wrong link',
    () async {
      await interruptPendingPublication();
      final media = host.cloud.messages.values.last;
      final entity = (getCaption(media)['entities'] as List).single as Map;
      (entity['type'] as Map)['url'] = 'https://t.me/c/100100/999999';
      await expectLater(upload(), throwsA(isA<ProviderFailure>()));
      expect(sends(), hasLength(2));
    },
  );

  test(
    'old v1 orphan and journals resume with default v2 without editing history',
    () async {
      host.failIndexSendOnce = true;
      await expectLater(
        upload(target: provider(version: 1)),
        throwsA(isA<ProviderFailure>()),
      );
      expect(sends(), hasLength(2));
      final first = jsonEncode(host.cloud.messages.values.single);
      await upload();
      expect(sends(), hasLength(3));
      expect(jsonEncode(host.cloud.messages.values.first), first);
      expect(
        host.requests.where((q) => q['@type'] == 'editMessageCaption'),
        isEmpty,
      );
      expect(
        getCaption(host.cloud.messages.values.last)['text'],
        startsWith('Studio index v1 '),
      );
    },
  );

  test(
    'interleaved publishers bind each media to its own confirmed JSON post',
    () async {
      final peer = TestTdHost(
        Directory(p.join(root.path, 'publisher2')),
        cloud: host.cloud,
      );
      final a = await openTestAccount(peer, TestSecrets());
      accounts.add(a);
      final second = TelegramStorageProvider(
        id: 'second',
        account: a,
        chatId: -100100,
        workDirectory: Directory(p.join(root.path, 'publisher2-work')),
      );
      await Future.wait([
        upload(key: 'first/clip.mp4'),
        upload(target: second, key: 'second/clip.mp4'),
      ]);
      final messages = host.cloud.messages.values.toList();
      expect(messages, hasLength(4));
      final indexes = messages
          .where((m) => (getCaption(m)['entities'] as List).isEmpty)
          .toList();
      final media = messages
          .where((m) => (getCaption(m)['entities'] as List).isNotEmpty)
          .toList();
      final urls = media
          .map(
            (m) =>
                ((((getCaption(m)['entities'] as List).single as Map)['type']
                    as Map)['url']),
          )
          .toSet();
      expect(urls, hasLength(2));
      expect(urls, indexes.map((m) => 'https://t.me/c/100/${m['id']}').toSet());
      expect(await (await receiver()).list().toList(), hasLength(2));
    },
  );

  test(
    'raw aggregate budget aborts complete legacy scan before publishing partial library',
    () async {
      for (var i = 0; i < 3; i++) {
        await upload(
          target: provider(version: 1),
          key: 'legacy/part$i.mp4',
          padding: 400,
          video: false,
        );
      }
      final generous = await receiver();
      expect(await generous.list().toList(), hasLength(3));
      final limited = await receiver(budget: 1024);
      final result = <RemoteFile>[], errors = <Object>[];
      await limited
          .list()
          .handleError((Object e) {
            errors.add(e);
          })
          .forEach(result.add);
      expect(result, isEmpty);
      expect(
        errors.single,
        isA<ProviderFailure>().having((e) => e.retryable, 'retryable', true),
      );
      final incomplete = await RemoteRecordingIndex(limited).scan();
      expect(incomplete.destinationAvailable, false);
      expect(incomplete.sharedFiles, isEmpty);
      expect(await generous.list().toList(), hasLength(3));
      expect(await source.length(), 8193);
      expect(host.cloud.messages, hasLength(6));
    },
  );

  test(
    'v2 downloaded media must match full JSON SHA before publication locally',
    () async {
      await upload();
      final media = host.cloud.messages.values.last;
      final id = getFileId(media);
      host.cloud.bytes[id] = List.filled(host.cloud.bytes[id]!.length, 9);
      final reader = await receiver();
      final output = File(p.join(root.path, 'corrupted.mp4'));
      await expectLater(
        reader.download(
          key: 'shared/🎥 clip.mp4',
          destinationPath: output.path,
          cancellation: CancellationToken(),
          onProgress: (_) {},
        ),
        throwsA(isA<ProviderFailure>()),
      );
      expect(await output.exists(), false);
      expect(await source.length(), 8193);
    },
  );

  test(
    'symlink publication plan is refused without changing channel content',
    () async {
      host.denyEdit = true;
      await expectLater(upload(), throwsA(isA<ProviderFailure>()));
      final file = planFile();
      final copy = File(p.join(root.path, 'plan-copy.json'));
      await file.copy(copy.path);
      await file.delete();
      await Link(file.path).create(copy.path);
      host.denyEdit = false;
      await expectLater(upload(), throwsA(isA<ProviderFailure>()));
      expect(sends(), hasLength(1));
      expect(await copy.exists(), true);
    },
  );

  test(
    'local v2 canonical metadata cannot be reinterpreted on retry',
    () async {
      host.denyEdit = true;
      await expectLater(upload(), throwsA(isA<ProviderFailure>()));
      host.denyEdit = false;
      await expectLater(upload(padding: 5), throwsA(isA<ProviderFailure>()));
      expect(sends(), hasLength(1));
      expect(
        host.requests.where((q) => q['@type'] == 'editMessageCaption'),
        isEmpty,
      );
    },
  );

  test(
    'native unique ID cannot change between discovery and download',
    () async {
      await upload();
      final media = host.cloud.messages.values.last;
      final id = getFileId(media);
      final reader = await receiver(
        configure: (peer) {
          peer.beforeRequest = (q) {
            if (q['@type'] == 'getFile' && q['file_id'] == id) {
              final file = Map<String, Object?>.from(
                jsonDecode(jsonEncode(getMedia(media)['video'])) as Map,
              );
              (file['remote'] as Map)['unique_id'] = 'changed-native-identity';
              peer.files[id] = file;
            }
          };
        },
      );
      final output = File(p.join(root.path, 'identity-changed.mp4'));
      await expectLater(
        reader.download(
          key: 'shared/🎥 clip.mp4',
          destinationPath: output.path,
          cancellation: CancellationToken(),
          onProgress: (_) {},
        ),
        throwsA(isA<ProviderFailure>()),
      );
      expect(await output.exists(), false);
    },
  );

  test('aggregate budget counts duplicate v2 index payloads', () async {
    await upload(padding: 400);
    final original = host.cloud.messages.values.first;
    final copy = Map<String, Object?>.from(
      jsonDecode(jsonEncode(original)) as Map,
    );
    copy['id'] = host.cloud.nextMessageId++;
    host.cloud.messages[copy['id'] as int] = copy;
    final size = host.cloud.bytes[getFileId(original)]!.length;
    final limited = await receiver(budget: size + 20 < 1024 ? 1024 : size + 20);
    await expectLater(
      limited.list().toList(),
      throwsA(
        isA<ProviderFailure>().having((e) => e.retryable, 'retryable', true),
      ),
    );
  });
}
