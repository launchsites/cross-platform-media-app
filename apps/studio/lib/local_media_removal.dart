import 'dart:io';

import 'cleanup_digest.dart';
import 'package:path/path.dart' as p;

enum LocalMediaFileKind { prepared, recordedOriginal }

/// A file explicitly indexed by the app, or an original explicitly associated
/// with this recording by a local native journal. Never construct from received
/// remote filenames alone. Hash and size come from the closed original file.
final class LocalMediaFile {
  const LocalMediaFile({
    required this.path,
    required this.sizeBytes,
    required this.sha256,
    this.kind = LocalMediaFileKind.prepared,
    this.verifiedStat,
    this.retain = false,
  });
  // Bound to this cleanup attempt only, never read from remote metadata.
  final FileStat? verifiedStat;
  // Validate retained playback files with the batch but never unlink them.
  final bool retain;
  final String path, sha256;
  final int sizeBytes;
  final LocalMediaFileKind kind;
}

final class LocalMediaRemovalRefusal {
  const LocalMediaRemovalRefusal(this.path, this.reason);
  final String path, reason;
}

final class LocalMediaRemovalPlan {
  LocalMediaRemovalPlan._(
    this._owner,
    this.recordingId,
    List<LocalMediaFile> files,
    List<_ValidatedFile> validated,
    List<LocalMediaRemovalRefusal> refusals,
    List<String> missingPaths,
  ) : files = List.unmodifiable(files),
      _validated = List.unmodifiable(validated),
      refusals = List.unmodifiable(refusals),
      missingPaths = List.unmodifiable(missingPaths);
  final LocalMediaRemoval _owner;
  final String recordingId;
  final List<LocalMediaFile> files;
  final List<_ValidatedFile> _validated;
  final List<LocalMediaRemovalRefusal> refusals;
  final List<String> missingPaths;
  bool get canRemove => refusals.isEmpty;
  int get fileCount => _validated.where((item) => !item.file.retain).length;
  int get bytes => _validated
      .where((item) => !item.file.retain)
      .fold(0, (sum, item) => sum + item.file.sizeBytes);
}

final class LocalMediaRemovalResult {
  LocalMediaRemovalResult({
    required List<String> removedPaths,
    required List<LocalMediaRemovalRefusal> refusals,
    required List<String> missingPaths,
  }) : removedPaths = List.unmodifiable(removedPaths),
       refusals = List.unmodifiable(refusals),
       missingPaths = List.unmodifiable(missingPaths);
  final List<String> removedPaths, missingPaths;
  final List<LocalMediaRemovalRefusal> refusals;
  int get removedCount => removedPaths.length;
  bool get completed => refusals.isEmpty;
}

/// Explicit local-copy removal only. This class never scans for files, removes
/// directories, edits SQLite, or invokes a storage provider. The caller confirms
/// the action and prevents active capture/export/transfer from using these paths.
/// [recordingsRoot] is a trusted app-owned capture root, not a sharing destination.
/// Supply known local provider roots as [protectedRoots] when they overlap.
final class LocalMediaRemoval {
  LocalMediaRemoval({
    required this.recordingsRoot,
    List<Directory> protectedRoots = const [],
  }) : protectedRoots = List.unmodifiable(protectedRoots);
  final Directory recordingsRoot;
  final List<Directory> protectedRoots;
  static final _uuid = RegExp(
    r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
  );
  static const _mediaExtensions = {
    '.mp4',
    '.mkv',
    '.mov',
    '.m4v',
    '.fmp4',
    '.ts',
  };

  Future<LocalMediaRemovalPlan> validate({
    required String recordingId,
    required List<LocalMediaFile> files,
    void Function()? onCheck,
  }) async {
    if (!_uuid.hasMatch(recordingId) || files.length > 10000) {
      throw ArgumentError(
        'Choose one recording and a bounded explicit file list.',
      );
    }
    final valid = <_ValidatedFile>[];
    final refused = <LocalMediaRemovalRefusal>[];
    final missing = <String>[];
    final root = p.normalize(p.absolute(recordingsRoot.path));
    if (!_cleanPath(recordingsRoot.path) ||
        p.dirname(root) == root ||
        FileSystemEntity.typeSync(root, followLinks: false) !=
            FileSystemEntityType.directory) {
      return LocalMediaRemovalPlan._(this, recordingId, files, valid, [
        LocalMediaRemovalRefusal(
          root,
          'Choose the app-owned recording folder, not a filesystem root or link.',
        ),
      ], missing);
    }
    final canonicalRoot = await recordingsRoot.resolveSymbolicLinks();
    final seen = <String, LocalMediaFile>{};
    for (final file in files) {
      try {
        if (!_cleanPath(file.path) ||
            file.sizeBytes <= 0 ||
            !RegExp(r'^[0-9a-f]{64}$').hasMatch(file.sha256)) {
          throw const FormatException(
            'This file has invalid indexed ownership or integrity metadata.',
          );
        }
        final path = p.normalize(p.absolute(file.path));
        if (!p.isWithin(root, path)) {
          throw const FormatException(
            'This file is outside the app-owned recording folder.',
          );
        }
        final relative = p.relative(path, from: root);
        final parts = p.split(relative);
        if (parts.isEmpty ||
            !_mediaExtensions.contains(p.extension(path).toLowerCase())) {
          throw const FormatException(
            'Only explicitly indexed media files may be removed.',
          );
        }
        if (file.kind == LocalMediaFileKind.prepared &&
            (parts.length < 2 ||
                parts.first.toLowerCase() != recordingId.toLowerCase())) {
          throw const FormatException(
            'Prepared footage must belong to this recording UUID folder.',
          );
        }
        if (protectedRoots.any((protected) {
          final target = p.normalize(p.absolute(protected.path));
          return p.equals(target, path) || p.isWithin(target, path);
        })) {
          throw const FormatException(
            'This path belongs to shared storage and must be preserved.',
          );
        }
        final canonical = p.joinAll([canonicalRoot, ...parts]);
        final previous = seen[canonical];
        if (previous != null) {
          if (previous.sizeBytes != file.sizeBytes ||
              previous.sha256 != file.sha256 ||
              previous.retain != file.retain ||
              previous.kind != file.kind) {
            throw const FormatException(
              'Conflicting entries refer to the same local file.',
            );
          }
          continue;
        }
        seen[canonical] = file;
        var current = canonicalRoot;
        var absent = false;
        for (var index = 0; index < parts.length; index++) {
          current = p.join(current, parts[index]);
          final type = FileSystemEntity.typeSync(current, followLinks: false);
          if (type == FileSystemEntityType.notFound) {
            absent = true;
            break;
          }
          if (type == FileSystemEntityType.link ||
              (index < parts.length - 1 &&
                  type != FileSystemEntityType.directory) ||
              (index == parts.length - 1 &&
                  type != FileSystemEntityType.file)) {
            throw const FormatException(
              'Links, directories and non-regular files are preserved.',
            );
          }
        }
        if (absent) {
          missing.add(file.path);
          continue;
        }
        onCheck?.call();
        final before = await File(canonical).stat();
        if (before.size != file.sizeBytes ||
            (file.verifiedStat != null
                ? !_sameStat(file.verifiedStat!, before)
                : await cleanupDigest(File(canonical)) != file.sha256)) {
          throw const FormatException(
            'This file differs from its indexed recording. It was preserved.',
          );
        }
        final after = await File(canonical).stat();
        if (!_sameStat(before, after) ||
            !_unchangedAncestors(canonicalRoot, parts)) {
          throw const FormatException(
            'This file changed during validation. It was preserved.',
          );
        }
        valid.add(_ValidatedFile(file, canonical, canonicalRoot, parts, after));
      } catch (error) {
        refused.add(
          LocalMediaRemovalRefusal(
            file.path,
            error is FormatException
                ? error.message
                : 'This file could not be validated. It was preserved.',
          ),
        );
      }
    }
    return LocalMediaRemovalPlan._(
      this,
      recordingId,
      files,
      valid,
      refused,
      missing,
    );
  }

  /// Revalidates the entire batch before the first deletion. If any supplied
  /// file is unsafe or changed, none are removed. Actual deletion failures are
  /// reported with the exact count already removed; processing then stops.
  Future<LocalMediaRemovalResult> remove(
    LocalMediaRemovalPlan plan, {
    bool Function()? stillSafe,
    void Function()? onCheck,
  }) async {
    if (!identical(plan._owner, this)) {
      throw ArgumentError(
        'Use the same local removal owner that validated the request.',
      );
    }
    if (!plan.canRemove) {
      return LocalMediaRemovalResult(
        removedPaths: const [],
        refusals: plan.refusals,
        missingPaths: plan.missingPaths,
      );
    }
    final checked = await validate(
      recordingId: plan.recordingId,
      files: plan.files,
      onCheck: onCheck,
    );
    if (checked.missingPaths.isNotEmpty &&
        plan.files.any((file) => file.retain)) {
      return LocalMediaRemovalResult(
        removedPaths: const [],
        refusals: [
          LocalMediaRemovalRefusal(
            checked.missingPaths.first,
            'The recording changed. Recovery copies were kept.',
          ),
        ],
        missingPaths: checked.missingPaths,
      );
    }
    if (!checked.canRemove) {
      return LocalMediaRemovalResult(
        removedPaths: const [],
        refusals: checked.refusals,
        missingPaths: checked.missingPaths,
      );
    }
    final removed = <String>[];
    final refusals = <LocalMediaRemovalRefusal>[];
    for (final file in checked._validated) {
      if (file.file.retain) continue;
      try {
        if (stillSafe?.call() == false ||
            !_unchangedAncestors(file.root, file.parts) ||
            !_sameStat(file.stat, File(file.canonicalPath).statSync())) {
          throw const FormatException(
            'A recording file changed before removal. Remaining files were preserved.',
          );
        }
        await File(file.canonicalPath).delete();
        removed.add(file.file.path);
      } catch (error) {
        refusals.add(
          LocalMediaRemovalRefusal(
            file.file.path,
            error is FormatException
                ? error.message
                : 'Removal could not finish. Remaining files were preserved.',
          ),
        );
        break;
      }
    }
    return LocalMediaRemovalResult(
      removedPaths: removed,
      refusals: refusals,
      missingPaths: checked.missingPaths,
    );
  }

  bool _cleanPath(String path) =>
      p.isAbsolute(path) &&
      !path.contains('\u0000') &&
      !p.split(path).any((part) => part == '.' || part == '..');
  bool _unchangedAncestors(String root, List<String> parts) {
    if (FileSystemEntity.typeSync(root, followLinks: false) !=
        FileSystemEntityType.directory) {
      return false;
    }
    var current = root;
    for (var index = 0; index < parts.length; index++) {
      current = p.join(current, parts[index]);
      final expected = index == parts.length - 1
          ? FileSystemEntityType.file
          : FileSystemEntityType.directory;
      if (FileSystemEntity.typeSync(current, followLinks: false) != expected) {
        return false;
      }
    }
    return true;
  }

  bool _sameStat(FileStat a, FileStat b) =>
      a.type == FileSystemEntityType.file &&
      b.type == FileSystemEntityType.file &&
      a.size == b.size &&
      a.modified == b.modified &&
      a.changed == b.changed;
}

final class _ValidatedFile {
  const _ValidatedFile(
    this.file,
    this.canonicalPath,
    this.root,
    this.parts,
    this.stat,
  );
  final LocalMediaFile file;
  final String canonicalPath, root;
  final List<String> parts;
  final FileStat stat;
}
