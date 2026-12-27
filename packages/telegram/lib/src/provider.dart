import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:studio_storage/studio_storage.dart';

import 'account.dart';
import 'cache_path.dart';
import 'download_path.dart';
import 'video_presentation.dart';

part 'publication.dart';
part 'thumbnail.dart';
part 'scrub_packs.dart';

typedef TelegramSegmentProbe =
    Future<TelegramVideoPresentation?> Function(
      String path,
      String verifiedSha256,
      CancellationToken cancellation,
    );

/// Ordinary personal-account documents in one explicitly selected private
/// channel. Original bytes are never silently transcoded. New shares and recording segments
/// with locally probed, hash-bound video facts may use video presentation.
/// Companion JSON documents are readable metadata, never proprietary chunks.
final class TelegramStorageProvider
    implements StorageProvider, RelocatedUploadProvider {
  TelegramStorageProvider({
    required this.id,
    required this.account,
    required this.chatId,
    required this.workDirectory,
    this.segmentProbe,
    this.maximumHistoryMessages = 20000,
    this.operationTimeout = const Duration(hours: 12),
    this.maximumScanBytes = 16 * 1024 * 1024,
    this.newPublicationVersion = 2,
  }) {
    if (id.isEmpty ||
        chatId >= 0 ||
        !p.isAbsolute(workDirectory.path) ||
        maximumHistoryMessages < 100 ||
        maximumHistoryMessages > 100000 ||
        operationTimeout <= Duration.zero ||
        maximumScanBytes < 1024 ||
        maximumScanBytes > 16 * 1024 * 1024 ||
        (newPublicationVersion != 1 && newPublicationVersion != 2))
      throw ArgumentError(
        'Choose a private Telegram channel and application working folder.',
      );
  }
  @override
  final String id;
  final TelegramAccount account;
  final int chatId, maximumHistoryMessages;
  final int maximumScanBytes;
  Map<String, _ScrubDocument>? _scrubDocuments;

  /// Distributor rollout choice; an existing durable plan/journal always wins.
  final int newPublicationVersion;
  final Directory workDirectory;
  final TelegramSegmentProbe? segmentProbe;
  final Duration operationTimeout;
  static const maximumFileBytes = 1800000000;
  @override
  final ProviderCapabilities capabilities = const ProviderCapabilities(
    resumable: true,
    independentIntegrityVerification: false,
    maximumFileBytes: maximumFileBytes,
  );
  static final Set<String> _activeKeys = {};
  static final Set<String> _downloadOwners = {};
  static final Map<String, Future<void>> _nativeDownloads = {};
  static const _maximumLegacyIdentitySearches = 8;

  ProviderFailure _failure(TelegramException error) => ProviderFailure(
    error.message,
    retryable: error.retryable,
    retryAfter: error.retryAfter,
    networkUnavailable: error.code == 408 || error.code >= 500,
    requiresAuthentication: error.code == 401,
  );
  Future<T> _guard<T>(Future<T> Function() operation) async {
    try {
      return await operation();
    } on TelegramException catch (e) {
      throw _failure(e);
    } on FileSystemException catch (e) {
      final full = e.osError?.errorCode == (Platform.isWindows ? 112 : 28);
      throw ProviderFailure(
        full
            ? 'Storage is full. Free some space to continue sharing. Original footage was kept.'
            : 'Telegram could not access the local file. Check storage and permissions.',
        retryable: true,
        storageFull: full,
        retryAfter: Duration(seconds: full ? 60 : 10),
      );
    }
  }

  @override
  Future<void> checkAvailable() => _guard(() async {
    await account.privateDestination(chatId);
    await _prepareWork();
  });

  Future<void> _prepareWork() async {
    final kind = FileSystemEntity.typeSync(
      workDirectory.path,
      followLinks: false,
    );
    if (kind != FileSystemEntityType.notFound &&
        kind != FileSystemEntityType.directory)
      throw const ProviderFailure('The Telegram working folder is invalid.');
    await workDirectory.create(recursive: true);
  }

  String _token(String key, String hash) =>
      sha256.convert(utf8.encode('$chatId\n$key\n$hash')).toString();

  Stream<Map<String, Object?>> _history([
    CancellationToken? cancellation,
  ]) async* {
    var from = 0, seen = 0;
    final ids = <int>{};
    while (true) {
      cancellation?.throwIfCancelled();
      final page = await account.request('getChatHistory', {
        'chat_id': chatId,
        'from_message_id': from,
        'offset': 0,
        'limit': 100,
        'only_local': false,
      });
      final rows = page['messages'];
      if (rows is! List || rows.isEmpty) return;
      var added = 0;
      for (final raw in rows) {
        if (raw is! Map) continue;
        cancellation?.throwIfCancelled();
        final value = Map<String, Object?>.from(raw);
        final messageId = value['id'];
        if (value['chat_id'] != chatId ||
            messageId is! int ||
            !ids.add(messageId))
          continue;
        seen++;
        added++;
        yield value;
      }
      if (added == 0) return;
      final last = rows.last;
      if (last is! Map || last['id'] is! int)
        throw const ProviderFailure(
          'Telegram returned invalid channel history.',
        );
      from = last['id'] as int;
      if (seen >= maximumHistoryMessages) {
        throw const ProviderFailure(
          'This channel has more history than can be checked safely. Use a dedicated recording channel or increase the reviewed history limit.',
        );
      }
    }
  }

  Future<Map<String, Object?>?> _searchLegacyMedia(
    int messageId,
    CancellationToken? cancellation,
  ) async {
    cancellation?.throwIfCancelled();
    try {
      // A nonempty query takes TDLib's server search path even when the
      // getMessage response is already cached (see the package README).
      final result = await account.request('searchChatMessages', {
        'chat_id': chatId,
        'query': 'Studio',
        'from_message_id': messageId,
        'offset': -1,
        'limit': 2,
      }, const Duration(seconds: 5));
      final rows = result['messages'];
      if (result['@type'] != 'foundChatMessages' ||
          rows is! List ||
          rows.length > 2)
        return null;
      // TDLib can return an adjacent search result around the exact anchor.
      final matches = rows.whereType<Map>().where(
        (message) => message['id'] == messageId,
      );
      if (matches.length != 1) return null;
      final message = matches.single;
      if (message['@type'] != 'message' || message['chat_id'] != chatId)
        return null;
      return Map<String, Object?>.from(message);
    } on TelegramException {
      // The original candidate remains excluded if optional recovery fails.
      return null;
    } finally {
      cancellation?.throwIfCancelled();
    }
  }

  Future<
    ({
      Map<String, _Reference> files,
      List<ProviderFailure> issues,
      Set<String> v2Tokens,
      List<RemoteFile> v2Details,
    })
  >
  _scan([CancellationToken? cancellation, _ThumbnailBudget? previews]) async {
    await checkAvailable();
    final files = <String, _Reference>{}, conflicted = <String>{};
    final issues = <ProviderFailure>[];
    final linked = <(String, String), _LinkedMediaGroup>{};
    final pending = <_PendingV2Index>[];
    final v2Tokens = <String>{};
    final legacyIdentitySearches = <int>{};
    var scannedIndexBytes = 0;
    void add(
      RemoteFile remote,
      Map<String, Object?> file,
      _MediaAssociation association,
      Uint8List? preview,
    ) {
      if (conflicted.contains(remote.key)) return;
      final old = files[remote.key];
      if (old != null &&
          (old.remote.sha256 != remote.sha256 ||
              old.remote.bytes != remote.bytes ||
              _canonicalJson(old.remote.metadata) !=
                  _canonicalJson(remote.metadata))) {
        files.remove(remote.key);
        conflicted.add(remote.key);
        issues.add(
          const ProviderFailure(
            'Conflicting shared file metadata was excluded from this channel.',
          ),
        );
        return;
      }
      files[remote.key] = _Reference(
        RemoteFile(
          providerId: id,
          key: remote.key,
          bytes: remote.bytes,
          sha256: remote.sha256,
          createdUtc: remote.createdUtc,
          metadata: remote.metadata,
        ),
        _minimalFile(file),
        association,
      );
      if (preview != null && remote.key.toLowerCase().endsWith('.mp4')) {
        _videoPreviews[files[remote.key]!.remote] = preview;
      }
    }

    final scrubDocuments = <String, _ScrubDocument>{};
    await for (final message in _history(cancellation)) {
      final caption = _caption(message);
      if (caption == _scrubCaption) {
        _indexScrubDocument(scrubDocuments, message);
        continue;
      }
      final document = _document(message);
      final linkedCaption = _linkedCaption(message);
      if (linkedCaption != null &&
          document != null &&
          message['sending_state'] == null &&
          _number(message['id']) > 0 &&
          message['can_be_saved'] != false) {
        final candidate = _LinkedMedia(
          _number(message['id']),
          _map(message['content'])['@type'] as String,
          _minimalFile(document.file),
          previews?.read(message),
        );
        final group = linked[linkedCaption];
        if (group == null) {
          linked[linkedCaption] = _LinkedMediaGroup(candidate);
        } else {
          group.count++;
        }
      }
      final legacy = caption.startsWith('Studio index v1 ');
      final versioned =
          document?.name == _detailsFilename &&
          (caption.startsWith('Studio index v2 ') ||
              _matchesCaption(message, _detailsCaption, const [], 2));
      if (!legacy && !versioned) continue;
      try {
        if (legacy) {
          final legacyToken = caption
              .substring('Studio index v1 '.length)
              .trim();
          if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(legacyToken) ||
              document == null ||
              !_isIndexFilename(document.name, legacyToken))
            throw const FormatException();
        }
        if (document == null ||
            _map(message['content'])['@type'] != 'messageDocument' ||
            message['sending_state'] != null ||
            _number(message['id']) <= 0 ||
            _number(document.file['size']) > 256 * 1024)
          throw const FormatException();
        final cached = await _downloadCached(
          document.file,
          cancellation ?? CancellationToken(),
          (_, _) {},
          maximumBytes: 256 * 1024,
        );
        final indexBytes = await cached.length();
        if (indexBytes > maximumScanBytes - scannedIndexBytes)
          throw const ProviderFailure(
            'This Telegram library exceeds the supported metadata scan budget. Use a separate recording channel; your saved library and original files were kept.',
            retryable: true,
          );
        scannedIndexBytes += indexBytes;
        final raw = jsonDecode(await cached.readAsString());
        _jsonBounds(raw);
        if (raw is! Map ||
            raw['kind'] != 'studioTelegramFile' ||
            raw['schemaVersion'] != (legacy ? 1 : 2))
          throw const FormatException();
        final envelope = Map<String, Object?>.from(raw);
        final remote = RemoteFile.fromJson(_map(envelope['file']));
        try {
          LocalFolderProvider.validateKey(remote.key);
        } on ProviderFailure {
          throw const FormatException();
        }
        final token = _token(remote.key, remote.sha256);
        if (remote.metadata.containsKey(telegramVideoPresentationKey) ||
            remote.bytes <= 0 ||
            remote.bytes > maximumFileBytes ||
            !RegExp(r'^[a-f0-9]{64}$').hasMatch(remote.sha256) ||
            !remote.createdUtc.isUtc)
          throw const FormatException();
        final reference = _map(envelope['telegram']);
        if (reference['chatId'] != chatId) throw const FormatException();
        if (!legacy) {
          final mediaCaption = _publicationCaption(
            remote,
            reference['association'],
          );
          if (envelope.keys.any(
                (key) => !{
                  'schemaVersion',
                  'kind',
                  'token',
                  'publicationId',
                  'file',
                  'telegram',
                }.contains(key),
              ) ||
              reference.keys.any(
                (key) => !{'chatId', 'association', 'mediaType'}.contains(key),
              ) ||
              envelope['token'] != token ||
              envelope['publicationId'] is! String ||
              !RegExp(
                r'^[A-Za-z0-9_-]{32}$',
              ).hasMatch(envelope['publicationId'] as String) ||
              mediaCaption == null ||
              !{'document', 'video'}.contains(reference['mediaType']) ||
              (caption != _detailsCaption &&
                  caption !=
                      'Studio index v2 $token ${envelope['publicationId']}') ||
              !_matchesCaption(message, caption, const [], 2))
            throw const FormatException();
          v2Tokens.add(token);
          pending.add(
            _PendingV2Index(
              _number(message['id']),
              remote,
              reference['mediaType'] as String,
              mediaCaption,
              _remoteUnique(document.file),
              envelope['publicationId'] as String,
            ),
          );
          continue;
        }
        final mediaMessageId = reference['messageId'];
        final expectedUniqueId = reference['uniqueId'];
        if (caption.substring('Studio index v1 '.length).trim() != token ||
            !_isIndexFilename(document.name, token) ||
            mediaMessageId is! int ||
            expectedUniqueId is! String ||
            expectedUniqueId.isEmpty)
          throw const FormatException();
        Map<String, Object?> actual;
        try {
          actual = await account.request('getMessage', {
            'chat_id': chatId,
            'message_id': mediaMessageId,
          });
        } on TelegramException catch (e) {
          if (e.code == 404 || e.code == 400) continue;
          rethrow;
        }
        var media = _document(actual);
        final mediaCaption = _caption(actual);
        if (actual['chat_id'] != chatId ||
            actual['id'] != mediaMessageId ||
            actual['can_be_saved'] == false ||
            media == null ||
            _number(media.file['size']) != remote.bytes ||
            !mediaCaption.endsWith('Studio file v1 $token ${remote.sha256}'))
          throw const FormatException();
        if (_remoteUnique(media.file) != expectedUniqueId) {
          if (mediaMessageId <= 0 ||
              actual['@type'] != 'message' ||
              actual['sending_state'] != null ||
              actual['can_be_saved'] != true ||
              legacyIdentitySearches.length >= _maximumLegacyIdentitySearches ||
              !legacyIdentitySearches.add(mediaMessageId)) {
            throw const FormatException();
          }
          final refreshed = await _searchLegacyMedia(
            mediaMessageId,
            cancellation,
          );
          final refreshedMedia = refreshed == null
              ? null
              : _document(refreshed);
          if (refreshed == null ||
              refreshedMedia == null ||
              refreshedMedia.file['@type'] != 'file' ||
              _number(refreshedMedia.file['id']) <= 0 ||
              refreshed['can_be_saved'] != true ||
              refreshed['sending_state'] != null ||
              _map(refreshed['content'])['@type'] !=
                  _map(actual['content'])['@type'] ||
              _caption(refreshed) != mediaCaption ||
              _number(refreshedMedia.file['size']) != remote.bytes ||
              _remoteUnique(refreshedMedia.file) != expectedUniqueId) {
            throw const FormatException();
          }
          actual = refreshed;
          media = refreshedMedia;
        }
        add(remote, media.file, (
          indexMessageId: _number(message['id']),
          indexUniqueId: _remoteUnique(document.file),
          mediaMessageId: _number(actual['id']),
          mediaType: _map(actual['content'])['@type'] as String,
          link: null,
          publicationId: null,
          caption: _caption(actual),
        ), previews?.read(actual));
      } on FormatException {
        issues.add(
          const ProviderFailure(
            'A Telegram recording index is invalid and was excluded.',
            invalidListingEntry: true,
          ),
        );
      } on TypeError {
        issues.add(
          const ProviderFailure(
            'A Telegram recording index has invalid field types and was excluded.',
            invalidListingEntry: true,
          ),
        );
      } on ProviderFailure catch (e) {
        if (e.retryable) rethrow;
        issues.add(e);
      }
    }
    _scrubDocuments = scrubDocuments;
    for (final index in pending) {
      cancellation?.throwIfCancelled();
      final link = await _privateDetailsLink(index.messageId);
      final group = linked[(link, index.mediaCaption)];
      if (group == null)
        continue; // JSON-first publication is not complete yet.
      if (group.count != 1) {
        issues.add(
          const ProviderFailure(
            'Conflicting files linked to the same details were excluded.',
          ),
        );
        continue;
      }
      final media = group.first;
      if (media.kind !=
              (index.mediaType == 'video'
                  ? 'messageVideo'
                  : 'messageDocument') ||
          _number(media.file['id']) <= 0 ||
          _remoteUnique(media.file).isEmpty ||
          _number(media.file['size']) != index.remote.bytes) {
        issues.add(
          const ProviderFailure(
            'A linked recording did not match its details and was excluded.',
          ),
        );
        continue;
      }
      add(index.remote, media.file, (
        indexMessageId: index.messageId,
        indexUniqueId: index.uniqueId,
        mediaMessageId: media.messageId,
        mediaType: media.kind,
        link: link,
        publicationId: index.publicationId,
        caption: index.mediaCaption,
      ), media.preview);
    }
    _playbackFiles = files;
    return (
      files: files,
      issues: issues,
      v2Tokens: v2Tokens,
      v2Details: pending.map((index) => index.remote).toList(growable: false),
    );
  }

  @override
  Future<RemoteFile?> metadata(String key) => _guard(() async {
    LocalFolderProvider.validateKey(key);
    return (await _scan()).files[key]?.remote;
  });
  @override
  Stream<RemoteFile> list({String prefix = ''}) {
    LocalFolderProvider.validateKey(prefix, allowEmpty: true);
    late StreamController<RemoteFile> stream;
    final cancellation = CancellationToken();
    stream = StreamController(
      onCancel: cancellation.cancel,
      onListen: () async {
        try {
          final result = await _guard(
            () => _scan(cancellation, _ThumbnailBudget()),
          );
          for (final issue in result.issues) {
            stream.addError(issue);
          }
          for (final file in result.files.values) {
            if (file.remote.key.startsWith(prefix)) stream.add(file.remote);
          }
        } catch (e, trace) {
          stream.addError(e, trace);
        } finally {
          await stream.close();
        }
      },
    );
    return stream.stream;
  }

  @override
  Future<RemoteFile> upload({
    required String sourcePath,
    required String key,
    required CancellationToken cancellation,
    required ProgressCallback onProgress,
    Map<String, Object?> metadata = const {},
  }) => _upload(
    sourcePath: sourcePath,
    key: key,
    cancellation: cancellation,
    onProgress: onProgress,
    metadata: metadata,
    relocated: false,
  );

  @override
  Future<RemoteFile> uploadRelocated({
    required String sourcePath,
    required String key,
    required CancellationToken cancellation,
    required ProgressCallback onProgress,
    Map<String, Object?> metadata = const {},
  }) => _upload(
    sourcePath: sourcePath,
    key: key,
    cancellation: cancellation,
    onProgress: onProgress,
    metadata: metadata,
    relocated: true,
  );

  Future<RemoteFile> _upload({
    required String sourcePath,
    required String key,
    required CancellationToken cancellation,
    required ProgressCallback onProgress,
    Map<String, Object?> metadata = const {},
    required bool relocated,
  }) => _guard(() async {
    LocalFolderProvider.validateKey(key);
    final destination = await account.privateDestination(chatId);
    if (!destination.canPost)
      throw const ProviderFailure(
        'Ask a channel administrator to allow you to post recordings.',
      );
    await _prepareWork();
    final source = File(sourcePath);
    if (FileSystemEntity.typeSync(sourcePath, followLinks: false) !=
        FileSystemEntityType.file)
      throw const ProviderFailure('Choose a completed local file to share.');
    final bytes = await source.length();
    if (bytes == 0)
      throw const ProviderFailure(
        'Telegram cannot send an empty document. Choose a nonempty file.',
      );
    if (bytes > maximumFileBytes)
      throw const ProviderFailure(
        'This file exceeds the Telegram sharing limit. Prepare smaller playable video parts.',
      );
    final digest = await sha256File(source, cancellation: cancellation);
    TelegramVideoPresentation? video;
    if (metadata.containsKey(telegramVideoPresentationKey)) {
      try {
        video = TelegramVideoPresentation.fromJson(
          metadata[telegramVideoPresentationKey],
        );
      } on FormatException {
        throw const ProviderFailure(
          'The local video check is invalid. Choose the file again before sharing.',
        );
      }
      if (video.sourceBytes != bytes || video.sourceSha256 != digest) {
        throw const ProviderFailure(
          'The video changed after it was checked. Choose the file again before sharing.',
        );
      }
    }
    // Received metadata must never manufacture a trusted local presentation
    // hint. Keep these facts only in this device's durable outbox.
    final publicMetadata = Map<String, Object?>.from(metadata)
      ..remove(telegramVideoPresentationKey);
    final token = _token(key, digest);
    final ownership =
        '${account.configuration.sessionDirectory.path}:$chatId:$key';
    if (!_activeKeys.add(ownership))
      throw const ProviderFailure(
        'This file is already being shared.',
        retryable: true,
        retryAfter: Duration(seconds: 2),
      );
    try {
      final scan = await _scan(cancellation);
      // Preserve an acknowledged JSON-first identity before its media exists.
      // Relocated/replaced generic bytes must not create a second publication.
      if (scan.v2Details.any(
        (remote) =>
            remote.key == key &&
            (remote.sha256 != digest ||
                remote.bytes != bytes ||
                _canonicalJson(remote.metadata) !=
                    _canonicalJson(publicMetadata)),
      )) {
        throw const ProviderFailure(
          'This file changed after its details were shared. Original files and publication proof were kept.',
        );
      }
      final plan = await _readPublication(token);
      final segment = metadata['segment'];
      final segmentBound =
          segment is Map &&
          segment['sha256'] == digest &&
          segment['sizeBytes'] == bytes;
      // Only this validated local plan authorizes a moved generic source;
      // matching remote details alone never establish local ownership.
      final previouslyBound = plan != null;
      if (relocated &&
          video == null &&
          !segmentBound &&
          !previouslyBound &&
          !verifiedHighlightBatch(
            path: sourcePath,
            key: key,
            metadata: metadata,
            digest: digest,
            bytes: bytes,
          ) &&
          RecordingFinalManifest.verifiedCopy(
                path: sourcePath,
                key: key,
                metadata: metadata,
                digest: digest,
                bytes: bytes,
              ) ==
              null) {
        throw const ProviderFailure(
          'Choose this moved local file again before sharing. Its original and saved publication evidence were kept.',
        );
      }
      final existing = scan.files[key];
      if (existing != null) {
        if (existing.remote.sha256 != digest || existing.remote.bytes != bytes)
          throw const ProviderFailure(
            'A different file already uses this shared recording identity.',
          );
        if (plan != null && !plan.complete)
          return await _uploadV2(plan, source, cancellation, onProgress);
        onProgress(TransferProgress(bytes, bytes));
        return existing.remote;
      }
      // Resolve ambiguous delivery from actual message history, including a
      // crash after MP4 acknowledgement but before publishing its JSON index.
      Map<String, Object?>? sent;
      await for (final message in _history(cancellation)) {
        if (_caption(message).endsWith('Studio file v1 $token $digest') &&
            message['sending_state'] == null) {
          final media = _document(message);
          if (media != null && _number(media.file['size']) == bytes) {
            sent = message;
            break;
          }
        }
      }
      final hasLegacyJournal =
          [_deliveryJournal(token), _deliveryJournal('$token-index')].any(
            (file) =>
                FileSystemEntity.typeSync(file.path, followLinks: false) !=
                FileSystemEntityType.notFound,
          );
      if (plan != null ||
          (sent == null && !hasLegacyJournal && newPublicationVersion == 2)) {
        if (plan == null && scan.v2Tokens.contains(token))
          throw const ProviderFailure(
            'An incomplete publication already exists on another device. Finish it there; no duplicate was sent.',
            retryable: true,
          );
        // Probe only a new, hash-bound recording on the transfer worker.
        // A durable plan always owns the media type, even after an upgrade.
        final probe = segmentProbe;
        if (plan == null &&
            video == null &&
            probe != null &&
            segmentBound &&
            metadata['recording'] is Map &&
            key.toLowerCase().endsWith('.mp4')) {
          cancellation.throwIfCancelled();
          video = await probe(sourcePath, digest, cancellation);
          cancellation.throwIfCancelled();
          if (video != null &&
              (video.sourceBytes != bytes || video.sourceSha256 != digest)) {
            throw const ProviderFailure(
              'The recording changed during the video check. Original files were kept.',
            );
          }
        }
        final publication =
            plan ??
            await _newPublication(key, bytes, digest, publicMetadata, video);
        if (publication.remote.bytes != bytes ||
            publication.remote.sha256 != digest ||
            publication.data['metadataHash'] != _valueHash(publicMetadata))
          throw const ProviderFailure(
            'The queued publication no longer matches its original metadata. Original files were kept.',
          );
        return await _uploadV2(publication, source, cancellation, onProgress);
      }
      final remote = RemoteFile(
        providerId: id,
        key: key,
        bytes: bytes,
        sha256: digest,
        createdUtc: sent == null
            ? DateTime.now().toUtc()
            : DateTime.fromMillisecondsSinceEpoch(
                _number(sent['date']) * 1000,
                isUtc: true,
              ),
        metadata: Map<String, Object?>.from(
          jsonDecode(jsonEncode(publicMetadata)) as Map,
        ),
      );
      _jsonBounds(remote.toJson());
      if (utf8.encode(jsonEncode(remote.toJson())).length > 250 * 1024)
        throw const ProviderFailure(
          'This recording’s metadata is too large to share.',
        );
      sent ??= await _sendFile(
        source,
        p.basename(key),
        token,
        _humanCaption(key, publicMetadata, token, digest),
        cancellation,
        (done, total) => onProgress(TransferProgress(done, total)),
        expectedSha256: digest,
        video: video,
      );
      cancellation.throwIfCancelled();
      final media = _document(sent);
      if (media == null || _number(media.file['size']) != bytes)
        throw const ProviderFailure(
          'Telegram did not confirm the original file. Refresh and retry.',
          retryable: true,
        );
      final index = File(
        p.join(workDirectory.path, 'StudioIndex${token.substring(0, 32)}.json'),
      );
      final envelope = {
        'schemaVersion': 1,
        'kind': 'studioTelegramFile',
        'file': remote.toJson(),
        'telegram': {
          'chatId': chatId,
          'messageId': sent['id'],
          'uniqueId': _remoteUnique(media.file),
        },
      };
      final content = jsonEncode(envelope);
      if (utf8.encode(content).length > 256 * 1024)
        throw const ProviderFailure(
          'This recording’s metadata is too large to share.',
        );
      final indexType = FileSystemEntity.typeSync(
        index.path,
        followLinks: false,
      );
      if (indexType != FileSystemEntityType.file &&
          indexType != FileSystemEntityType.notFound)
        throw const ProviderFailure(
          'The Telegram working metadata file is invalid.',
        );
      await index.writeAsString(content, flush: true);
      await _sendFile(
        index,
        p.basename(index.path),
        '$token-index',
        'Studio index v1 $token',
        cancellation,
        (_, _) {},
      );
      onProgress(TransferProgress(bytes, bytes));
      return remote;
    } finally {
      _activeKeys.remove(ownership);
    }
  });

  String _humanCaption(
    String key,
    Map<String, Object?> metadata,
    String token,
    String digest,
  ) {
    final recording = metadata['recording'];
    final segment = metadata['segment'];
    final title = recording is Map
        ? '${recording['creatorName'] ?? 'Recording'} — ${recording['sourceName'] ?? 'Gameplay'}'
        : '${metadata['displayName'] ?? p.basename(key)}';
    final details = <String>[
      title
          .replaceAll(RegExp(r'[\x00-\x1f]'), ' ')
          .substring(0, math.min(400, title.length)),
    ];
    if (recording is Map && recording['startUtc'] is String)
      details.add(recording['startUtc'] as String);
    if (segment is Map && segment['sequence'] is int)
      details.add('Part ${(segment['sequence'] as int) + 1}');
    details.add('Studio file v1 $token $digest');
    return details.join('\n');
  }

  File _deliveryJournal(String conversion) => File(
    p.join(
      workDirectory.path,
      'Delivery-${sha256.convert(utf8.encode('$chatId:$conversion'))}.json',
    ),
  );
  Future<void> _saveDelivery(
    String conversion,
    String caption, {
    int? messageId,
    int journalVersion = 1,
    List<Map<String, Object?>> captionEntities = const [],
  }) async {
    final file = _deliveryJournal(conversion);
    final kind = FileSystemEntity.typeSync(file.path, followLinks: false);
    if (kind != FileSystemEntityType.file &&
        kind != FileSystemEntityType.notFound)
      throw const ProviderFailure('The Telegram delivery journal is invalid.');
    final stage = File('${file.path}.${newTransferId()}.partial');
    try {
      await stage.writeAsString(
        jsonEncode({
          'schemaVersion': journalVersion,
          'chatId': chatId,
          'conversion': conversion,
          'captionHash': _deliveryCaptionHash(
            caption,
            captionEntities,
            journalVersion,
          ),
          'messageId': messageId,
        }),
        flush: true,
      );
      await stage.rename(file.path);
    } finally {
      if (await stage.exists()) await stage.delete();
    }
  }

  String _deliveryCaptionHash(
    String caption,
    List<Map<String, Object?>> entities,
    int version,
  ) => version == 1
      ? sha256.convert(utf8.encode(caption)).toString()
      : _valueHash({'text': caption, 'entities': entities});

  Future<Map<String, Object?>?> _previousDelivery(
    String conversion,
    String caption,
    CancellationToken cancellation, {
    int journalVersion = 1,
    List<Map<String, Object?>> captionEntities = const [],
    Future<bool> Function(Map<String, Object?>)? validatePrevious,
  }) async {
    final file = _deliveryJournal(conversion);
    final kind = FileSystemEntity.typeSync(file.path, followLinks: false);
    if (kind == FileSystemEntityType.notFound) return null;
    if (kind != FileSystemEntityType.file || await file.length() > 16384)
      throw const ProviderFailure('The Telegram delivery journal is invalid.');
    final raw = jsonDecode(await file.readAsString());
    if (raw is! Map ||
        raw['schemaVersion'] != journalVersion ||
        raw['chatId'] != chatId ||
        raw['conversion'] != conversion ||
        raw['captionHash'] !=
            _deliveryCaptionHash(caption, captionEntities, journalVersion))
      throw const ProviderFailure(
        'The Telegram delivery journal does not match this file.',
      );
    Future<bool> matches(Map<String, Object?> message) async =>
        message['chat_id'] == chatId &&
        _matchesCaption(message, caption, captionEntities, journalVersion) &&
        (validatePrevious == null || await validatePrevious(message));
    final messageId = raw['messageId'];
    if (messageId is int) {
      try {
        final message = await account.request('getMessage', {
          'chat_id': chatId,
          'message_id': messageId,
        });
        if (await matches(message)) return message;
      } on TelegramException catch (e) {
        if (e.code != 404 && e.code != 400) rethrow;
      }
    }
    Map<String, Object?>? found;
    await for (final message in _history(cancellation)) {
      if (!await matches(message)) continue;
      if (journalVersion == 1) return message;
      if (found != null)
        throw const ProviderFailure(
          'Conflicting Telegram deliveries require review. No duplicate was sent.',
        );
      found = message;
    }
    if (found != null) return found;
    throw const ProviderFailure(
      'A previous Telegram delivery is still unconfirmed. Keep Telegram connected to reconcile it; no duplicate was sent.',
      retryable: true,
      retryAfter: Duration(seconds: 30),
    );
  }

  Future<Map<String, Object?>> _sendFile(
    File source,
    String filename,
    String conversion,
    String caption,
    CancellationToken cancellation,
    void Function(int, int) progress, {
    String? expectedSha256,
    TelegramVideoPresentation? video,
    int journalVersion = 1,
    List<Map<String, Object?>> captionEntities = const [],
    Future<bool> Function(Map<String, Object?>)? validatePrevious,
  }) async {
    final bytes = await source.length();
    final sourceDigest = await sha256File(source, cancellation: cancellation);
    if (expectedSha256 != null && sourceDigest != expectedSha256)
      throw const ProviderFailure(
        'The file changed before upload. Original files were kept.',
      );
    if (video != null &&
        (video.sourceBytes != bytes || video.sourceSha256 != sourceDigest))
      throw const ProviderFailure(
        'The checked video changed before upload. Choose it again.',
      );
    if (journalVersion == 2 && validatePrevious == null)
      throw StateError('Versioned delivery requires identity proof.');
    final previous = await _previousDelivery(
      conversion,
      caption,
      cancellation,
      journalVersion: journalVersion,
      captionEntities: captionEntities,
      validatePrevious: validatePrevious,
    );
    if (previous != null && previous['sending_state'] == null) return previous;
    Future<void> verifyAcknowledged(Map<String, Object?> message) async {
      if (journalVersion == 2 &&
          (!_matchesCaption(message, caption, captionEntities, 2) ||
              !await validatePrevious!(message)))
        throw const ProviderFailure(
          'Telegram returned a different publication acknowledgement. No duplicate was sent.',
          retryable: true,
        );
    }

    final generated = Completer<void>();
    var generatedBytes = 0;
    Object? generationError;
    int? fileId, pendingMessageId;
    final files = <int, Map<String, Object?>>{};
    final acknowledgements = <int, Map<String, Object?>>{};
    final failures = <int, TelegramException>{};
    final generationToken = 'media-workspace-v1:$conversion:$sourceDigest';
    // A completed generated file lets TDLib persist server-confirmed parts.
    // For uncapped attempts, finish local preparation before releasing bytes
    // to TDLib. Capped attempts still expose only their paced local prefix.
    final pacedGeneration = cancellation.requiresByteCheckpoints;
    final generators = <Future<void>>[];
    final activeGenerations = <Object?>{};
    final stoppedGenerations = <Object?>{};
    final finishingGenerations = <Object?>{};
    var stopped = false;
    Future<void> generate(Map<String, Object?> update) async {
      final generationId = update['generation_id'];
      activeGenerations.add(generationId);
      try {
        final target = File(update['destination_path'] as String);
        await _safeCachedPath(target.path, mayNotExist: true);
        final handle = await target.open(mode: FileMode.write);
        var done = 0;
        try {
          await for (final chunk in source.openRead(0, bytes)) {
            if (stopped || stoppedGenerations.contains(generationId))
              throw const TransferCancellation();
            await cancellation.checkpoint(bytes: chunk.length);
            await handle.writeFrom(chunk);
            done += chunk.length;
            generatedBytes = math.max(generatedBytes, done);
            if (pacedGeneration) {
              await handle.flush();
              await account.request('setFileGenerationProgress', {
                'generation_id': update['generation_id'],
                'expected_size': bytes,
                'local_prefix_size': done,
              });
            }
          }
          if (!pacedGeneration) await handle.flush();
        } finally {
          await handle.close();
        }
        if (done != bytes ||
            await sha256File(target, cancellation: cancellation) !=
                sourceDigest)
          throw const ProviderFailure(
            'The file changed while preparing the Telegram upload.',
          );
        cancellation.throwIfCancelled();
        finishingGenerations.add(generationId);
        await account.request('finishFileGeneration', {
          'generation_id': update['generation_id'],
          'error': null,
        });
        if (!generated.isCompleted) generated.complete();
      } catch (e) {
        generationError = e;
        try {
          await account.request('finishFileGeneration', {
            'generation_id': update['generation_id'],
            'error': {
              '@type': 'error',
              'code': 400,
              'message': 'Local file preparation cancelled',
            },
          });
        } catch (_) {
          /* Native cancellation may already have ended it. */
        }
        if (!generated.isCompleted) generated.complete();
      }
    }

    final listener = account.updates.listen((update) {
      if (update['@type'] == 'updateFileGenerationStart' &&
          update['conversion'] == generationToken) {
        final task = generate(update);
        generators.add(task);
      } else if (update['@type'] == 'updateFileGenerationStop' &&
          activeGenerations.contains(update['generation_id'])) {
        stoppedGenerations.add(update['generation_id']);
        if (!generated.isCompleted &&
            !finishingGenerations.contains(update['generation_id']))
          generationError = const ProviderFailure(
            'Telegram interrupted file preparation. Retry to resume it.',
            retryable: true,
          );
      } else if (update['@type'] == 'updateFile') {
        final file = _map(update['file']);
        final currentId = file['id'];
        if (currentId is int && (currentId == fileId || files.length < 32))
          files[currentId] = file;
      } else if (update['@type'] == 'updateMessageSendSucceeded' &&
          update['message'] is Map) {
        final message = _map(update['message']);
        if (message['chat_id'] == chatId && update['old_message_id'] is int)
          acknowledgements[update['old_message_id'] as int] = message;
      } else if (update['@type'] == 'updateMessageSendFailed' &&
          update['message'] is Map &&
          (_map(update['message']))['chat_id'] == chatId &&
          update['old_message_id'] is int) {
        failures[update['old_message_id'] as int] =
            TelegramException.fromResponse(_map(update['error']));
      }
    });
    final deadline = DateTime.now().add(operationTimeout);
    try {
      cancellation.throwIfCancelled();
      Map<String, Object?>? sent = previous;
      if (sent == null) {
        var file = await account.request('preliminaryUploadFile', {
          'file': {
            '@type': 'inputFileGenerated',
            'original_path': p.join(workDirectory.path, filename),
            'conversion': generationToken,
            'expected_size': bytes,
          },
          'file_type': {
            '@type': video == null ? 'fileTypeDocument' : 'fileTypeVideo',
          },
          'priority': 1,
        });
        fileId = _number(file['id']);
        final idle = Stopwatch()..start();
        var nextProbe = const Duration(seconds: 5);
        var highWater = -1;
        var prepared = 0;
        var finishedPreparing = false;
        while (true) {
          cancellation.throwIfCancelled();
          if (DateTime.now().isAfter(deadline))
            throw const TelegramException(
              408,
              'The Telegram upload timed out. Retry to reconcile its delivery.',
            );
          if (generationError != null) throw generationError!;
          file = files[fileId] ?? file;
          final local = _map(file['local']);
          // TDLib may publish a full local file before acknowledging
          // finishFileGeneration. Only a cache hit with no active generator
          // can complete this barrier from the local file alone.
          if (activeGenerations.isEmpty &&
              !generated.isCompleted &&
              local['is_downloading_completed'] == true &&
              local['path'] is String) {
            final cachedPath = await _safeCachedPath(local['path'] as String);
            if (await File(cachedPath).length() != bytes ||
                await sha256File(
                      File(cachedPath),
                      cancellation: cancellation,
                    ) !=
                    sourceDigest)
              throw const ProviderFailure(
                'The cached Telegram upload does not match the original file.',
              );
            // A generation may have started during the asynchronous hash.
            if (activeGenerations.isEmpty && !generated.isCompleted) {
              generated.complete();
            }
            // Uploads continue during the asynchronous cache check. Re-read
            // the latest update before publishing progress or dispatching.
            continue;
          }
          final remote = _map(file['remote']);
          final uploaded = _number(remote['uploaded_size']).clamp(0, bytes);
          if (uploaded > highWater ||
              prepared < generatedBytes ||
              finishedPreparing != generated.isCompleted) {
            prepared = generatedBytes;
            finishedPreparing = generated.isCompleted;
            highWater = uploaded;
            idle.reset();
            nextProbe = const Duration(seconds: 5);
          }
          progress(uploaded, bytes);
          if (generated.isCompleted && uploaded >= bytes) break;
          // TDLib can miss an update while the app changes foreground state.
          // Only retry before dispatch, never resend an unconfirmed message.
          if (!generated.isCompleted &&
              idle.elapsed >= const Duration(seconds: 60)) {
            throw const ProviderFailure(
              'Telegram stopped preparing the upload. Retrying.',
              retryable: true,
            );
          }
          if (generated.isCompleted && idle.elapsed >= nextProbe) {
            final fresh = await account.request('getFile', {'file_id': fileId});
            cancellation.throwIfCancelled();
            if (fresh['@type'] != 'file' || fresh['id'] != fileId) {
              throw _changedNativeFile;
            }
            if (identical(file, files[fileId]) || files[fileId] == null) {
              files[fileId] = fresh;
            }
            if (idle.elapsed >= const Duration(seconds: 60) &&
                _number(_map(files[fileId]!['remote'])['uploaded_size']) <=
                    highWater) {
              throw const ProviderFailure(
                'Telegram upload stalled. Retrying.',
                retryable: true,
              );
            }
            nextProbe = idle.elapsed + const Duration(seconds: 15);
            continue;
          }
          await Future.any([
            Future<void>.delayed(const Duration(milliseconds: 50)),
            cancellation.whenCancelled,
          ]);
        }
        await _saveDelivery(
          conversion,
          caption,
          journalVersion: journalVersion,
          captionEntities: captionEntities,
        );
        try {
          sent = await account.request('sendMessage', {
            'chat_id': chatId,
            'topic_id': null,
            'reply_to': null,
            'reply_markup': null,
            'options': {
              '@type': 'messageSendOptions',
              'disable_notification': true,
              'from_background': false,
              'protect_content': false,
              'allow_paid_broadcast': false,
              'paid_message_star_count': 0,
              'only_preview': false,
            },
            'input_message_content': video == null
                ? {
                    '@type': 'inputMessageDocument',
                    'document': {
                      '@type': 'inputDocument',
                      'document': {'@type': 'inputFileId', 'id': fileId},
                      'thumbnail': null,
                      'disable_content_type_detection': true,
                    },
                    'caption': {
                      '@type': 'formattedText',
                      'text': caption,
                      'entities': captionEntities,
                    },
                  }
                : {
                    '@type': 'inputMessageVideo',
                    'video': {
                      '@type': 'inputVideo',
                      'video': {'@type': 'inputFileId', 'id': fileId},
                      'thumbnail': null,
                      'cover': null,
                      'start_timestamp': 0,
                      'added_sticker_file_ids': <int>[],
                      'duration': video.durationSeconds,
                      'width': video.width,
                      'height': video.height,
                      'supports_streaming': video.supportsStreaming,
                    },
                    'caption': {
                      '@type': 'formattedText',
                      'text': caption,
                      'entities': captionEntities,
                    },
                    'show_caption_above_media': false,
                    'self_destruct_type': null,
                    'has_spoiler': false,
                  },
          });
        } on TelegramException catch (e) {
          // A returned TDLib error confirms that this dispatch did not create a
          // pending message. Timeouts remain ambiguous and preserve the journal.
          if (e.code != 408) await _deliveryJournal(conversion).delete();
          rethrow;
        }
      } else if (sent['sending_state'] is Map &&
          (sent['sending_state'] as Map)['@type'] ==
              'messageSendingStateFailed') {
        final state = _map(sent['sending_state']);
        if (state['can_retry'] != true)
          throw TelegramException.fromResponse(_map(state['error']));
        final resent = await account.request('resendMessages', {
          'chat_id': chatId,
          'message_ids': [sent['id']],
          'quote': null,
          'paid_message_star_count': 0,
        });
        final messages = resent['messages'];
        if (messages is! List || messages.isEmpty || messages.first is! Map)
          throw const ProviderFailure(
            'Telegram did not confirm the retried message.',
            retryable: true,
          );
        sent = _map(messages.first);
      }
      pendingMessageId = _number(sent['id']);
      await _saveDelivery(
        conversion,
        caption,
        messageId: pendingMessageId,
        journalVersion: journalVersion,
        captionEntities: captionEntities,
      );
      if (sent['sending_state'] == null) {
        await verifyAcknowledged(sent);
        progress(bytes, bytes);
        return sent;
      }
      while (true) {
        final acknowledged = acknowledgements[pendingMessageId];
        if (acknowledged != null) {
          await verifyAcknowledged(acknowledged);
          await _saveDelivery(
            conversion,
            caption,
            messageId: _number(acknowledged['id']),
            journalVersion: journalVersion,
            captionEntities: captionEntities,
          );
          progress(bytes, bytes);
          return acknowledged;
        }
        final error = failures[pendingMessageId];
        if (error != null) throw error;
        if (fileId != null && files[fileId] != null) {
          final remote = _map(files[fileId]!['remote']);
          progress(_number(remote['uploaded_size']).clamp(0, bytes), bytes);
        }
        cancellation.throwIfCancelled();
        if (DateTime.now().isAfter(deadline))
          throw const TelegramException(
            408,
            'Telegram delivery is unconfirmed. Retry to reconcile it before sending another copy.',
          );
        await Future.any([
          Future<void>.delayed(const Duration(milliseconds: 50)),
          cancellation.whenCancelled,
        ]);
      }
    } finally {
      stopped = true;
      if (fileId != null) {
        try {
          await account.request('cancelPreliminaryUploadFile', {
            'file_id': fileId,
          });
        } catch (_) {
          /* A sent file no longer has a preliminary upload. */
        }
      }
      // Never delete delivered channel content to implement cancellation.
      // A pending send may finish; the deterministic token reconciles retries.
      await listener.cancel();
      await Future.wait(generators);
    }
  }

  Future<String> _safeCachedPath(
    String path, {
    bool mayNotExist = false,
  }) async {
    try {
      if (!mayNotExist) {
        return await checkedTelegramReadPath(
          account.configuration.filesDirectory,
          path,
        );
      }
      await validateTelegramCachePath(
        account.configuration.filesDirectory,
        path,
        mayNotExist: mayNotExist,
      );
      return path;
    } on TelegramCachePathException {
      throw const ProviderFailure(
        'Telegram returned an unsafe local cache file.',
      );
    }
  }

  Map<String, _Reference>? _playbackFiles;
  Future<void>? _playbackScan;

  /// Reads one exact player range from TDLib's cache or fetches just that
  /// range. Partial reads are never promoted to verified, saved recordings.
  Future<Uint8List> playbackRange(
    RemoteFile remote,
    int offset,
    int length,
    CancellationToken cancellation,
  ) => _guard(() async {
    cancellation.throwIfCancelled();
    if (remote.providerId != id ||
        remote.bytes > maximumFileBytes ||
        offset < 0 ||
        length <= 0 ||
        length > 1024 * 1024 ||
        offset > remote.bytes - length) {
      throw const ProviderFailure('Invalid Telegram playback range.');
    }
    if (!account.ready)
      throw const ProviderFailure(
        'Reconnect Telegram to play this recording.',
        requiresAuthentication: true,
      );
    if (_playbackFiles?[remote.key] == null) {
      await (_playbackScan ??= _scan()
          .then<void>((_) {})
          .whenComplete(() => _playbackScan = null));
      cancellation.throwIfCancelled();
    }
    final reference = _playbackFiles?[remote.key];
    if (reference == null ||
        reference.remote.sha256 != remote.sha256 ||
        reference.remote.bytes != remote.bytes)
      throw _changedNativeFile;
    return _nativeRange(
      reference.file,
      remote.bytes,
      offset,
      length,
      cancellation,
      priority: 24,
    );
  });

  Future<Uint8List> _nativeRange(
    Map<String, Object?> nativeFile,
    int fileBytes,
    int offset,
    int length,
    CancellationToken cancellation, {
    required int priority,
  }) async {
    final fileId = _number(nativeFile['id']);
    final unique = _remoteUnique(nativeFile);
    if (fileId <= 0 || unique.isEmpty) throw _changedNativeFile;
    final key = _nativeKey(nativeFile);
    const unavailable = ProviderFailure(
      'This part is still loading. Try again shortly.',
      retryable: true,
    );
    Map<String, Object?> checkedLocal(Map<String, Object?> file) {
      if (file['@type'] != 'file' ||
          file['id'] != fileId ||
          file['size'] != fileBytes ||
          _remoteUnique(file) != unique) {
        throw _changedNativeFile;
      }
      return _map(file['local']);
    }

    bool covers(Map<String, Object?> local) {
      if (local['is_downloading_completed'] == true) return true;
      // downloaded_size includes discontiguous data after a seek.
      final start = local['download_offset'];
      final prefix = local['downloaded_prefix_size'];
      return start is int &&
          prefix is int &&
          start >= 0 &&
          start <= offset &&
          prefix <= fileBytes - start &&
          prefix >= offset - start + length;
    }

    // After a seek or restart, TDLib reports only its latest download window
    // in localFile. Earlier contiguous ranges can still be present on disk.
    Future<bool> buffered(Map<String, Object?> local) async {
      if (covers(local)) return true;
      final path = local['path'];
      if (path is! String || path.isEmpty) return false;
      final reply = await account.request('getFileDownloadedPrefixSize', {
        'file_id': fileId,
        'offset': offset,
      });
      cancellation.throwIfCancelled();
      final available = reply['size'];
      return reply['@type'] == 'fileDownloadedPrefixSize' &&
          available is int &&
          available >= length &&
          available <= fileBytes - offset;
    }

    Future<Uint8List> read({required bool cacheOnly}) async {
      var local = checkedLocal(
        await account.request('getFile', {'file_id': fileId}),
      );
      cancellation.throwIfCancelled();
      if (!await buffered(local)) {
        if (cacheOnly || local['is_downloading_active'] == true)
          throw unavailable;
        var finished = false;
        try {
          final reply = await _cancelWhileWaiting(
            account.request('downloadFile', {
              'file_id': fileId,
              'priority': priority,
              'offset': offset,
              'limit': length,
              'synchronous': true,
            }, const Duration(seconds: 12)),
            cancellation,
          );
          finished = true;
          local = checkedLocal(reply);
          if (!await buffered(local)) throw unavailable;
        } finally {
          if (!finished) {
            try {
              await account.request('cancelDownloadFile', {
                'file_id': fileId,
                'only_if_pending': false,
              }, const Duration(seconds: 2));
            } on TelegramException {
              // The request may already have completed.
            }
          }
        }
      }
      final path = local['path'];
      if (path is! String || path.isEmpty) throw unavailable;
      final currentPath = await _safeCachedPath(path);
      cancellation.throwIfCancelled();
      final handle = await File(currentPath).open();
      try {
        final size = await handle.length();
        if (size < offset + length ||
            size > fileBytes ||
            (local['is_downloading_completed'] == true && size != fileBytes)) {
          throw unavailable;
        }
        await handle.setPosition(offset);
        final result = await handle.read(length);
        cancellation.throwIfCancelled();
        if (result.length != length) throw unavailable;
        return result;
      } finally {
        await handle.close();
      }
    }

    // A second downloadFile would redirect a concurrent Save to this offset.
    if (_savingFiles.contains(key)) return read(cacheOnly: true);
    return _withNativeDownload(key, cancellation, () => read(cacheOnly: false));
  }

  Future<File> _downloadCached(
    Map<String, Object?> initial,
    CancellationToken cancellation,
    void Function(int, int) progress, {
    int maximumBytes = maximumFileBytes,
    bool allowBindingRefresh = false,
  }) {
    final key = _nativeKey(initial);
    return _withNativeDownload(key, cancellation, () async {
      _savingFiles.add(key);
      try {
        return await _downloadCachedOwned(
          initial,
          cancellation,
          progress,
          maximumBytes: maximumBytes,
          allowBindingRefresh: allowBindingRefresh,
        );
      } finally {
        _savingFiles.remove(key);
      }
    });
  }

  static final Set<String> _savingFiles = {};
  String _nativeKey(Map<String, Object?> file) =>
      '${account.configuration.sessionDirectory.path}:${_number(file['id'])}';

  Future<T> _withNativeDownload<T>(
    String key,
    CancellationToken cancellation,
    Future<T> Function() run,
  ) {
    final previous = _nativeDownloads[key] ?? Future<void>.value();
    var entered = false;
    final operation = previous.then((_) {
      cancellation.throwIfCancelled();
      entered = true;
      return run();
    });
    late final Future<void> tail;
    tail = operation.then<void>((_) {}, onError: (Object _, StackTrace __) {});
    _nativeDownloads[key] = tail;
    unawaited(
      tail.then((_) {
        if (identical(_nativeDownloads[key], tail))
          _nativeDownloads.remove(key);
      }),
    );
    // Once entered, the owner runs its own cancellation and cleanup.
    return _cancelWhileWaiting(
      operation,
      cancellation,
      canCancel: () => !entered,
    );
  }

  // A player may share its token across many reads. Remove the listener on
  // completion so a long-running session doesn't retain each byte buffer.
  Future<T> _cancelWhileWaiting<T>(
    Future<T> operation,
    CancellationToken cancellation, {
    bool Function()? canCancel,
  }) async {
    final cancelled = Completer<T>();
    final listener = cancellation.whenCancelled.asStream().listen((_) {
      if (canCancel?.call() ?? true) {
        cancelled.completeError(const TransferCancellation());
      }
    });
    try {
      return await Future.any([operation, cancelled.future]);
    } finally {
      await listener.cancel();
    }
  }

  Future<File> _downloadCachedOwned(
    Map<String, Object?> initial,
    CancellationToken cancellation,
    void Function(int, int) progress, {
    int maximumBytes = maximumFileBytes,
    bool allowBindingRefresh = false,
  }) async {
    final fileId = _number(initial['id']), bytes = _number(initial['size']);
    if (fileId <= 0 || bytes < 0 || bytes > maximumBytes)
      throw const ProviderFailure(
        'This Telegram file exceeds the supported size.',
      );
    Map<String, Object?> file = initial;
    final expectedUnique = _remoteUnique(initial);
    bool sameIdentity(Map<String, Object?> snapshot) =>
        snapshot['@type'] == 'file' &&
        _number(snapshot['id']) == fileId &&
        _number(snapshot['size']) == bytes &&
        (expectedUnique.isEmpty || _remoteUnique(snapshot) == expectedUnique);
    // Keep metadata reads bounded even when the file transfer is unrestricted.
    final paced =
        maximumBytes <= 256 * 1024 || cancellation.requiresByteCheckpoints;
    var updateVersion = 0;
    var invalidCompletion = false;
    Completer<void>? downloadChanged;
    Timer? deadlineAlarm;
    var deadlineExpired = false;
    void wakeDownload() {
      final waiting = downloadChanged;
      if (waiting != null && !waiting.isCompleted) waiting.complete();
    }

    final listener = account.updates.listen((update) {
      if (update['@type'] == 'updateFile' &&
          update['file'] is Map &&
          (update['file'] as Map)['id'] == fileId) {
        final next = _map(update['file']);
        if (!sameIdentity(next)) {
          // A partial update with incomplete identity cannot advance progress
          // or change the binding. A mismatched completion cannot publish.
          if (_map(next['local'])['is_downloading_completed'] == true) {
            invalidCompletion = true;
            wakeDownload();
          }
          return;
        }
        final old = file;
        file = next;
        updateVersion++;
        if (!paced) {
          final before = _map(old['local']);
          final after = _map(next['local']);
          if (after['downloaded_size'] != before['downloaded_size'] ||
              after['is_downloading_completed'] !=
                  before['is_downloading_completed'] ||
              after['is_downloading_active'] !=
                  before['is_downloading_active']) {
            wakeDownload();
          }
        }
      }
    });
    final timeout =
        maximumBytes <= 256 * 1024 &&
            operationTimeout > const Duration(seconds: 30)
        ? const Duration(seconds: 30)
        : operationTimeout;
    final clock = Stopwatch()..start();
    void acceptResponse(Map<String, Object?> response, int requestedVersion) {
      if (invalidCompletion) throw _changedNativeFile;
      final responseId = _number(response['id']);
      final responseSize = _number(response['size']);
      final responseUnique = _remoteUnique(response);
      if (response['@type'] != 'file' ||
          (expectedUnique.isNotEmpty && responseUnique != expectedUnique)) {
        throw _inconsistentNativeFile;
      }
      if (responseId != fileId || responseSize != bytes) {
        // A native file ID is local to this TDLib account. A reply alone never
        // authorizes adopting a new ID or an unknown size as the selected file.
        if (allowBindingRefresh &&
            responseId > 0 &&
            expectedUnique.isNotEmpty &&
            responseUnique == expectedUnique &&
            (responseSize == bytes || response['size'] == 0)) {
          throw _DownloadBindingNeedsRefresh(responseId);
        }
        throw _inconsistentNativeFile;
      }
      // Native updates in the same receive batch can be newer than the awaited
      // request snapshot. Never overwrite their completed/range state with an
      // older response. A completed response is itself definitive local state.
      if (updateVersion == requestedVersion ||
          _map(response['local'])['is_downloading_completed'] == true)
        file = response;
    }

    try {
      final refreshVersion = updateVersion;
      final refreshed = await account.request('getFile', {'file_id': fileId});
      acceptResponse(refreshed, refreshVersion);
      cancellation.throwIfCancelled();
      final before = _map(file['local']);
      if (before['is_downloading_completed'] != true) {
        // For a capped transfer, release bounded ranges as the queue budget
        // permits. Otherwise let TDLib request all missing parts, including
        // any gaps in its existing cache, without an artificial range limit.
        var offset = paced && _number(before['download_offset']) == 0
            ? _number(before['downloaded_prefix_size']).clamp(0, bytes)
            : 0;
        if (!paced) {
          deadlineAlarm = Timer(timeout - clock.elapsed, () {
            deadlineExpired = true;
            wakeDownload();
          });
          unawaited(cancellation.whenCancelled.then((_) => wakeDownload()));
        }
        int? lastReported;
        while (offset < bytes || bytes == 0) {
          cancellation.throwIfCancelled();
          final chunk = paced ? math.min(256 * 1024, bytes - offset) : 0;
          if (paced) await cancellation.checkpoint(bytes: chunk);
          final requestedVersion = updateVersion;
          final requested = await account.request('downloadFile', {
            'file_id': fileId,
            'priority': 1,
            'offset': offset,
            'limit': chunk,
            'synchronous': false,
          });
          acceptResponse(requested, requestedVersion);
          while (true) {
            if (!paced) downloadChanged = Completer<void>();
            cancellation.throwIfCancelled();
            if (invalidCompletion) throw _changedNativeFile;
            if (deadlineExpired || clock.elapsed >= timeout)
              throw const TelegramException(
                408,
                'The Telegram download timed out. It can resume when you retry.',
              );
            final local = _map(file['local']);
            final downloaded = _number(
              local['downloaded_size'],
            ).clamp(0, bytes);
            if (paced || downloaded != lastReported) {
              progress(downloaded, bytes);
              lastReported = downloaded;
            }
            if (local['is_downloading_completed'] == true) {
              offset = bytes;
              break;
            }
            final prefix = _number(local['downloaded_prefix_size']);
            if (_number(local['download_offset']) == offset &&
                prefix >= chunk &&
                chunk > 0) {
              offset += chunk;
              break;
            }
            if (local['is_downloading_active'] == false) {
              if (!paced) {
                // An update from a just-cancelled previous attempt can race the
                // new request's response. Confirm inactivity before retrying.
                final version = updateVersion;
                final confirmed = await account.request('getFile', {
                  'file_id': fileId,
                });
                acceptResponse(confirmed, version);
                cancellation.throwIfCancelled();
                final current = _map(file['local']);
                if (current['is_downloading_active'] == true ||
                    current['is_downloading_completed'] == true) {
                  continue;
                }
              }
              throw const ProviderFailure(
                'Telegram paused this download. It can resume when you retry.',
                retryable: true,
              );
            }
            if (paced) {
              await Future.any([
                Future<void>.delayed(const Duration(milliseconds: 50)),
                cancellation.whenCancelled,
              ]);
            } else {
              await downloadChanged!.future;
            }
          }
          if (!paced || offset >= bytes) break;
        }
      }
      if (invalidCompletion || !sameIdentity(file)) throw _changedNativeFile;
      final local = _map(file['local']);
      if (local['is_downloading_completed'] != true || local['path'] is! String)
        throw const ProviderFailure(
          'Telegram did not confirm the downloaded file.',
        );
      final path = await _safeCachedPath(local['path'] as String);
      final result = File(path);
      if (await result.length() != bytes)
        throw const ProviderFailure(
          'The Telegram download is incomplete. Retry it.',
        );
      if (invalidCompletion) throw _changedNativeFile;
      progress(bytes, bytes);
      return result;
    } finally {
      deadlineAlarm?.cancel();
      downloadChanged = null;
      await listener.cancel();
      try {
        await account.request('cancelDownloadFile', {
          'file_id': fileId,
          'only_if_pending': false,
        });
      } catch (_) {
        /* Completed/missing file requests require no further cancellation. */
      }
    }
  }

  Future<File> _downloadSelected(
    _Reference reference,
    CancellationToken cancellation,
    ProgressCallback onProgress,
  ) async {
    void progress(int done, int total) =>
        onProgress(TransferProgress(done, total));
    try {
      return await _downloadCached(
        reference.file,
        cancellation,
        progress,
        allowBindingRefresh: true,
      );
    } on _DownloadBindingNeedsRefresh catch (change) {
      cancellation.throwIfCancelled();
      // Rebuild the selected entry through the same authenticated destination,
      // details-link, conflict and envelope checks before using any new ID.
      final refreshed = (await _scan(cancellation)).files[reference.remote.key];
      final unique = _remoteUnique(reference.file);
      final association = reference.association;
      if (refreshed == null ||
          unique.isEmpty ||
          _remoteUnique(refreshed.file) != unique ||
          _number(refreshed.file['id']) != change.fileId ||
          association.indexMessageId <= 0 ||
          association.mediaMessageId <= 0 ||
          association.indexUniqueId.isEmpty ||
          refreshed.association != association ||
          _canonicalJson(refreshed.remote.toJson()) !=
              _canonicalJson(reference.remote.toJson())) {
        throw _inconsistentNativeFile;
      }
      return _downloadCached(refreshed.file, cancellation, progress);
    }
  }

  @override
  Future<RemoteFile> download({
    required String key,
    required String destinationPath,
    required CancellationToken cancellation,
    required ProgressCallback onProgress,
  }) => _guard(() async {
    LocalFolderProvider.validateKey(key);
    final reference = (await _scan(cancellation)).files[key];
    if (reference == null)
      throw const ProviderFailure(
        'This recording was removed or is no longer accessible in Telegram.',
      );
    final target = await checkedTelegramDownloadTarget(
      destinationPath,
      isIOS: Platform.isIOS,
    );
    await target.parent.create(recursive: true);
    final canonicalParent = await target.parent.resolveSymbolicLinks();
    final ownership = p.join(canonicalParent, p.basename(target.path));
    if (!_downloadOwners.add(ownership))
      throw const ProviderFailure(
        'This download destination is already in use.',
        retryable: true,
        retryAfter: Duration(seconds: 2),
      );
    RandomAccessFile? owner;
    try {
      final marker = File(
        p.join(
          canonicalParent,
          '.media-workspace-telegram-${sha256.convert(utf8.encode(p.basename(target.path)))}.lock',
        ),
      );
      final markerType = FileSystemEntity.typeSync(
        marker.path,
        followLinks: false,
      );
      if (markerType != FileSystemEntityType.file &&
          markerType != FileSystemEntityType.notFound)
        throw const ProviderFailure('The download ownership file is invalid.');
      owner = await marker.open(mode: FileMode.append);
      try {
        await owner.lock(FileLock.exclusive);
      } on FileSystemException {
        throw const ProviderFailure(
          'This download destination is open in another application instance.',
          retryable: true,
          retryAfter: Duration(seconds: 2),
        );
      }
      if (await target.exists()) {
        if (await target.length() == reference.remote.bytes &&
            await sha256File(target, cancellation: cancellation) ==
                reference.remote.sha256) {
          onProgress(
            TransferProgress(reference.remote.bytes, reference.remote.bytes),
          );
          return reference.remote;
        }
        throw const ProviderFailure(
          'Another local file already uses this destination. It was kept.',
        );
      }
      final cached = await _downloadSelected(
        reference,
        cancellation,
        onProgress,
      );
      if (await sha256File(cached, cancellation: cancellation) !=
          reference.remote.sha256)
        throw const ProviderFailure(
          'The downloaded recording failed its integrity check. The original was kept.',
        );
      await target.parent.create(recursive: true);
      final staged = File('${target.path}.telegram-${newTransferId()}.partial');
      try {
        await cached.copy(staged.path);
        cancellation.throwIfCancelled();
        if (await sha256File(staged, cancellation: cancellation) !=
            reference.remote.sha256)
          throw const ProviderFailure(
            'The local download copy failed its integrity check.',
          );
        if (await target.exists())
          throw const ProviderFailure(
            'The local destination changed during download. Its file was kept.',
          );
        await staged.rename(target.path);
      } finally {
        if (await staged.exists()) await staged.delete();
      }
      return reference.remote;
    } finally {
      await owner?.close();
      _downloadOwners.remove(ownership);
    }
  });
}

bool _isIndexFilename(String name, String token) {
  if (name == 'StudioIndex${token.substring(0, 32)}.json') return true;
  // Older long filenames may be shortened and their separators normalized by
  // native/client file handling. These exact aliases only classify a candidate;
  // its full caption token, envelope and media reference remain mandatory.
  for (final prefix in ['Recording Index-', 'Recording_Index_']) {
    for (final length in [64, 48, 47]) {
      if (name == '$prefix${token.substring(0, length)}.json') return true;
    }
  }
  return false;
}

const _inconsistentNativeFile = ProviderFailure(
  'Telegram returned an inconsistent shared file. Refresh the library.',
);
const _changedNativeFile = ProviderFailure(
  'Telegram changed the referenced file identity. Refresh the library.',
);

final class _DownloadBindingNeedsRefresh implements Exception {
  const _DownloadBindingNeedsRefresh(this.fileId);
  final int fileId;
}

typedef _MediaAssociation = ({
  int indexMessageId,
  String indexUniqueId,
  int mediaMessageId,
  String mediaType,
  String? link,
  String? publicationId,
  String caption,
});

final class _Reference {
  const _Reference(this.remote, this.file, this.association);
  final RemoteFile remote;
  final Map<String, Object?> file;
  final _MediaAssociation association;
}

({String name, Map<String, Object?> file})? _document(
  Map<String, Object?> message,
) {
  final content = message['content'];
  if (content is! Map) return null;
  final object = switch (content['@type']) {
    'messageDocument' => content['document'],
    'messageVideo' => content['video'],
    _ => null,
  };
  if (object is! Map) return null;
  final file = object['document'] ?? object['video'];
  if (file is! Map || object['file_name'] is! String) return null;
  return (
    name: object['file_name'] as String,
    file: Map<String, Object?>.from(file),
  );
}

String _caption(Map<String, Object?> message) {
  final content = message['content'];
  if (content is Map &&
      content['caption'] is Map &&
      (content['caption'] as Map)['text'] is String)
    return (content['caption'] as Map)['text'] as String;
  return '';
}

String _remoteUnique(Map<String, Object?> file) =>
    _map(file['remote'])['unique_id'] as String? ?? '';
int _number(Object? value) {
  if (value is int) return value;
  if (value is String) return int.tryParse(value) ?? 0;
  return 0;
}

Map<String, Object?> _map(Object? value) =>
    value is Map ? Map<String, Object?>.from(value) : const {};
void _jsonBounds(Object? value) {
  final stack = <({Object? value, int depth})>[(value: value, depth: 0)];
  var count = 0;
  while (stack.isNotEmpty) {
    final current = stack.removeLast();
    if (++count > 50000 || current.depth > 32)
      throw const FormatException('Metadata exceeds supported bounds.');
    if (current.value case final num number when !number.isFinite) {
      throw const FormatException('Invalid metadata number.');
    }
    if (current.value is Map) {
      for (final entry in (current.value as Map).entries) {
        if (entry.key is! String) throw const FormatException();
        stack.add((value: entry.value, depth: current.depth + 1));
      }
    } else if (current.value is List) {
      for (final item in current.value as List) {
        stack.add((value: item, depth: current.depth + 1));
      }
    }
  }
}
