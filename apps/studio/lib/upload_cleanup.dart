import 'local_media_removal.dart';
import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;
import 'package:studio_database/studio_database.dart';
import 'package:studio_storage/studio_storage.dart';

bool verifiedUpload({
  required RemoteRecording remote,
  required List<SegmentRecord> parts,
  required List<TransferJob> jobs,
  required String provider,
}) {
  if (!remote.isComplete ||
      remote.hasGaps ||
      parts.isEmpty ||
      remote.segments.length != parts.length ||
      remote.expectedSegmentCount != parts.length) {
    return false;
  }
  final receipts = <String, TransferJob>{};
  for (final job in jobs) {
    if (!job.remoteKey.startsWith('${remote.id}/')) continue;
    if (job.status == TransferStatus.cancelled) continue;
    if (job.status != TransferStatus.completed) return false;
    if (job.direction == TransferDirection.upload &&
        job.providerId == provider) {
      receipts[job.remoteKey] = job;
    }
  }
  if (!receipts.containsKey('${remote.id}/Recording Manifest.json')) {
    return false;
  }
  final index = {for (final part in remote.segments) part.id: part};
  return parts.every((s) {
    final match = index[s.id];
    if (match == null ||
        match.recordingId != s.recordingId ||
        s.recordingId != remote.id ||
        match.sequence != s.sequence ||
        match.startOffsetUs != s.startOffsetUs ||
        match.endOffsetUs != s.endOffsetUs ||
        match.sha256 != s.sha256 ||
        match.sizeBytes != s.sizeBytes) {
      return false;
    }
    final cloud = match.remoteFile;
    final receipt = receipts[cloud.key]?.remoteFile;
    return cloud.providerId == provider &&
        cloud.sha256 == s.sha256 &&
        cloud.bytes == s.sizeBytes &&
        receipt != null &&
        receipt.providerId == provider &&
        receipt.key == cloud.key &&
        receipt.bytes == s.sizeBytes &&
        receipt.sha256 == s.sha256;
  });
}

/// Only closed native siblings with a matching commit journal are eligible.
Future<File?> recoveryCopy(String path, SegmentRecord part) async {
  final n = part.sequence + 1;
  final stem = 'Part${n.toString().padLeft(3, '0')}';
  if (p.basename(path) != '$stem.mp4' ||
      p.basename(p.dirname(path)).toLowerCase() !=
          part.recordingId.toLowerCase()) {
    return null;
  }
  final source = File(p.join(p.dirname(path), '$stem.fragmented.mp4'));
  final journal = File('${source.path}.json');
  for (final f in [source, journal]) {
    if (await FileSystemEntity.type(f.path, followLinks: false) !=
        FileSystemEntityType.file) {
      return null;
    }
  }
  if (await journal.length() > 8192) return null;
  final j = jsonDecode(await journal.readAsString());
  bool at(Object? value, int us) =>
      value is num && (value * 1000000 - us).abs() <= 2;
  if (j is! Map ||
      j['schemaVersion'] != 1 ||
      j['sequence'] != n ||
      j['file'] != '$stem.fragmented.mp4.partial' ||
      j['committedBytes'] != await source.length() ||
      !at(j['startSeconds'], part.startOffsetUs) ||
      !at(j['endSeconds'], part.endOffsetUs)) {
    return null;
  }
  return source;
}

/// Only an already committed, unchanged video can reuse its upload digest.
/// This never authorises removal by itself. Cleanup also checks the live index.
Future<FileStat?> uploadedPartSnapshot({
  required SegmentRecord part,
  required String path,
  required String provider,
  required Iterable<TransferJob> jobs,
}) async {
  final key =
      '${part.recordingId}/Part${part.sequence.toString().padLeft(3, '0')}.mp4';
  final job = jobs.where((j) => j.id == part.id).singleOrNull;
  final remote = job?.remoteFile;
  if (job == null ||
      job.providerId != provider ||
      job.direction != TransferDirection.upload ||
      job.status != TransferStatus.completed ||
      job.remoteKey != key ||
      job.transferredBytes != part.sizeBytes ||
      remote == null ||
      remote.providerId != provider ||
      remote.key != key ||
      remote.bytes != part.sizeBytes ||
      remote.sha256 != part.sha256 ||
      part.sizeBytes <= 0 ||
      !RegExp(r'^[0-9a-f]{64}$').hasMatch(part.sha256)) {
    return null;
  }
  if (await FileSystemEntity.type(path, followLinks: false) !=
      FileSystemEntityType.file) {
    return null;
  }
  final stat = await File(path).stat();
  if (stat.type != FileSystemEntityType.file ||
      stat.size != part.sizeBytes ||
      !stat.modified.isBefore(job.updatedUtc) ||
      !stat.changed.isBefore(job.updatedUtc)) {
    return null;
  }
  return stat;
}

/// Download history is local authority. A channel-supplied file name must
/// never identify a path to remove outside Studio's private shared-file cache.
bool replaceableSharedDownload(
  TransferJob job,
  RemoteFile remote,
  String workspace,
) {
  final receipt = job.remoteFile;
  return job.direction == TransferDirection.download &&
      job.status == TransferStatus.completed &&
      job.providerId == workspace &&
      remote.providerId == workspace &&
      receipt?.providerId == workspace &&
      job.remoteKey == remote.key &&
      receipt?.key == remote.key &&
      remote.key.startsWith('shared-files/') &&
      !remote.metadata.containsKey('studioGift') &&
      !job.metadata.containsKey('studioGift') &&
      remote.bytes > 0 &&
      receipt?.bytes == remote.bytes &&
      job.transferredBytes == remote.bytes &&
      receipt?.sha256 == remote.sha256 &&
      RegExp(r'^[0-9a-f]{64}$').hasMatch(remote.sha256) &&
      const {'.wav', '.mp4'}.contains(p.extension(remote.key).toLowerCase());
}

// Only local OBS journal entries in this recording root may be nominated.
// LocalMediaRemoval still checks links, protected locations, size and hash.
List<LocalMediaFile>? obsRecoveryFiles(
  Directory root,
  Object? journal,
  int count,
) {
  if (journal is! List || count < 1 || journal.length != count) return null;
  final obs = p.join(root.path, 'obs');
  final files = <LocalMediaFile>[];
  final paths = <String>{};
  for (final item in journal) {
    if (item is! Map) return null;
    final path = item['path'], size = item['sizeBytes'], hash = item['sha256'];
    if (path is! String ||
        size is! int ||
        size <= 0 ||
        hash is! String ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(hash) ||
        !p.isAbsolute(path) ||
        p.normalize(path) != path ||
        !p.isWithin(obs, path) ||
        item['root'] != p.dirname(path) ||
        !paths.add(path.toLowerCase()) ||
        !{'.mkv', '.mp4', '.mov'}.contains(p.extension(path).toLowerCase())) {
      return null;
    }
    files.add(
      LocalMediaFile(
        path: path,
        sizeBytes: size,
        sha256: hash,
        kind: LocalMediaFileKind.recordedOriginal,
      ),
    );
  }
  return files;
}
