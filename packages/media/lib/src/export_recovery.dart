import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'package:crypto/crypto.dart' as crypto;
import 'package:path/path.dart' as p;
import 'models.dart';

const _owner = 'studio-media-export';
const _marker = '.studio-export-owner.json';
final _active = <String>{};

final class ExportRecoveryInfo {
  const ExportRecoveryInfo({
    required this.exportId,
    required this.destinationDirectory,
    required this.recordingIds,
    required this.completedRecordings,
    required this.totalRecordings,
    required this.updatedUtc,
    required this.published,
    this.issue,
  });
  final String exportId, destinationDirectory;
  final List<String> recordingIds;
  final int completedRecordings, totalRecordings;
  final DateTime updatedUtc;
  final bool published;
  final String? issue;
}

final class ExportRecoveryReport {
  const ExportRecoveryReport({
    required this.pending,
    required this.published,
    required this.cleanedExportIds,
    required this.issues,
  });
  final List<ExportRecoveryInfo> pending, published;
  final List<String> cleanedExportIds, issues;
}

/// Registry lives in app-private Application Support, not the shared media
/// destination. Only registered staging directories with matching nonces can be
/// resumed or cleaned; completed user export directories are never deleted.
final class ExportRecoveryManager {
  ExportRecoveryManager(this.directory);
  final Directory directory;
  Future<void> _initialize() async {
    if (await FileSystemEntity.type(directory.path, followLinks: false) ==
        FileSystemEntityType.link) {
      throw const MediaException(
        'The export recovery folder must not be a symbolic link.',
      );
    }
    await directory.create(recursive: true);
  }

  File _record(String id) {
    if (!RegExp(r'^[A-Za-z0-9_-]{1,80}$').hasMatch(id))
      throw const MediaException('The export recovery identifier is invalid.');
    return File(p.join(directory.path, '$id.json'));
  }

  Future<_Lease> _lock(String id) async {
    await _initialize();
    final path = _record(id).absolute.path;
    if (!_active.add(path))
      throw const MediaException('This editing export is already active.');
    RandomAccessFile? file;
    try {
      final lock = File('$path.lock');
      if (await FileSystemEntity.type(lock.path, followLinks: false) ==
          FileSystemEntityType.link) {
        throw const MediaException(
          'The export recovery lock has an unsafe path.',
        );
      }
      file = await lock.open(mode: FileMode.append);
      await file.lock(FileLock.exclusive);
      return _Lease(file, () => _active.remove(path));
    } catch (error) {
      await file?.close();
      _active.remove(path);
      if (error is FileSystemException)
        throw const MediaException(
          'Export recovery storage is unavailable or another window is using this export. Your recordings are safe.',
        );
      rethrow;
    }
  }

  Future<Map<String, dynamic>?> _read(String id) async {
    final file = _record(id);
    if (await FileSystemEntity.type(file.path, followLinks: false) ==
        FileSystemEntityType.notFound)
      return null;
    if (await FileSystemEntity.type(file.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await file.length() > 16 * 1024 * 1024) {
      throw const MediaException(
        'An export recovery journal is unsafe or too large.',
      );
    }
    final data = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
    if (data['schemaVersion'] != 1 ||
        data['owner'] != _owner ||
        data['exportId'] != id ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch('${data['nonce']}') ||
        !p.isAbsolute('${data['target']}') ||
        !p.isAbsolute('${data['stage']}') ||
        !p.equals(
          p.dirname('${data['target']}'),
          p.dirname('${data['stage']}'),
        ) ||
        !RegExp(
          r'^\.editing-export-[a-f0-9]{32}$',
        ).hasMatch(p.basename('${data['stage']}'))) {
      throw const MediaException(
        'An export recovery journal failed its ownership check.',
      );
    }
    return data;
  }

  Future<ExportRecoverySession> open({
    required String? exportId,
    required String fingerprint,
    required Directory target,
    required List<Map<String, Object?>> inputs,
    required List<String> recordingIds,
    required List<String> expectedFiles,
    bool resume = true,
    MediaCancellation? cancellation,
  }) async {
    await _initialize();
    String id = exportId ?? fingerprint;
    if (resume) {
      await for (final file in directory.list(followLinks: false)) {
        if (file is! File || p.extension(file.path) != '.json') continue;
        final candidate = p.basenameWithoutExtension(file.path);
        Map<String, dynamic>? data;
        try {
          data = await _read(candidate);
        } catch (_) {
          continue;
        }
        if (data != null &&
            data['fingerprint'] == fingerprint &&
            p.equals('${data['target']}', target.absolute.path)) {
          id = candidate;
          break;
        }
      }
    }
    final lease = await _lock(id);
    try {
      var data = await _read(id);
      if (data != null) {
        if (!resume)
          throw const MediaException(
            'A recovery checkpoint already exists. Discard it explicitly or choose a new export ID.',
          );
        if (data['fingerprint'] != fingerprint ||
            !p.equals('${data['target']}', target.absolute.path)) {
          throw const MediaException(
            'This recovery request no longer matches the original footage or timing settings. Start a new export.',
          );
        }
      } else {
        if (await FileSystemEntity.type(target.path, followLinks: false) !=
            FileSystemEntityType.notFound) {
          throw const MediaException(
            'Choose a new export folder. This destination is not owned by a recoverable export.',
          );
        }
        final nonce = _nonce();
        final stage = Directory(
          p.join(
            target.parent.path,
            '.editing-export-${nonce.substring(0, 32)}',
          ),
        );
        await stage.create();
        data = {
          'schemaVersion': 1,
          'owner': _owner,
          'exportId': id,
          'nonce': nonce,
          'fingerprint': fingerprint,
          'target': target.absolute.path,
          'stage': stage.absolute.path,
          'inputs': inputs,
          'recordingIds': recordingIds,
          'expectedFiles': expectedFiles,
          'checkpoints': <String, dynamic>{},
          'state': 'preparing',
          'updatedUtc': DateTime.now().toUtc().toIso8601String(),
        };
        await File(p.join(stage.path, _marker)).writeAsString(
          jsonEncode({
            'owner': _owner,
            'schemaVersion': 1,
            'exportId': id,
            'nonce': nonce,
          }),
          flush: true,
        );
        await _atomic(_record(id), data);
      }
      final session = ExportRecoverySession._(
        this,
        id,
        data,
        lease,
        cancellation: cancellation,
      );
      await session._verifyOwner();
      if (await FileSystemEntity.type(
            '${data['target']}',
            followLinks: false,
          ) !=
          FileSystemEntityType.notFound) {
        if (!await session._targetIsOwned())
          throw const MediaException(
            'The destination belongs to another export. Its files and existing checkpoints were preserved.',
          );
        await session._verifyPublished();
      } else {
        await session.resetUnfinished();
      }
      return session;
    } catch (_) {
      await lease.close();
      rethrow;
    }
  }

  Future<ExportRecoveryReport> recoverInterruptedExports({
    Duration cleanupStaleAfter = const Duration(days: 7),
    MediaCancellation? cancellation,
  }) async {
    if (cleanupStaleAfter.isNegative)
      throw ArgumentError('A cleanup age cannot be negative.');
    await _initialize();
    final pending = <ExportRecoveryInfo>[],
        published = <ExportRecoveryInfo>[],
        cleaned = <String>[],
        issues = <String>[];
    await for (final file in directory.list(followLinks: false)) {
      if (file is! File || p.extension(file.path) != '.json') continue;
      final id = p.basenameWithoutExtension(file.path);
      _Lease? lease;
      try {
        cancellation?.throwIfCancelled();
        lease = await _lock(id);
        final data = await _read(id);
        if (data == null) continue;
        final session = ExportRecoverySession._(
          this,
          id,
          data,
          lease,
          cancellation: cancellation,
        );
        await session._verifyOwner();
        if (data['state'] != 'published' && await session._targetIsOwned())
          await session._verifyPublished();
        if (session.published) await session.publishedManifest();
        if (data['state'] != 'published' &&
            DateTime.now().toUtc().difference(
                  DateTime.parse('${data['updatedUtc']}'),
                ) >=
                cleanupStaleAfter) {
          await session._requireOriginals();
          await session._deleteStage();
          await _record(id).delete();
          cleaned.add(id);
          continue;
        }
        final info = session.info;
        if (info.published) {
          published.add(info);
        } else {
          pending.add(info);
        }
      } catch (error) {
        if (error is MediaCancelled) rethrow;
        issues.add('Export $id: $error');
      } finally {
        await lease?.close();
      }
    }
    return ExportRecoveryReport(
      pending: List.unmodifiable(pending),
      published: List.unmodifiable(published),
      cleanedExportIds: List.unmodifiable(cleaned),
      issues: List.unmodifiable(issues),
    );
  }

  Future<void> discardInterruptedExport(String id) async {
    final lease = await _lock(id);
    try {
      final data = await _read(id);
      if (data == null) return;
      final session = ExportRecoverySession._(this, id, data, lease);
      await session._verifyOwner();
      if (data['state'] == 'published' || await session._targetIsOwned()) {
        throw const MediaException(
          'Completed editing exports are never removed by recovery cleanup.',
        );
      }
      await session._requireOriginals();
      await session._deleteStage();
      await _record(id).delete();
    } finally {
      await lease.close();
    }
  }
}

final class ExportRecoverySession {
  ExportRecoverySession._(
    this.manager,
    this.exportId,
    this.data,
    this._lease, {
    this.cancellation,
  });
  final ExportRecoveryManager manager;
  final String exportId;
  final Map<String, dynamic> data;
  final _Lease _lease;
  final MediaCancellation? cancellation;
  Directory get stage => Directory('${data['stage']}');
  Directory get target => Directory('${data['target']}');
  bool get published => data['state'] == 'published';
  Map<String, dynamic> get _checkpoints =>
      Map<String, dynamic>.from(data['checkpoints'] as Map);
  ExportRecoveryInfo get info => ExportRecoveryInfo(
    exportId: exportId,
    destinationDirectory: target.path,
    recordingIds: List<String>.from(data['recordingIds'] as List),
    completedRecordings: _checkpoints.length,
    totalRecordings: (data['recordingIds'] as List).length,
    updatedUtc: DateTime.parse('${data['updatedUtc']}'),
    published: published,
  );
  Future<void> _persist() async {
    data['updatedUtc'] = DateTime.now().toUtc().toIso8601String();
    await _atomic(manager._record(exportId), data);
  }

  Future<void> _verifyOwner() async {
    final stageType = await FileSystemEntity.type(
      stage.path,
      followLinks: false,
    );
    final root = stageType == FileSystemEntityType.notFound ? target : stage;
    if (await FileSystemEntity.type(root.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw const MediaException(
        'The incomplete export folder is unavailable or linked.',
      );
    }
    final marker = File(p.join(root.path, _marker));
    if (await FileSystemEntity.type(marker.path, followLinks: false) !=
            FileSystemEntityType.file ||
        await marker.length() > 4096) {
      throw const MediaException('The export ownership marker is unavailable.');
    }
    final owner = jsonDecode(await marker.readAsString()) as Map;
    if (owner['owner'] != _owner ||
        owner['exportId'] != exportId ||
        owner['nonce'] != data['nonce']) {
      throw const MediaException(
        'The export folder belongs to another operation.',
      );
    }
  }

  Future<bool> _targetIsOwned() async {
    try {
      if (await FileSystemEntity.type(target.path, followLinks: false) !=
          FileSystemEntityType.directory)
        return false;
      final file = File(p.join(target.path, _marker));
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
              FileSystemEntityType.file ||
          await file.length() > 4096)
        return false;
      final owner = jsonDecode(await file.readAsString()) as Map;
      return owner['owner'] == _owner &&
          owner['exportId'] == exportId &&
          owner['nonce'] == data['nonce'];
    } catch (_) {
      return false;
    }
  }

  Future<void> _requireOriginals() async {
    for (final raw in data['inputs'] as List) {
      cancellation?.throwIfCancelled();
      final input = Map<String, dynamic>.from(raw as Map);
      final file = File('${input['path']}');
      if (p.isWithin(stage.path, file.absolute.path) ||
          p.equals(stage.path, file.absolute.path) ||
          await FileSystemEntity.type(file.path, followLinks: false) !=
              FileSystemEntityType.file ||
          await file.length() != input['bytes'] ||
          await _hash(file, cancellation: cancellation) != input['sha256']) {
        throw const MediaException(
          'Original footage is missing or changed. Recovery files were retained for safety.',
        );
      }
    }
  }

  Future<bool> _validCheckpoint(
    Object? raw,
    Directory root, {
    required int? index,
  }) async {
    try {
      final ids = data['recordingIds'] as List;
      if (raw is! Map || index == null || index < 0 || index >= ids.length) {
        return false;
      }
      final checkpoint = Map<String, dynamic>.from(raw);
      final entry = checkpoint['entry'];
      final files = checkpoint['files'];
      if (entry is! Map ||
          entry['id'] != ids[index] ||
          entry['videoFile'] is! String ||
          entry['audioTracks'] is! List ||
          files is! List ||
          files.isEmpty) {
        return false;
      }
      final names = <String>[entry['videoFile'] as String];
      for (final track in entry['audioTracks'] as List) {
        if (track is! Map || track['file'] is! String) return false;
        names.add(track['file'] as String);
      }
      final inventory = <String>{};
      if (names.toSet().length != names.length ||
          names.length != files.length) {
        return false;
      }
      for (final raw in files) {
        final file = Map<String, dynamic>.from(raw as Map);
        final name = file['name'];
        if (name is! String ||
            !inventory.add(name) ||
            !names.contains(name) ||
            name != p.basename(name) ||
            file['bytes'] is! int ||
            (file['bytes'] as int) <= 0 ||
            file['sha256'] is! String ||
            !RegExp(r'^[a-f0-9]{64}$').hasMatch(file['sha256'] as String) ||
            !(data['expectedFiles'] as List).contains(name))
          return false;
        final path = File(p.join(root.path, name));
        if (await FileSystemEntity.type(path.path, followLinks: false) !=
                FileSystemEntityType.file ||
            await path.length() != file['bytes'] ||
            await _hash(path, cancellation: cancellation) != file['sha256'])
          return false;
      }
      return true;
    } catch (error) {
      if (error is MediaCancelled) rethrow;
      return false;
    }
  }

  Future<Map<String, Object?>?> checkpoint(int index) async {
    final value = _checkpoints['$index'];
    if (value is! Map) return null;
    if (!await _validCheckpoint(value, stage, index: index)) return null;
    return Map<String, Object?>.from(value['entry'] as Map);
  }

  Future<void> saveCheckpoint(int index, Map<String, Object?> entry) async {
    final names = <String>[
      '${entry['videoFile']}',
      for (final audio in entry['audioTracks'] as List) '${audio['file']}',
    ];
    final files = <Map<String, Object?>>[];
    for (final name in names) {
      if (name != p.basename(name) ||
          !(data['expectedFiles'] as List).contains(name))
        throw const MediaException('An export file has an unsafe name.');
      final file = File(p.join(stage.path, name));
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
          FileSystemEntityType.file)
        throw const MediaException('A completed export file is missing.');
      files.add({
        'name': name,
        'bytes': await file.length(),
        'sha256': await _hash(file, cancellation: cancellation),
      });
    }
    final checkpoints = _checkpoints;
    checkpoints['$index'] = {'entry': entry, 'files': files};
    data['checkpoints'] = checkpoints;
    await _persist();
  }

  Future<void> _verifyPublished() async {
    if (_checkpoints.length != (data['recordingIds'] as List).length)
      throw const MediaException(
        'An existing export is incomplete; it was not overwritten.',
      );
    for (final checkpoint in _checkpoints.entries) {
      if (!await _validCheckpoint(
        checkpoint.value,
        target,
        index: int.tryParse(checkpoint.key),
      ))
        throw const MediaException(
          'A completed export changed. It was not overwritten.',
        );
    }
    final manifest = File(p.join(target.path, 'Recording Manifest.json'));
    if (await FileSystemEntity.type(manifest.path, followLinks: false) !=
        FileSystemEntityType.file)
      throw const MediaException('A completed export has no manifest.');
    await publishedManifest();
    data['state'] = 'published';
    await _persist();
  }

  Future<Map<String, Object?>> publishedManifest() async {
    final file = File(p.join(target.path, 'Recording Manifest.json'));
    if (await file.length() > 16 * 1024 * 1024)
      throw const MediaException('The completed export manifest is too large.');
    final manifest = Map<String, Object?>.from(
      jsonDecode(await file.readAsString()) as Map,
    );
    final records = manifest['recordings'];
    if (manifest['schemaVersion'] != 1 ||
        records is! List ||
        records.length != (data['recordingIds'] as List).length) {
      throw const MediaException(
        'The completed export manifest changed. It was not overwritten.',
      );
    }
    final ids = <String>{};
    for (final raw in records) {
      final record = Map<String, Object?>.from(raw as Map);
      if (!ids.add('${record['id']}') ||
          !(data['recordingIds'] as List).contains(record['id'])) {
        throw const MediaException(
          'The completed export manifest has conflicting recordings.',
        );
      }
      final index = (data['recordingIds'] as List).indexOf(record['id']);
      final checkpoint = _checkpoints['$index'];
      if (checkpoint is! Map || checkpoint['entry'] is! Map) {
        throw const MediaException(
          'The completed export has no matching media checkpoint.',
        );
      }
      final saved = checkpoint['entry'] as Map;
      if (exportFingerprint(record) !=
          exportFingerprint(Map<String, Object?>.from(saved))) {
        throw const MediaException(
          'The completed export manifest no longer matches its validated media.',
        );
      }
      final names = [
        '${record['videoFile']}',
        for (final audio in record['audioTracks'] as List) '${audio['file']}',
      ];
      if (names.any(
        (name) =>
            name != p.basename(name) ||
            !(data['expectedFiles'] as List).contains(name),
      )) {
        throw const MediaException(
          'The completed export manifest contains an unsafe filename.',
        );
      }
    }
    return manifest;
  }

  Future<void> markReady() async {
    data['state'] = 'ready';
    await _persist();
  }

  Future<void> markPublished() async {
    data['state'] = 'published';
    await _persist();
  }

  Future<void> markInterrupted() async {
    if (!published) {
      data['state'] = 'interrupted';
      await _persist();
    }
  }

  Future<void> resetUnfinished() async {
    await _verifyOwner();
    final checkpoints = _checkpoints;
    for (final key in checkpoints.keys.toList()) {
      if (!await _validCheckpoint(
        checkpoints[key],
        stage,
        index: int.tryParse(key),
      ))
        checkpoints.remove(key);
    }
    data['checkpoints'] = checkpoints;
    final keep = <String>{
      _marker,
      for (final c in checkpoints.values)
        for (final f in c['files'] as List) '${f['name']}',
    };
    final entities = await _ownedEntities();
    for (final file in entities.whereType<File>()) {
      if (!keep.contains(p.relative(file.path, from: stage.path)))
        await file.delete();
    }
    final directories = entities.whereType<Directory>().toList()
      ..sort(
        (a, b) => p.split(b.path).length.compareTo(p.split(a.path).length),
      );
    for (final dir in directories) {
      if (await dir.exists()) await dir.delete();
    }
    data['state'] = 'preparing';
    await _persist();
  }

  Future<List<FileSystemEntity>> _ownedEntities() async {
    final entities = await stage
        .list(recursive: true, followLinks: false)
        .toList();
    final expected = Set<String>.from(data['expectedFiles'] as List)
      ..add(_marker)
      ..add('Recording Manifest.json');
    for (final entity in entities) {
      cancellation?.throwIfCancelled();
      final type = await FileSystemEntity.type(entity.path, followLinks: false);
      final relative = p.relative(entity.path, from: stage.path);
      final parts = p.split(relative);
      if (type == FileSystemEntityType.link ||
          !p.isWithin(stage.path, entity.path))
        throw const MediaException(
          'Recovery found a linked or unsafe file; nothing was removed.',
        );
      if (parts.length == 1 &&
          type == FileSystemEntityType.file &&
          (expected.contains(relative) ||
              RegExp(
                r'^\.(joined|video)-[0-9]+\.mp4$|^\.concat-[0-9]+\.txt$',
              ).hasMatch(relative)))
        continue;
      final parentParts = type == FileSystemEntityType.directory
          ? parts
          : parts.take(parts.length - 1).toList();
      if (parentParts.isNotEmpty &&
          parentParts.length <= 3 &&
          parentParts.every(
            (v) => RegExp(
              r'^\.pcm-(timeline|retiming)-[A-Za-z0-9_-]+$',
            ).hasMatch(v),
          )) {
        if (type == FileSystemEntityType.directory ||
            (type == FileSystemEntityType.file &&
                RegExp(
                  r'^(timeline|source|corrected)\.wav$|^part-[0-9]+\.pcm$',
                ).hasMatch(parts.last)))
          continue;
      }
      throw const MediaException(
        'Recovery found an unowned file. The folder was retained for review.',
      );
    }
    return entities;
  }

  Future<void> _deleteStage() async {
    await _verifyOwner();
    final entities = await _ownedEntities();
    cancellation?.throwIfCancelled();
    for (final file in entities.whereType<File>()) {
      cancellation?.throwIfCancelled();
      await file.delete();
    }
    for (final dir in entities.whereType<Directory>().toList().reversed)
      await dir.delete();
    await stage.delete();
  }

  Future<void> close() => _lease.close();
}

final class _Lease {
  _Lease(this.file, this.release);
  final RandomAccessFile file;
  final void Function() release;
  bool _closed = false;
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    try {
      await file.unlock();
    } finally {
      await file.close();
      release();
    }
  }
}

Future<void> _atomic(File file, Map<String, dynamic> data) async {
  final temporary = File('${file.path}.new-${_nonce().substring(0, 16)}');
  try {
    await temporary.writeAsString(
      const JsonEncoder.withIndent('  ').convert(data),
      flush: true,
    );
    await temporary.rename(file.path);
  } finally {
    if (await temporary.exists()) await temporary.delete();
  }
}

Future<String> _hash(File file, {MediaCancellation? cancellation}) async {
  cancellation?.throwIfCancelled();
  return (await crypto.sha256
          .bind(
            file.openRead().map((chunk) {
              cancellation?.throwIfCancelled();
              return chunk;
            }),
          )
          .first)
      .toString();
}

String _nonce() {
  final random = Random.secure();
  return List.generate(
    32,
    (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
  ).join();
}

String exportFingerprint(Object? value) => crypto.sha256
    .convert(utf8.encode(jsonEncode(_canonical(value))))
    .toString();
Object? _canonical(Object? value) {
  if (value is Map) {
    final keys = value.keys.map((k) => k.toString()).toList()..sort();
    return {for (final key in keys) key: _canonical(value[key])};
  }
  if (value is Iterable) return value.map(_canonical).toList();
  return value;
}
