part of 'provider.dart';

const _detailsCaption = 'File details';
const _detailsFilename = 'StudioDetails.json';
const _detailsAssociation = 'detailsLink';
const _recordingDetailsAssociation = 'recordingDetailsLink';

final class _PublicationPlan {
  _PublicationPlan(this.data);
  final Map<String, Object?> data;
  String get token => data['token'] as String;
  String get nonce => data['publicationId'] as String;
  RemoteFile get remote => RemoteFile.fromJson(_map(data['file']));
  Map<String, Object?>? get indexProof =>
      data['indexProof'] == null ? null : _map(data['indexProof']);
  Map<String, Object?>? get mediaProof =>
      data['mediaProof'] == null ? null : _map(data['mediaProof']);
  String? get link => data['detailsLink'] as String?;
  String get indexCaption => 'Studio index v2 $token $nonce';
  String get association =>
      data['association'] as String? ?? _detailsAssociation;
  String get mediaCaption => _publicationCaption(remote, association)!;
  bool get complete =>
      data['indexCaptionCleaned'] == true && mediaProof != null;
  TelegramVideoPresentation? get video => data['video'] == null
      ? null
      : TelegramVideoPresentation.fromJson(data['video']);
}

Object? _canonicalValue(Object? value) {
  if (value is Map) {
    final keys = value.keys.cast<String>().toList()..sort();
    return {for (final key in keys) key: _canonicalValue(value[key])};
  }
  if (value is List) return [for (final item in value) _canonicalValue(item)];
  return value;
}

String _canonicalJson(Object? value) => jsonEncode(_canonicalValue(value));
String _valueHash(Object? value) =>
    sha256.convert(utf8.encode(_canonicalJson(value))).toString();

String _partDate(DateTime utc) =>
    '${utc.year.toString().padLeft(4, '0')}-'
    '${utc.month.toString().padLeft(2, '0')}-'
    '${utc.day.toString().padLeft(2, '0')}';

String _partTime(DateTime utc) =>
    '${utc.hour.toString().padLeft(2, '0')}:'
    '${utc.minute.toString().padLeft(2, '0')}:'
    '${utc.second.toString().padLeft(2, '0')}';

String? _recordingDetailsCaption(RemoteFile remote) {
  final imported = remote.metadata['streamImport'];
  if (remote.metadata['kind'] == 'sharedFile' &&
      imported is Map &&
      imported['schemaVersion'] == 1) {
    final label = imported['name'];
    final raw = imported['recordedUtc'];
    final offset = imported['offsetUs'] ?? 0;
    if (label is! String ||
        label.trim().isEmpty ||
        label.length > 128 ||
        RegExp(
          r'[\x00-\x1f\x7f-\x9f\u061c\u200e\u200f\u2028-\u202e\u2066-\u2069\ufeff]',
        ).hasMatch(label) ||
        raw is! String ||
        offset is! int ||
        offset < 0 ||
        offset > 86400000000)
      return null;
    final time = DateTime.tryParse(raw);
    if (time == null || !time.isUtc || time.year < 2000 || time.year > 2100)
      return null;
    final start = time.add(Duration(microseconds: offset));
    return '${label.trim()} · ${_partDate(start)} ${_partTime(start)} UTC';
  }
  if (remote.metadata['kind'] != null) return null;
  try {
    final recording = RemoteRecordingIndex.parseFile(
      remote,
      providerId: remote.providerId,
    );
    final part = recording.segments.single;
    final creator = recording.creatorName.trim();
    // Keep normal Unicode (including complete emoji sequences) as-is. Reject
    // malformed UTF-16 and controls that can change the displayed line or order.
    if (utf8.decode(utf8.encode(creator)) != creator ||
        RegExp(
          r'[\x7f-\x9f\u061c\u200e\u200f\u2028-\u202e\u2066-\u2069\ufeff]',
        ).hasMatch(creator)) {
      return null;
    }
    final start = recording.startUtc.add(
      Duration(microseconds: part.startOffsetUs),
    );
    final end = recording.startUtc.add(
      Duration(microseconds: part.endOffsetUs),
    );
    if (start.year < 1 || end.year > 9999) return null;
    final date = _partDate(start);
    final endDate = _partDate(end);
    final endLabel = endDate == date
        ? _partTime(end)
        : '$endDate ${_partTime(end)}';
    return '$creator · $date ${_partTime(start)}–$endLabel UTC';
  } on FormatException {
    return null;
  }
}

String? _publicationCaption(RemoteFile remote, Object? association) =>
    switch (association) {
      _detailsAssociation => _detailsCaption,
      _recordingDetailsAssociation => _recordingDetailsCaption(remote),
      _ => null,
    };

List<Map<String, Object?>> _linkEntities(String caption, String link) => [
  {
    '@type': 'textEntity',
    'offset': 0,
    // Dart String.length and TDLib entity offsets both count UTF-16 code units.
    'length': caption.length,
    'type': {'@type': 'textEntityTypeTextUrl', 'url': link},
  },
];

Map<String, Object?> _captionObject(Map<String, Object?> message) {
  final caption = _map(_map(message['content'])['caption']);
  return {
    'text': caption['text'] is String ? caption['text'] : '',
    'entities': caption['entities'] is List ? caption['entities'] : <Object>[],
  };
}

bool _matchesCaption(
  Map<String, Object?> message,
  String text,
  List<Map<String, Object?>> entities,
  int version,
) => version == 1
    ? _caption(message) == text
    : _canonicalJson(_captionObject(message)) ==
          _canonicalJson({'text': text, 'entities': entities});

/// A candidate is usable only when its label also matches the validated index.
(String, String)? _linkedCaption(Map<String, Object?> message) {
  final caption = _captionObject(message);
  final text = caption['text'] as String;
  if (text.isEmpty || text.length > 640) return null;
  final entities = caption['entities'] as List;
  if (entities.length != 1 || entities.single is! Map) return null;
  final entity = entities.single as Map;
  final type = _map(entity['type']);
  final link = type['url'];
  if (link is! String ||
      !_isPrivateMessageLink(link) ||
      !_matchesCaption(message, text, _linkEntities(text, link), 2)) {
    return null;
  }
  return (link, text);
}

bool _isPrivateMessageLink(String link) {
  if (link.length > 512 || RegExp(r'[\x00-\x20\x7f]').hasMatch(link))
    return false;
  final uri = Uri.tryParse(link);
  return uri != null &&
      uri.scheme == 'https' &&
      {'t.me', 'telegram.me'}.contains(uri.host) &&
      uri.userInfo.isEmpty &&
      !uri.hasQuery &&
      !uri.hasFragment &&
      RegExp(r'^/c/[0-9]+/[0-9]+$').hasMatch(uri.path);
}

Map<String, Object?> _minimalFile(Map<String, Object?> file) => {
  'id': file['id'],
  'size': file['size'],
  'remote': {'unique_id': _remoteUnique(file)},
};

final class _LinkedMedia {
  const _LinkedMedia(this.messageId, this.kind, this.file, this.preview);
  final Uint8List? preview;
  final int messageId;
  final String kind;
  final Map<String, Object?> file;
}

final class _LinkedMediaGroup {
  _LinkedMediaGroup(this.first);
  final _LinkedMedia first;
  int count = 1;
}

final class _PendingV2Index {
  const _PendingV2Index(
    this.messageId,
    this.remote,
    this.mediaType,
    this.mediaCaption,
    this.uniqueId,
    this.publicationId,
  );
  final int messageId;
  final RemoteFile remote;
  final String mediaType, mediaCaption, uniqueId, publicationId;
}

extension _VersionedPublication on TelegramStorageProvider {
  File _publicationFile(String token) =>
      File(p.join(workDirectory.path, 'Publication-$token.json'));

  Future<_PublicationPlan?> _readPublication(String token) async {
    final file = _publicationFile(token);
    final kind = FileSystemEntity.typeSync(file.path, followLinks: false);
    if (kind == FileSystemEntityType.notFound) return null;
    if (kind != FileSystemEntityType.file || await file.length() > 512 * 1024) {
      throw const ProviderFailure(
        'The local Telegram publication plan is invalid. Original files were kept.',
      );
    }
    try {
      final raw = jsonDecode(await file.readAsString());
      if (raw is! Map) throw const FormatException();
      _jsonBounds(raw);
      final data = Map<String, Object?>.from(raw);
      final allowed = {
        'schemaVersion',
        'kind',
        'chatId',
        'token',
        'publicationId',
        'file',
        'metadataHash',
        'video',
        'association',
        'indexSha256',
        'indexBytes',
        'indexProof',
        'mediaProof',
        'detailsLink',
        'indexCaptionCleaned',
      };
      if (data.keys.any((key) => !allowed.contains(key)) ||
          data['schemaVersion'] != 2 ||
          data['kind'] != 'studioTelegramPublication' ||
          data['chatId'] != chatId ||
          data['token'] != token ||
          data['publicationId'] is! String ||
          !RegExp(
            r'^[A-Za-z0-9_-]{32}$',
          ).hasMatch(data['publicationId'] as String) ||
          data['metadataHash'] is! String ||
          data['indexCaptionCleaned'] is! bool)
        throw const FormatException();
      final plan = _PublicationPlan(data);
      final remote = plan.remote;
      _jsonBounds(remote.toJson());
      LocalFolderProvider.validateKey(remote.key);
      if (remote.providerId != id ||
          remote.bytes <= 0 ||
          remote.bytes > TelegramStorageProvider.maximumFileBytes ||
          !RegExp(r'^[a-f0-9]{64}$').hasMatch(remote.sha256) ||
          !remote.createdUtc.isUtc ||
          _token(remote.key, remote.sha256) != token ||
          remote.metadata.containsKey(telegramVideoPresentationKey) ||
          _valueHash(remote.metadata) != data['metadataHash'])
        throw const FormatException();
      // Missing association is the exact original v2 plan and caption.
      if (data.containsKey('association') &&
          (data['association'] != _recordingDetailsAssociation ||
              _recordingDetailsCaption(remote) == null)) {
        throw const FormatException();
      }
      if (plan.video != null &&
          (plan.video!.sourceBytes != remote.bytes ||
              plan.video!.sourceSha256 != remote.sha256))
        throw const FormatException();
      if ((data['indexSha256'] == null) != (data['indexBytes'] == null))
        throw const FormatException();
      if (data['indexSha256'] != null &&
          (data['indexSha256'] is! String ||
              !RegExp(
                r'^[a-f0-9]{64}$',
              ).hasMatch(data['indexSha256'] as String) ||
              data['indexBytes'] is! int ||
              (data['indexBytes'] as int) <= 0 ||
              (data['indexBytes'] as int) > 256 * 1024))
        throw const FormatException();
      for (final role in ['indexProof', 'mediaProof']) {
        final proof = data[role];
        if (proof == null) continue;
        if (proof is! Map ||
            proof['messageId'] is! int ||
            (proof['messageId'] as int) <= 0 ||
            proof['uniqueId'] is! String ||
            (proof['uniqueId'] as String).isEmpty ||
            (proof['uniqueId'] as String).length > 4096 ||
            proof['bytes'] is! int ||
            proof['bytes'] !=
                (role == 'indexProof' ? data['indexBytes'] : remote.bytes))
          throw const FormatException();
      }
      if (plan.link != null && !_isPrivateMessageLink(plan.link!))
        throw const FormatException();
      if ((plan.link != null ||
              data['indexCaptionCleaned'] == true ||
              plan.mediaProof != null) &&
          plan.indexProof == null)
        throw const FormatException();
      if (data['indexCaptionCleaned'] == true && plan.link == null)
        throw const FormatException();
      if (plan.mediaProof != null &&
          (plan.link == null || data['indexCaptionCleaned'] != true))
        throw const FormatException();
      return plan;
    } on FormatException {
      throw const ProviderFailure(
        'The local Telegram publication plan does not match this file. Original files were kept.',
      );
    } on TypeError {
      throw const ProviderFailure(
        'The local Telegram publication plan has invalid field types. Original files were kept.',
      );
    }
  }

  Future<void> _savePublication(_PublicationPlan plan) async {
    final file = _publicationFile(plan.token);
    final kind = FileSystemEntity.typeSync(file.path, followLinks: false);
    if (kind != FileSystemEntityType.file &&
        kind != FileSystemEntityType.notFound) {
      throw const ProviderFailure(
        'The local Telegram publication plan is invalid.',
      );
    }
    final content = _canonicalJson(plan.data);
    if (utf8.encode(content).length > 512 * 1024)
      throw const ProviderFailure('This local publication plan is too large.');
    final stage = File('${file.path}.${newTransferId()}.partial');
    try {
      await stage.writeAsString(content, flush: true);
      await stage.rename(file.path);
    } finally {
      if (await stage.exists()) await stage.delete();
    }
  }

  Future<_PublicationPlan> _newPublication(
    String key,
    int bytes,
    String digest,
    Map<String, Object?> metadata,
    TelegramVideoPresentation? video,
  ) async {
    final remote = RemoteFile(
      providerId: id,
      key: key,
      bytes: bytes,
      sha256: digest,
      createdUtc: DateTime.now().toUtc(),
      metadata: Map<String, Object?>.from(
        jsonDecode(_canonicalJson(metadata)) as Map,
      ),
    );
    _jsonBounds(remote.toJson());
    if (utf8.encode(_canonicalJson(remote.toJson())).length > 250 * 1024) {
      throw const ProviderFailure(
        'This recording’s metadata is too large to share.',
      );
    }
    final plan = _PublicationPlan({
      'schemaVersion': 2,
      'kind': 'studioTelegramPublication',
      'chatId': chatId,
      'token': _token(key, digest),
      'publicationId': newTransferId(),
      'file': remote.toJson(),
      'metadataHash': _valueHash(remote.metadata),
      'video': video?.toJson(),
      if (_recordingDetailsCaption(remote) != null)
        'association': _recordingDetailsAssociation,
      'indexSha256': null,
      'indexBytes': null,
      'indexProof': null,
      'mediaProof': null,
      'detailsLink': null,
      'indexCaptionCleaned': false,
    });
    await _savePublication(
      plan,
    ); // Protocol/canonical metadata exist before any dispatch.
    return plan;
  }

  Future<File> _publicationIndex(_PublicationPlan plan) async {
    final directory = Directory(
      p.join(workDirectory.path, 'Publication-${plan.token}'),
    );
    final kind = FileSystemEntity.typeSync(directory.path, followLinks: false);
    if (kind != FileSystemEntityType.directory &&
        kind != FileSystemEntityType.notFound) {
      throw const ProviderFailure(
        'The Telegram publication folder is invalid.',
      );
    }
    await directory.create(recursive: true);
    final file = File(p.join(directory.path, _detailsFilename));
    final content = _canonicalJson({
      'schemaVersion': 2,
      'kind': 'studioTelegramFile',
      'token': plan.token,
      'publicationId': plan.nonce,
      'file': plan.remote.toJson(),
      'telegram': {
        'chatId': chatId,
        'association': plan.association,
        'mediaType': plan.video == null ? 'document' : 'video',
      },
    });
    final bytes = utf8.encode(content);
    if (bytes.length > 256 * 1024)
      throw const ProviderFailure(
        'This recording’s metadata is too large to share.',
      );
    final digest = sha256.convert(bytes).toString();
    if (plan.data['indexSha256'] != null &&
        (plan.data['indexSha256'] != digest ||
            plan.data['indexBytes'] != bytes.length)) {
      throw const ProviderFailure(
        'The saved Telegram metadata changed. Original files were kept.',
      );
    }
    final fileKind = FileSystemEntity.typeSync(file.path, followLinks: false);
    if (fileKind == FileSystemEntityType.notFound) {
      final stage = File('${file.path}.${newTransferId()}.partial');
      try {
        await stage.writeAsBytes(bytes, flush: true);
        await stage.rename(file.path);
      } finally {
        if (await stage.exists()) await stage.delete();
      }
    } else if (fileKind != FileSystemEntityType.file ||
        await file.length() != bytes.length ||
        await sha256File(file) != digest) {
      throw const ProviderFailure(
        'The saved Telegram metadata file is invalid. Original files were kept.',
      );
    }
    if (plan.data['indexSha256'] == null) {
      plan.data['indexSha256'] = digest;
      plan.data['indexBytes'] = bytes.length;
      await _savePublication(plan);
    }
    return file;
  }

  Map<String, Object?> _acknowledgedProof(
    Map<String, Object?> message,
    int expectedBytes,
    String expectedType,
  ) {
    final media = _document(message);
    if (message['chat_id'] != chatId ||
        message['id'] is! int ||
        (message['id'] as int) <= 0 ||
        message['sending_state'] != null ||
        message['is_outgoing'] != true ||
        _map(message['content'])['@type'] != expectedType ||
        media == null ||
        _number(media.file['size']) != expectedBytes ||
        _remoteUnique(media.file).isEmpty) {
      throw const ProviderFailure(
        'Telegram did not confirm this publication’s own message. No duplicate was sent.',
        retryable: true,
      );
    }
    return {
      'messageId': message['id'],
      'uniqueId': _remoteUnique(media.file),
      'bytes': expectedBytes,
    };
  }

  Future<Map<String, Object?>> _proofMessage(
    Map<String, Object?> proof,
    String type,
  ) async {
    final message = await account.request('getMessage', {
      'chat_id': chatId,
      'message_id': proof['messageId'],
    });
    final checked = _acknowledgedProof(message, proof['bytes'] as int, type);
    if (checked['uniqueId'] != proof['uniqueId']) {
      throw const ProviderFailure(
        'The confirmed Telegram message no longer matches this publication. Original files were kept.',
      );
    }
    return message;
  }

  Future<String> _privateDetailsLink(int indexMessageId) async {
    try {
      final properties = await account.request('getMessageProperties', {
        'chat_id': chatId,
        'message_id': indexMessageId,
      });
      if (properties['can_get_link'] != true) throw const FormatException();
      final response = await account.request('getMessageLink', {
        'chat_id': chatId,
        'message_id': indexMessageId,
        'media_timestamp': 0,
        'checklist_task_id': 0,
        'poll_option_id': '',
        'for_album': false,
        'in_message_thread': false,
      });
      if (response['link'] is! String ||
          response['is_public'] != false ||
          !_isPrivateMessageLink(response['link'] as String))
        throw const FormatException();
      return response['link'] as String;
    } on TelegramException {
      throw const ProviderFailure(
        'The private File details link is unavailable. Keep Telegram connected and retry; no duplicate was sent.',
        retryable: true,
        retryAfter: Duration(seconds: 30),
      );
    } on FormatException {
      throw const ProviderFailure(
        'A private File details link is not available for this message. Check channel permissions and retry.',
        retryable: true,
        retryAfter: Duration(seconds: 30),
      );
    }
  }

  Future<bool> _previousV2File(
    Map<String, Object?> message,
    int bytes,
    String digest,
    String type,
    CancellationToken cancellation, {
    bool index = false,
  }) async {
    final media = _document(message);
    if (message['chat_id'] != chatId ||
        message['is_outgoing'] != true ||
        _map(message['content'])['@type'] != type ||
        media == null ||
        _number(media.file['size']) != bytes ||
        (index && media.name != _detailsFilename))
      return false;
    if (message['sending_state'] != null)
      return true; // Same locally pending native dispatch.
    if (_number(message['id']) <= 0 || _remoteUnique(media.file).isEmpty)
      return false;
    final cached = await _downloadCached(
      media.file,
      cancellation,
      (_, _) {},
      maximumBytes: index
          ? 256 * 1024
          : TelegramStorageProvider.maximumFileBytes,
    );
    return await sha256File(cached, cancellation: cancellation) == digest;
  }

  Future<void> _cleanIndexCaption(
    _PublicationPlan plan,
    CancellationToken cancellation,
  ) async {
    cancellation.throwIfCancelled();
    final proof = plan.indexProof!;
    var message = await _proofMessage(proof, 'messageDocument');
    final object = _document(message)!;
    final cached = await _downloadCached(
      object.file,
      cancellation,
      (_, _) {},
      maximumBytes: 256 * 1024,
    );
    if (await sha256File(cached, cancellation: cancellation) !=
        plan.data['indexSha256']) {
      throw const ProviderFailure(
        'The confirmed Telegram metadata failed its integrity check. No message was changed.',
      );
    }
    final link = await _privateDetailsLink(proof['messageId'] as int);
    if (plan.link != null && plan.link != link)
      throw const ProviderFailure(
        'The confirmed private details link changed. No message was changed.',
      );
    if (plan.link == null) {
      plan.data['detailsLink'] = link;
      await _savePublication(plan);
    }
    if (_matchesCaption(message, _detailsCaption, const [], 2)) {
      if (plan.data['indexCaptionCleaned'] != true) {
        plan.data['indexCaptionCleaned'] = true;
        await _savePublication(plan);
      }
      return;
    }
    if (!_matchesCaption(message, plan.indexCaption, const [], 2) ||
        _number(message['edit_date']) != 0) {
      throw const ProviderFailure(
        'This new metadata caption was changed separately. It was left unchanged; no duplicate was sent.',
      );
    }
    final properties = await account.request('getMessageProperties', {
      'chat_id': chatId,
      'message_id': proof['messageId'],
    });
    if (properties['can_be_edited'] != true)
      throw const ProviderFailure(
        'The metadata was delivered, but its caption cannot be cleaned yet. Check posting permissions and retry.',
        retryable: true,
        retryAfter: Duration(seconds: 30),
      );
    cancellation.throwIfCancelled();
    message = await _proofMessage(proof, 'messageDocument');
    if (_matchesCaption(message, _detailsCaption, const [], 2)) {
      plan.data['indexCaptionCleaned'] = true;
      await _savePublication(plan);
      return;
    }
    if (!_matchesCaption(message, plan.indexCaption, const [], 2) ||
        _number(message['edit_date']) != 0)
      throw const ProviderFailure(
        'The metadata caption changed while checking it. It was left unchanged.',
      );
    try {
      await account.request('editMessageCaption', {
        'chat_id': chatId,
        'message_id': proof['messageId'],
        'reply_markup': null,
        'caption': {
          '@type': 'formattedText',
          'text': _detailsCaption,
          'entities': <Object>[],
        },
        'show_caption_above_media': false,
      });
    } on TelegramException {
      // A lost edit acknowledgement is reconciled below, never by another send.
    }
    cancellation.throwIfCancelled();
    message = await _proofMessage(proof, 'messageDocument');
    if (!_matchesCaption(message, _detailsCaption, const [], 2))
      throw const ProviderFailure(
        'The metadata caption change is unconfirmed. Retry to reconcile it; no duplicate was sent.',
        retryable: true,
        retryAfter: Duration(seconds: 30),
      );
    plan.data['indexCaptionCleaned'] = true;
    await _savePublication(plan);
  }

  Future<RemoteFile> _uploadV2(
    _PublicationPlan plan,
    File source,
    CancellationToken cancellation,
    ProgressCallback onProgress,
  ) async {
    final remote = plan.remote;
    final index = await _publicationIndex(plan);
    cancellation.throwIfCancelled();
    if (plan.indexProof == null) {
      final sent = await _sendFile(
        index,
        _detailsFilename,
        '${plan.token}-index',
        plan.indexCaption,
        cancellation,
        (_, _) {},
        expectedSha256: plan.data['indexSha256'] as String,
        journalVersion: 2,
        validatePrevious: (message) => _previousV2File(
          message,
          plan.data['indexBytes'] as int,
          plan.data['indexSha256'] as String,
          'messageDocument',
          cancellation,
          index: true,
        ),
      );
      plan.data['indexProof'] = _acknowledgedProof(
        sent,
        plan.data['indexBytes'] as int,
        'messageDocument',
      );
      await _savePublication(plan);
    }
    await _cleanIndexCaption(plan, cancellation);
    cancellation.throwIfCancelled();
    final caption = plan.mediaCaption;
    final captionEntities = _linkEntities(caption, plan.link!);
    if (plan.mediaProof == null) {
      final type = plan.video == null ? 'messageDocument' : 'messageVideo';
      final sent = await _sendFile(
        source,
        p.basename(remote.key),
        plan.token,
        caption,
        cancellation,
        (done, total) => onProgress(TransferProgress(done, total)),
        expectedSha256: remote.sha256,
        video: plan.video,
        captionEntities: captionEntities,
        journalVersion: 2,
        validatePrevious: (message) => _previousV2File(
          message,
          remote.bytes,
          remote.sha256,
          type,
          cancellation,
        ),
      );
      plan.data['mediaProof'] = _acknowledgedProof(sent, remote.bytes, type);
      await _savePublication(plan);
    } else {
      final message = await _proofMessage(
        plan.mediaProof!,
        plan.video == null ? 'messageDocument' : 'messageVideo',
      );
      if (!_matchesCaption(message, caption, captionEntities, 2))
        throw const ProviderFailure(
          'The confirmed file details link changed. No message was changed or resent.',
        );
    }
    onProgress(TransferProgress(remote.bytes, remote.bytes));
    return remote;
  }
}
