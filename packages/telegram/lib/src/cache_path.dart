import 'dart:io';

import 'package:path/path.dart' as p;

final class TelegramCachePathException implements Exception {
  const TelegramCachePathException();
}

/// TDLib may return the configured Windows8.3 spelling while resolution expands
/// it. Accept only that trusted spelling or its canonical spelling, then enforce
/// both no-follow component checks and the physical cache boundary.
Future<void> validateTelegramCachePath(
  Directory configuredRoot,
  String path, {
  bool mayNotExist = false,
}) async {
  if (!p.isAbsolute(path) ||
      RegExp(r'[\x00-\x1f\x7f]').hasMatch(path) ||
      p.split(path).contains('..') ||
      FileSystemEntity.typeSync(configuredRoot.path, followLinks: false) !=
          FileSystemEntityType.directory) {
    throw const TelegramCachePathException();
  }
  final configured = p.normalize(p.absolute(configuredRoot.path));
  final canonical = p.normalize(await configuredRoot.resolveSymbolicLinks());
  final absolute = p.normalize(path);
  final aliasRoot = p.isWithin(configured, absolute)
      ? configured
      : p.isWithin(canonical, absolute)
      ? canonical
      : null;
  if (aliasRoot == null) throw const TelegramCachePathException();

  String? nearest;
  FileSystemEntityType? nearestKind;
  var current = absolute;
  while (true) {
    final kind = FileSystemEntity.typeSync(current, followLinks: false);
    final leaf = p.equals(current, absolute);
    if (kind == FileSystemEntityType.link ||
        (leaf &&
            kind != FileSystemEntityType.file &&
            !(mayNotExist && kind == FileSystemEntityType.notFound)) ||
        (!leaf &&
            kind != FileSystemEntityType.directory &&
            !(mayNotExist && kind == FileSystemEntityType.notFound))) {
      throw const TelegramCachePathException();
    }
    if (nearest == null && kind != FileSystemEntityType.notFound) {
      nearest = current;
      nearestKind = kind;
    }
    if (p.equals(current, aliasRoot)) break;
    current = p.dirname(current);
  }
  if (nearest == null) throw const TelegramCachePathException();
  final resolved = p.normalize(
    nearestKind == FileSystemEntityType.file
        ? await File(nearest).resolveSymbolicLinks()
        : await Directory(nearest).resolveSymbolicLinks(),
  );
  if (!p.equals(resolved, canonical) && !p.isWithin(canonical, resolved)) {
    throw const TelegramCachePathException();
  }
  final physicalTarget = p.equals(nearest, absolute)
      ? resolved
      : p.normalize(p.join(resolved, p.relative(absolute, from: nearest)));
  if (!p.isWithin(canonical, physicalTarget)) {
    throw const TelegramCachePathException();
  }
}
