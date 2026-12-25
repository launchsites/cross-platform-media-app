import 'dart:io';

import 'package:path/path.dart' as p;

/// Resolves only local, app-managed media references after an iOS container UUID
/// changes. It never rewrites remote metadata or searches for matching basenames.
final class ManagedSandboxPaths {
  ManagedSandboxPaths({
    required Directory support,
    required Directory documents,
  }) : _support = p.normalize(support.absolute.path),
       _documents = p.normalize(documents.absolute.path) {
    final a = _container(_support);
    final b = _container(_documents);
    if (a == null || b == null || a.$1 != b.$1 || b.$2 != 'Documents') {
      throw ArgumentError('Expected current iOS application directories.');
    }
    _root = a.$1;
    _parent = p.dirname(_root);
    _supportSuffix = a.$2;
    if (_supportSuffix != 'Library/Application Support' &&
        !_supportSuffix.startsWith('Library/Application Support/')) {
      throw ArgumentError('Expected application support directory.');
    }
    _check(_support, directory: true);
    _check(_documents, directory: true);
  }

  final String _support, _documents;
  late final String _root, _parent, _supportSuffix;
  static final _uuid = RegExp(
    r'^[a-fA-F0-9]{8}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{12}$',
  );
  static final _supportMedia = {
    'imports',
    'recordings',
    'Capture',
    'shared-files',
    'editing-recovery',
    'FinishedMediaSplits',
  };
  static final _documentMedia = {'SharedMedia', 'Exports'};

  static (String, String)? _container(String path) {
    if (!p.isAbsolute(path) ||
        path.contains('\\') ||
        RegExp(r'[\x00-\x1f\x7f]').hasMatch(path) ||
        p.normalize(path) != path) {
      return null;
    }
    final components = p.split(path);
    for (var i = 0; i + 4 < components.length; i++) {
      if (components[i] == 'Containers' &&
          components[i + 1] == 'Data' &&
          components[i + 2] == 'Application' &&
          _uuid.hasMatch(components[i + 3])) {
        return (
          p.joinAll(components.take(i + 4)),
          p.joinAll(components.skip(i + 4)),
        );
      }
    }
    return null;
  }

  // Foundation may return the physical /private/var spelling during
  // recovery while path_provider uses /var. Map only the known Apple
  // alias and only for managed paths under the same container parent.
  String _appleAlias(String path) {
    if (!Platform.isIOS && !Platform.isMacOS) return path;
    final parsed = _container(path);
    if (parsed == null || p.dirname(parsed.$1) == _parent) return path;
    String logical(String value) => value.startsWith('/private/var/')
        ? value.substring('/private'.length)
        : value;
    if (logical(p.dirname(parsed.$1)) != logical(_parent) ||
        _target(parsed.$2) == null) {
      return path;
    }
    try {
      final alternate = _root.startsWith('/private/var/')
          ? logical(_root)
          : '/private$_root';
      if (Directory(alternate).resolveSymbolicLinksSync() !=
          Directory(_root).resolveSymbolicLinksSync()) {
        return path;
      }
      final candidate = p.join(_parent, p.basename(parsed.$1), parsed.$2);
      if (p.basename(parsed.$1) == p.basename(_root)) {
        _check(candidate);
      } else if (FileSystemEntity.typeSync(candidate, followLinks: false) !=
          FileSystemEntityType.notFound) {
        return path;
      }
      return candidate;
    } on FileSystemException {
      return path;
    }
  }

  /// Unknown/external paths stay untouched: no foreign path is granted managed
  /// ownership. Existing provider/media validators retain their normal policy.
  /// A recognized moved managed path is refused if its current subtree links or
  /// is not an ordinary local file/directory. Missing output tails are allowed.
  String resolve(String original) {
    final path = _appleAlias(original);
    final parsed = _container(path);
    if (parsed == null ||
        p.dirname(parsed.$1) != _parent ||
        parsed.$1 == _root ||
        FileSystemEntity.typeSync(path, followLinks: false) !=
            FileSystemEntityType.notFound) {
      return path;
    }
    final target = _target(parsed.$2);
    if (target == null) return path;
    try {
      _check(target);
    } on FileSystemException {
      return path;
    }
    return target;
  }

  String? _target(String suffix) {
    String? target;
    if (suffix.startsWith('$_supportSuffix/')) {
      final tail = suffix.substring(_supportSuffix.length + 1);
      final parts = p.split(tail);
      if (_supportMedia.contains(parts.first) && _managedTail(parts)) {
        target = p.join(_support, tail);
      }
    } else if (suffix.startsWith('Documents/')) {
      final tail = suffix.substring('Documents/'.length);
      final parts = p.split(tail);
      if (_documentMedia.contains(parts.first) &&
          (parts.first == 'Exports' ||
              (parts.length >= 2 && _uuid.hasMatch(parts[1])))) {
        target = p.join(_documents, tail);
      }
    }
    return target;
  }

  /// Used inside existing per-item I/O error handling, never while listing rows.
  String forIO(String original) {
    final path = _appleAlias(original);
    final parsed = _container(path);
    if (parsed == null || p.dirname(parsed.$1) != _parent) {
      throw FileSystemException(
        'Choose this local file again after the app moved. Originals were kept.',
        path,
      );
    }
    final resolved = resolve(path);
    final target = _target(parsed.$2);
    if (target == null || (parsed.$1 != _root && resolved == path)) {
      throw FileSystemException(
        'This saved local path needs manual reselection. Originals were kept.',
        path,
      );
    }
    _check(target);
    return target;
  }

  bool _managedTail(List<String> parts) {
    if (parts.length < 2) return false;
    if (parts.first == 'shared-files') {
      return parts.length >= 3 &&
          _uuid.hasMatch(parts[1]) &&
          RegExp(r'^[a-f0-9]{64}$').hasMatch(parts[2]);
    }
    return _uuid.hasMatch(parts[1]);
  }

  void _check(String target, {bool directory = false}) {
    if (FileSystemEntity.typeSync(_root, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw FileSystemException(
        'The application container root must be an ordinary directory.',
        _root,
      );
    }
    if (!p.isWithin(_root, target) || p.normalize(target) != target) {
      throw FileSystemException(
        'Managed media must stay inside this app.',
        target,
      );
    }
    var cursor = _root;
    final components = p.split(p.relative(target, from: _root));
    for (var i = 0; i < components.length; i++) {
      cursor = p.join(cursor, components[i]);
      final kind = FileSystemEntity.typeSync(cursor, followLinks: false);
      if (kind == FileSystemEntityType.link ||
          (kind != FileSystemEntityType.notFound &&
              kind != FileSystemEntityType.file &&
              kind != FileSystemEntityType.directory) ||
          (kind == FileSystemEntityType.file && i != components.length - 1) ||
          (directory &&
              i == components.length - 1 &&
              kind != FileSystemEntityType.directory)) {
        throw FileSystemException(
          'Managed media path is not an ordinary app-owned path.',
          cursor,
        );
      }
    }
  }
}
