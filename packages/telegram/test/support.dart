import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:studio_telegram/studio_telegram.dart';

/// Test-only secure-store contract host. Production must use native credentials.
final class TestSecrets implements TelegramSecretStore {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> remove(String key) async {
    values.remove(key);
  }
}

/// Test-only TDLib JSON protocol peer; all uploaded/downloaded bytes are real
/// temporary files. It deliberately emits acknowledgement before send response.
final class TestTdHost implements TdJsonTransport {
  TestTdHost(this.directory, {TestTelegramCloud? cloud})
    : cloud = cloud ?? TestTelegramCloud();
  final Directory directory;
  final TestTelegramCloud cloud;
  final requests = <Map<String, Object?>>[];
  final _messages = StreamController<Map<String, Object?>>.broadcast(
    sync: true,
  );
  final files = <int, Map<String, Object?>>{};
  final generationFiles = <String, int>{};
  final generationPaths = <int, String>{};
  final generationNames = <int, String>{};
  final generationTypes = <int, String>{};
  final completedGeneration = <int>{};
  String version = '1.8.71';
  String state = 'authorizationStateWaitTdlibParameters';
  bool closed = false, readOnly = false, publicChannel = false;
  bool protectedChannel = false;
  bool shortenScrubName = false;
  bool denyEdit = false, denyLink = false;
  bool failEditOnce = false, lostEditAcknowledgementOnce = false;
  bool pauseIndexAcknowledgement = false, pauseMediaAcknowledgement = false;
  List<Map<String, Object?>> sponsored = [];
  bool failIndexSendOnce = false, pauseFinalAcknowledgement = false;
  bool reuseGeneratedFiles = false, failNextDocumentSend = false;
  bool missFinalFileUpdate = false;
  bool withholdUploadPayload = false;
  bool staleDownloadResponses = false;
  Future<void>? releaseWholeDownload;
  final _pendingWholeDownloads = <int, Object>{};
  final fileUniqueIds = <int, String>{};
  final generatedConversions = <String, int>{};
  int? nextErrorCode;
  String? nextErrorMessage;
  void Function(Map<String, Object?>)? beforeRequest;
  Future<void>? finishGenerationAck;
  Map<String, Object?>? Function(Map<String, Object?>)? responseOverride;
  @override
  Stream<Map<String, Object?>> get messages => _messages.stream;
  void update(Map<String, Object?> value) {
    if (!closed) _messages.add(value);
  }

  void auth(String type, [Map<String, Object?> values = const {}]) {
    state = type;
    update({
      '@type': 'updateAuthorizationState',
      'authorization_state': {'@type': type, ...values},
    });
  }

  /// Model TDLib reopening a persisted full local file and confirmed parts.
  /// The reopened peer can assign a different session-local file ID.
  int restoreCompletedGeneration(TestTdHost previous, String conversion) {
    if (!identical(cloud, previous.cloud) ||
        !p.equals(directory.absolute.path, previous.directory.absolute.path)) {
      throw StateError('Use the same synthetic TDLib profile.');
    }
    final oldId = previous.generatedConversions[conversion]!;
    final oldFile = previous.files[oldId]!;
    final path = previous.generationPaths[oldId]!;
    if (!previous.completedGeneration.contains(oldId) ||
        !File(path).existsSync()) {
      throw StateError('The fixture must have finished local generation.');
    }
    final id = cloud.nextFileId++;
    generatedConversions[conversion] = id;
    generationPaths[id] = path;
    generationNames[id] = previous.generationNames[oldId]!;
    generationTypes[id] = previous.generationTypes[oldId]!;
    completedGeneration.add(id);
    cloud.bytes[id] = cloud.bytes[oldId]!;
    cloud.names[id] = cloud.names[oldId]!;
    files[id] = _file(
      id,
      cloud.bytes[id]!.length,
      path: path,
      complete: true,
      uploadActive: true,
      uploaded: (oldFile['remote'] as Map)['uploaded_size'] as int,
    );
    reuseGeneratedFiles = true;
    return id;
  }

  @override
  void send(Map<String, Object?> request) {
    requests.add(
      Map<String, Object?>.from(jsonDecode(jsonEncode(request)) as Map),
    );
    unawaited(() async {
      try {
        beforeRequest?.call(request);
        final result =
            responseOverride?.call(request) ?? await _handle(request);
        if (request['@type'] == 'finishFileGeneration' &&
            finishGenerationAck != null) {
          await finishGenerationAck;
        }
        update({...result, '@extra': request['@extra']});
      } catch (_) {
        update({
          '@type': 'error',
          'code': 500,
          'message': 'TEST_HOST_FAILURE',
          '@extra': request['@extra'],
        });
      }
    }());
  }

  Future<Map<String, Object?>> _handle(Map<String, Object?> q) async {
    final method = q['@type'];
    if (nextErrorCode != null) {
      final code = nextErrorCode!;
      nextErrorCode = null;
      return {
        '@type': 'error',
        'code': code,
        'message': nextErrorMessage ?? 'TEST_FAILURE',
      };
    }
    switch (method) {
      case 'getOption':
        return {'@type': 'optionValueString', 'value': version};
      case 'getAuthorizationState':
        return {'@type': state};
      case 'setTdlibParameters':
        await Directory(
          q['database_directory'] as String,
        ).create(recursive: true);
        await Directory(q['files_directory'] as String).create(recursive: true);
        auth('authorizationStateWaitPhoneNumber');
        return {'@type': 'ok'};
      case 'loadChats':
        return {'@type': 'ok'};
      case 'getChats':
        return {
          '@type': 'chats',
          'chat_ids': [-100100],
        };
      case 'getChat':
        return {
          '@type': 'chat',
          'id': q['chat_id'],
          'title': 'Private collaborators',
          'has_protected_content': protectedChannel,
          'type': {
            '@type': 'chatTypeSupergroup',
            'supergroup_id': 100,
            'is_channel': true,
          },
        };
      case 'getSupergroup':
        return {
          '@type': 'supergroup',
          'id': 100,
          'is_channel': true,
          'usernames': publicChannel
              ? {
                  'active_usernames': ['public_name'],
                  'editable_username': 'public_name',
                }
              : null,
          'status': readOnly
              ? {'@type': 'chatMemberStatusMember'}
              : {
                  '@type': 'chatMemberStatusAdministrator',
                  'rights': {'can_post_messages': true},
                },
        };
      case 'getChatSponsoredMessages':
        return {'@type': 'sponsoredMessages', 'messages': sponsored};
      case 'getChatHistory':
        final from = q['from_message_id'] as int;
        final all =
            cloud.messages.values
                .where((m) => m['chat_id'] == q['chat_id'])
                .toList()
              ..sort((a, b) => (b['id'] as int).compareTo(a['id'] as int));
        final page = all
            .where((m) => from == 0 || (m['id'] as int) <= from)
            .take(q['limit'] as int)
            .toList();
        return {
          '@type': 'messages',
          'total_count': all.length,
          'messages': page.map(_localMessage).toList(),
        };
      case 'getMessage':
        final message = cloud.messages[q['message_id']];
        if (message == null || message['chat_id'] != q['chat_id'])
          return {
            '@type': 'error',
            'code': 404,
            'message': 'MESSAGE_NOT_FOUND',
          };
        return _localMessage(message);
      case 'getMessageProperties':
        final message = cloud.messages[q['message_id']];
        if (message == null || message['chat_id'] != q['chat_id']) {
          return {
            '@type': 'error',
            'code': 404,
            'message': 'MESSAGE_NOT_FOUND',
          };
        }
        return {
          '@type': 'messageProperties',
          'can_get_link': !denyLink,
          'can_be_edited':
              !denyEdit &&
              !readOnly &&
              cloud.owners[message['id']] == directory.absolute.path,
        };
      case 'getMessageLink':
        final message = cloud.messages[q['message_id']];
        if (message == null || message['chat_id'] != q['chat_id']) {
          return {
            '@type': 'error',
            'code': 404,
            'message': 'MESSAGE_NOT_FOUND',
          };
        }
        if (denyLink)
          return {'@type': 'error', 'code': 403, 'message': 'TEST_LINK_DENIED'};
        if (q['media_timestamp'] != 0 ||
            q['checklist_task_id'] != 0 ||
            q['poll_option_id'] != '' ||
            q['for_album'] != false ||
            q['in_message_thread'] != false) {
          return {
            '@type': 'error',
            'code': 400,
            'message': 'TEST_LINK_FIELDS_INVALID',
          };
        }
        final chat = (q['chat_id'] as int).abs().toString();
        final privateId = chat.startsWith('100') ? chat.substring(3) : chat;
        return {
          '@type': 'messageLink',
          'link': 'https://t.me/c/$privateId/${message['id']}',
          'is_public': false,
        };
      case 'editMessageCaption':
        final message = cloud.messages[q['message_id']];
        if (message == null || message['chat_id'] != q['chat_id']) {
          return {
            '@type': 'error',
            'code': 404,
            'message': 'MESSAGE_NOT_FOUND',
          };
        }
        if (denyEdit ||
            readOnly ||
            cloud.owners[message['id']] != directory.absolute.path) {
          return {'@type': 'error', 'code': 403, 'message': 'TEST_EDIT_DENIED'};
        }
        if (failEditOnce) {
          failEditOnce = false;
          return {
            '@type': 'error',
            'code': 500,
            'message': 'TEST_EDIT_FAILED_BEFORE_CHANGE',
          };
        }
        if (q['reply_markup'] != null ||
            q['show_caption_above_media'] != false ||
            q['caption'] is! Map) {
          return {
            '@type': 'error',
            'code': 400,
            'message': 'TEST_EDIT_FIELDS_INVALID',
          };
        }
        message['content'] = {
          ...message['content'] as Map,
          'caption': _formattedText(q['caption']),
        };
        message['edit_date'] = 1796306401;
        if (lostEditAcknowledgementOnce) {
          lostEditAcknowledgementOnce = false;
          // Applied edit, simulated lost response. Provider must read back the
          // message; this error is never an acknowledgement of the edit.
          return {
            '@type': 'error',
            'code': 408,
            'message': 'TEST_EDIT_RESPONSE_LOST',
          };
        }
        return _localMessage(message);
      case 'getFileDownloadedPrefixSize':
        return {'@type': 'fileDownloadedPrefixSize', 'size': 0};
      case 'getFile':
        final id = q['file_id'] as int;
        if (!cloud.bytes.containsKey(id))
          return {'@type': 'error', 'code': 404, 'message': 'FILE_NOT_FOUND'};
        return files.putIfAbsent(id, () => _file(id, cloud.bytes[id]!.length));
      case 'preliminaryUploadFile':
        final input = q['file'] as Map;
        final conversion = input['conversion'] as String;
        final cached = generatedConversions[conversion];
        if (reuseGeneratedFiles &&
            cached != null &&
            completedGeneration.contains(cached))
          return files[cached]!;
        final id = cloud.nextFileId++;
        generatedConversions[conversion] = id;
        final generation = id.toString();
        final target = p.join(directory.path, 'files', 'generated-$id.bin');
        await Directory(p.dirname(target)).create(recursive: true);
        generationFiles[generation] = id;
        generationPaths[id] = target;
        generationNames[id] = p.basename(input['original_path'] as String);
        generationTypes[id] = (q['file_type'] as Map)['@type'] as String;
        final file = _file(
          id,
          input['expected_size'] as int,
          path: target,
          uploadActive: true,
        );
        files[id] = file;
        update({
          '@type': 'updateFileGenerationStart',
          'generation_id': generation,
          'original_path': input['original_path'],
          'destination_path': target,
          'conversion': input['conversion'],
        });
        return file;
      case 'setFileGenerationProgress':
        final id = generationFiles[q['generation_id'].toString()]!;
        final prefix = q['local_prefix_size'] as int;
        final file = files[id]!;
        file['remote'] = {
          ...(file['remote'] as Map),
          'uploaded_size': prefix > 0 ? prefix - 1 : 0,
        };
        update({'@type': 'updateFile', 'file': file});
        return {'@type': 'ok'};
      case 'finishFileGeneration':
        final id = generationFiles[q['generation_id'].toString()]!;
        if (q['error'] == null) {
          cloud.bytes[id] = await File(generationPaths[id]!).readAsBytes();
          cloud.names[id] = generationNames[id]!;
          completedGeneration.add(id);
          files[id] = _file(
            id,
            cloud.bytes[id]!.length,
            path: generationPaths[id]!,
            complete: true,
            uploadActive: true,
            uploaded: withholdUploadPayload && cloud.bytes[id]!.isNotEmpty
                ? cloud.bytes[id]!.length - 1
                : cloud.bytes[id]!.length,
          );
          if (!missFinalFileUpdate)
            update({'@type': 'updateFile', 'file': files[id]});
        }
        return {'@type': 'ok'};
      case 'sendMessage':
        final input = q['input_message_content'] as Map;
        if (input['@type'] == 'inputMessageText')
          return {
            '@type': 'message',
            'id': cloud.nextMessageId++,
            'chat_id': q['chat_id'],
          };
        final isVideo = input['@type'] == 'inputMessageVideo';
        final object = input[isVideo ? 'video' : 'document'] as Map;
        final fileId =
            (object[isVideo ? 'video' : 'document'] as Map)['id'] as int;
        if (generationTypes[fileId] !=
            (isVideo ? 'fileTypeVideo' : 'fileTypeDocument')) {
          return {
            '@type': 'error',
            'code': 400,
            'message': 'TEST_FILE_TYPE_MISMATCH',
          };
        }
        final caption = ((input['caption'] as Map)['text']) as String;
        if (failNextDocumentSend) {
          failNextDocumentSend = false;
          return {
            '@type': 'error',
            'code': 500,
            'message': 'TEST_FAILED_BEFORE_SEND',
          };
        }
        if (caption.startsWith('Studio index') && failIndexSendOnce) {
          failIndexSendOnce = false;
          return {
            '@type': 'error',
            'code': 500,
            'message': 'TEST_FAILED_BEFORE_SEND',
          };
        }
        if (!completedGeneration.contains(fileId))
          return {
            '@type': 'error',
            'code': 400,
            'message': 'TEST_GENERATION_NOT_FINISHED',
          };
        final pending = -cloud.nextMessageId;
        final id = cloud.nextMessageId++;
        files[fileId] = _file(
          fileId,
          cloud.bytes[fileId]!.length,
          path: generationPaths[fileId]!,
          complete: true,
          uploaded: cloud.bytes[fileId]!.length,
          uploadComplete: true,
        );
        update({'@type': 'updateFile', 'file': files[fileId]});
        final message = {
          '@type': 'message',
          'id': id,
          'chat_id': q['chat_id'],
          'date': 1796306400,
          'edit_date': 0,
          'sending_state': null,
          'content': {
            '@type': isVideo ? 'messageVideo' : 'messageDocument',
            'caption': _formattedText(input['caption']),
            (isVideo ? 'video' : 'document'): {
              '@type': isVideo ? 'video' : 'document',
              'file_name':
                  shortenScrubName &&
                      cloud.names[fileId]!.startsWith('StudioPreview-')
                  ? 'StudioPreview_${cloud.names[fileId]!.split('-')[1]}.bin'
                  : cloud.names[fileId],
              'mime_type': cloud.names[fileId]!.endsWith('.json')
                  ? 'application/json'
                  : 'video/mp4',
              if (isVideo) ...{
                'duration': object['duration'],
                'width': object['width'],
                'height': object['height'],
                'supports_streaming': object['supports_streaming'],
              },
              (isVideo ? 'video' : 'document'): files[fileId],
            },
          },
        };
        cloud.messages[id] = message;
        cloud.owners[id] = directory.absolute.path;
        final index =
            caption.startsWith('Studio index v1 ') ||
            caption.startsWith('Studio index v2 ');
        if (!pauseFinalAcknowledgement &&
            !(index ? pauseIndexAcknowledgement : pauseMediaAcknowledgement))
          update({
            '@type': 'updateMessageSendSucceeded',
            'old_message_id': pending,
            'message': _localMessage(message),
          });
        return {
          ..._localMessage(message),
          'id': pending,
          'sending_state': {
            '@type': 'messageSendingStatePending',
            'sending_id': 0,
          },
        };
      case 'downloadFile':
        final id = q['file_id'] as int;
        final bytes = cloud.bytes[id]!;
        final target = File(
          p.join(directory.path, 'files', 'download-$id.bin'),
        );
        await target.parent.create(recursive: true);
        final offset = q['offset'] as int, limit = q['limit'] as int;
        final end = limit == 0
            ? bytes.length
            : (offset + limit).clamp(0, bytes.length);
        Future<void> writeRange() async {
          final handle = await target.open(
            mode: offset != 0 && target.existsSync()
                ? FileMode.append
                : FileMode.write,
          );
          await handle.setPosition(offset);
          await handle.writeFrom(bytes, offset, end);
          await handle.close();
          files[id] = _file(
            id,
            bytes.length,
            path: target.path,
            complete: end == bytes.length,
            downloaded: end,
            downloadOffset: offset,
            prefix: end - offset,
          );
          update({'@type': 'updateFile', 'file': files[id]});
        }
        final release = releaseWholeDownload;
        if (limit == 0 && release != null) {
          final active = _file(id, bytes.length, downloadOffset: offset);
          (active['local'] as Map)['is_downloading_active'] = true;
          files[id] = active;
          final pending = Object();
          _pendingWholeDownloads[id] = pending;
          unawaited(
            release.then((_) async {
              if (!identical(_pendingWholeDownloads[id], pending)) return;
              _pendingWholeDownloads.remove(id);
              await writeRange();
            }),
          );
          return active;
        }
        await writeRange();
        if (staleDownloadResponses) {
          return {
            ...files[id]!,
            'local': {
              ...(files[id]!['local'] as Map),
              'is_downloading_completed': false,
              'is_downloading_active': true,
              'downloaded_size': offset,
              'downloaded_prefix_size': 0,
            },
          };
        }
        return files[id]!;
      case 'cancelDownloadFile':
        _pendingWholeDownloads.remove(q['file_id']);
        return {'@type': 'ok'};
      default:
        return {'@type': 'ok'};
    }
  }

  // Native TDLib serializes constructors on output even if a typed request
  // object omitted its tag. Do not merely echo request JSON: that would hide
  // comparison bugs when real response entities contain @type:textEntity.
  Map<String, Object?> _formattedText(Object? raw) {
    final caption = Map<String, Object?>.from(raw as Map);
    final entities = caption['entities'] as List;
    return {
      ...caption,
      '@type': 'formattedText',
      'entities': [
        for (final entity in entities)
          {...Map<String, Object?>.from(entity as Map), '@type': 'textEntity'},
      ],
    };
  }

  Map<String, Object?> _localMessage(Map<String, Object?> message) {
    final copied = Map<String, Object?>.from(
      jsonDecode(jsonEncode(message)) as Map,
    );
    copied['is_outgoing'] =
        cloud.owners[message['id']] == directory.absolute.path;
    final content = copied['content'];
    if (content is Map && content['caption'] is Map) {
      content['caption'] = _formattedText(content['caption']);
    }
    if (content is Map &&
        (content['document'] is Map || content['video'] is Map)) {
      final kind = content['@type'] == 'messageVideo' ? 'video' : 'document';
      final document = content[kind] as Map;
      final file = document[kind] as Map;
      final id = file['id'] as int;
      document[kind] = files[id] ?? _file(id, cloud.bytes[id]!.length);
    }
    return copied;
  }

  Map<String, Object?> _file(
    int id,
    int size, {
    String path = '',
    bool complete = false,
    int downloaded = 0,
    int uploaded = 0,
    bool uploadActive = false,
    bool uploadComplete = false,
    int downloadOffset = 0,
    int prefix = 0,
  }) => {
    '@type': 'file',
    'id': id,
    'size': size,
    'expected_size': size,
    'local': {
      '@type': 'localFile',
      'path': path,
      'can_be_downloaded': true,
      'is_downloading_active': false,
      'is_downloading_completed': complete,
      'download_offset': downloadOffset,
      'downloaded_prefix_size': complete ? size : prefix,
      'downloaded_size': complete ? size : downloaded,
    },
    'remote': {
      '@type': 'remoteFile',
      'id': 'remote-$id',
      'unique_id': fileUniqueIds[id] ?? 'unique-$id',
      'is_uploading_active': uploadActive,
      'is_uploading_completed': uploadComplete,
      'uploaded_size': uploaded,
    },
  };
  @override
  Future<void> close() async {
    if (closed) return;
    closed = true;
    await _messages.close();
  }
}

final class TestTelegramCloud {
  int nextFileId = 1, nextMessageId = 1000;
  final bytes = <int, List<int>>{};
  final names = <int, String>{};
  final messages = <int, Map<String, Object?>>{};
  final owners = <int, String>{};
}

Future<TelegramAccount> openTestAccount(
  TestTdHost host,
  TestSecrets secrets,
) async {
  final account = await TelegramAccount.open(
    transport: host,
    configuration: TelegramConfiguration(
      apiId: 12345,
      apiHash: '0' * 32,
      sessionDirectory: host.directory,
      deviceModel: 'Explicit test peer',
      applicationVersion: '0.3.0-test',
    ),
    secrets: secrets,
  );
  host.auth('authorizationStateReady');
  return account;
}
