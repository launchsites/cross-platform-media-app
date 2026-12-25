part of 'provider.dart';

const _scrubCaption = 'Playback previews';
const _maxScrubBytes = 128 * 1024 * 1024;
final _scrubName = RegExp(
  r'^StudioPreview-([a-f0-9]{64})-([a-f0-9]{64})\.bin$',
);
// Telegram can drop the archive hash while retaining the full video hash.
// These aliases support only ranges verified by ScrubArchive, never a raw pack.
final _shortScrubName = RegExp(r'^StudioPreview_([a-f0-9]{64})\.bin$');
typedef _ScrubDocument = ({String? digest, Map<String, Object?> file});

// History is newest first. Keep only the reference, never the pack contents.
void _indexScrubDocument(
  Map<String, _ScrubDocument> index,
  Map<String, Object?> message,
) {
  if (message['sending_state'] != null ||
      message['can_be_saved'] == false ||
      _number(message['id']) <= 0 ||
      message['content'] is! Map ||
      (message['content'] as Map)['@type'] != 'messageDocument')
    return;
  final doc = _document(message);
  if (doc == null) return;
  final full = _scrubName.firstMatch(doc.name);
  final match = full ?? _shortScrubName.firstMatch(doc.name);
  final size = _number(doc.file['size']);
  if (match == null ||
      size <= 0 ||
      size > _maxScrubBytes ||
      _number(doc.file['id']) <= 0)
    return;
  final remote = doc.file['remote'];
  if (remote is! Map ||
      remote['unique_id'] is! String ||
      (remote['unique_id'] as String).isEmpty)
    return;
  index.putIfAbsent(
    match[1]!,
    () => (digest: full?[2], file: _minimalFile(doc.file)),
  );
}

/// Optional low-resolution frames. These are deliberately independent of the
/// library index, recording delivery journal and original footage.
extension TelegramScrubPacks on TelegramStorageProvider {
  Future<Map<String, _ScrubDocument>> _scrubIndex(
    String mediaSha,
    CancellationToken cancel,
  ) async {
    cancel.throwIfCancelled();
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(mediaSha))
      throw ArgumentError('Invalid media digest.');
    await checkAvailable();
    cancel.throwIfCancelled();
    final known = _scrubDocuments;
    if (known != null) return known;
    final index = <String, _ScrubDocument>{};
    await for (final message in _history(cancel)) {
      if (_caption(message) == _scrubCaption)
        _indexScrubDocument(index, message);
    }
    return _scrubDocuments ??= index;
  }

  /// Read a bounded portion of the archive keyed by the first video part.
  /// Callers must validate the selected pack's digest before decoding it.
  Future<Uint8List?> fetchScrubRange(
    String mediaSha,
    int offset,
    int length,
    CancellationToken cancel,
  ) => _guard(() async {
    cancel.throwIfCancelled();
    if (offset < 0 ||
        length <= 0 ||
        length > 4 * 1024 * 1024 ||
        offset > _maxScrubBytes - length)
      return null;
    final ref = (await _scrubIndex(mediaSha, cancel))[mediaSha];
    if (ref == null) return null;
    final bytes = _number(ref.file['size']);
    if (offset > bytes - length) return null;
    final result = BytesBuilder(copy: false);
    while (result.length < length) {
      cancel.throwIfCancelled();
      final amount = math.min(length - result.length, 1024 * 1024);
      result.add(
        await _nativeRange(
          ref.file,
          bytes,
          offset + result.length,
          amount,
          cancel,
          priority: 1,
        ),
      );
    }
    return result.takeBytes();
  });

  Future<File?> fetchScrubPack(String mediaSha, CancellationToken cancel) =>
      _guard(() async {
        final ref = (await _scrubIndex(mediaSha, cancel))[mediaSha];
        if (ref == null || ref.digest == null) return null;
        final file = await _downloadCached(
          ref.file,
          cancel,
          (_, _) {},
          maximumBytes: _maxScrubBytes,
        );
        if (await file.length() != ref.file['size'] ||
            await sha256File(file, cancellation: cancel) != ref.digest)
          return null;
        return file;
      });

  Future<void> sendScrubPack(
    String mediaSha,
    File pack,
    CancellationToken cancel,
  ) => _guard(() async {
    final ownership = 'scrub:$chatId:$mediaSha';
    if (!TelegramStorageProvider._activeKeys.add(ownership)) {
      throw const ProviderFailure(
        'Playback previews are already uploading.',
        retryable: true,
      );
    }
    try {
      final index = await _scrubIndex(mediaSha, cancel);
      if (index.containsKey(mediaSha)) return;
      if (await FileSystemEntity.type(pack.path, followLinks: false) !=
          FileSystemEntityType.file) {
        throw const ProviderFailure('Invalid preview file.');
      }
      final size = await pack.length();
      if (size <= 0 || size > _maxScrubBytes)
        throw const ProviderFailure('Invalid preview size.');
      final digest = await sha256File(pack, cancellation: cancel);
      final name = 'StudioPreview-$mediaSha-$digest.bin';
      final sent = await _sendFile(
        pack,
        name,
        'scrub-$mediaSha',
        _scrubCaption,
        cancel,
        (_, _) {},
        expectedSha256: digest,
        journalVersion: 2,
        validatePrevious: (message) async {
          final document = _document(message);
          if (message['chat_id'] != chatId ||
              document == null ||
              document.file['size'] != size)
            return false;
          if (document.name == name) return true;
          if (document.name != 'StudioPreview_$mediaSha.bin') return false;
          // A shortened acknowledgement no longer proves the archive identity.
          final received = await _downloadCached(
            document.file,
            cancel,
            (_, _) {},
            maximumBytes: _maxScrubBytes,
          );
          return await received.length() == size &&
              await sha256File(received, cancellation: cancel) == digest;
        },
      );
      _indexScrubDocument(index, sent);
      if (_scrubDocuments != index) _indexScrubDocument(_scrubDocuments!, sent);
      if (!index.containsKey(mediaSha))
        throw const ProviderFailure('Preview delivery could not be confirmed.');
    } finally {
      TelegramStorageProvider._activeKeys.remove(ownership);
    }
  });
}
