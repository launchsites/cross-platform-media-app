import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:studio_storage/studio_storage.dart';

import 'stream_import_service.dart';

/// A local path always comes from transfer history, never a channel post.
/// Group windows by original file and timeline so separate clocks can't vote
/// together. Only completed downloads may supply a remote reference.
class ReplayReference {
  ReplayReference(
    this.path,
    this.startUs,
    this.endUs,
    this.digest,
    this.bytes,
    this.downloadRoot,
  );
  final String path;
  final int startUs, endUs;
  final String? digest;
  final int? bytes;
  final Directory? downloadRoot;

  Future<bool> available() async {
    try {
      if (await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.file) {
        return false;
      }
      final file = File(path);
      final root = downloadRoot;
      if (root != null) {
        final base = await root.resolveSymbolicLinks();
        final actual = await file.resolveSymbolicLinks();
        final expected = p.join(base, p.relative(path, from: root.path));
        if (!p.equals(actual, expected) || !p.isWithin(base, actual)) {
          return false;
        }
      }
      final before = await file.stat();
      if (before.size == 0 || bytes != null && before.size != bytes) {
        return false;
      }
      // Split uploads waiting in the queue have no part hash yet. They are
      // locally generated files, like regular capture segments.
      if (digest == null) return true;
      final local = path;
      if (await Isolate.run(() => sha256File(File(local))) != digest) {
        return false;
      }
      final after = await file.stat();
      return before.modified == after.modified &&
          before.changed == after.changed &&
          before.size == after.size &&
          await FileSystemEntity.type(path, followLinks: false) ==
              FileSystemEntityType.file;
    } on FileSystemException {
      return false;
    }
  }
}

List<List<ReplayReference>> replayReferences(
  StreamImport item,
  String workspaceId,
  List<TransferJob> jobs,
  Directory support,
) {
  final matched = <String, List<ReplayReference>>{};
  final manual = <String, List<ReplayReference>>{};
  final origin = item.recordedUtc.microsecondsSinceEpoch;
  final lower = origin - 60000000;
  final upper = origin + (item.durationSeconds + 60) * 1000000;
  for (final j in jobs.reversed) {
    if (j.providerId != workspaceId ||
        !j.remoteKey.startsWith('shared-files/') ||
        j.status == TransferStatus.cancelled ||
        !p.isAbsolute(j.localPath) ||
        p.equals(j.localPath, item.path)) {
      continue;
    }
    final saved = j.remoteFile;
    final download = j.direction == TransferDirection.download;
    if (saved != null) {
      if (saved.key != j.remoteKey || saved.sha256 == item.sha256) continue;
      try {
        RemoteRecordingIndex.parseSharedFile(saved, providerId: workspaceId);
      } on FormatException {
        continue;
      }
    }
    if (download) {
      if (j.status != TransferStatus.completed || saved == null) continue;
      final hash = sha256.convert(utf8.encode(j.remoteKey)).toString();
      final directory = p.join(support.path, 'shared-files', workspaceId, hash);
      if (!p.equals(p.dirname(p.normalize(j.localPath)), directory)) continue;
    }
    final metadata = download ? saved!.metadata : j.metadata;
    final info = metadata['streamImport'];
    if (metadata['kind'] != 'sharedFile' ||
        metadata.containsKey('studioGift') ||
        info is! Map ||
        info['schemaVersion'] != 1) {
      continue;
    }
    final raw = info['recordedUtc'], digest = info['sha256'];
    final seconds = info['durationSeconds'];
    if (raw is! String ||
        raw.length > 40 ||
        !raw.endsWith('Z') ||
        digest is! String ||
        digest == item.sha256 ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(digest) ||
        seconds is! int ||
        seconds < 120 ||
        seconds > 86400) {
      continue;
    }
    final start = DateTime.tryParse(raw);
    if (start == null) continue;
    final split =
        info.containsKey('offsetUs') || info.containsKey('durationUs');
    final offset = split ? info['offsetUs'] : 0;
    final length = split ? info['durationUs'] : seconds * 1000000;
    if (offset is! int ||
        offset < 0 ||
        offset > 86400000000 ||
        length is! int ||
        length < 60000000 ||
        length > 86400000000 ||
        offset + length > (seconds + 2) * 1000000 ||
        !split && saved != null && saved.sha256 != digest) {
      continue;
    }
    final first = start.microsecondsSinceEpoch + offset;
    if (first >= upper || first + length <= lower) continue;
    final groups = info['audioMatched'] == true ? matched : manual;
    final id = '$digest:${start.microsecondsSinceEpoch}';
    (groups[id] ??= []).add(
      ReplayReference(
        j.localPath,
        first,
        first + length,
        saved?.sha256 ?? (split ? null : digest),
        saved?.bytes,
        download ? support : null,
      ),
    );
  }
  return [...matched.values, ...manual.values];
}
