import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:studio_apple/studio_apple.dart';

/// A real licence text supplied by the installed native distribution.
final class NativeLicenseNotice {
  const NativeLicenseNotice({required this.packageName, required this.text});
  final String packageName;
  final String text;
}

final class NativeLicenseFailure implements Exception {
  const NativeLicenseFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

/// Reads notices, never executes manifests or scans user recording directories.
abstract final class NativeLicenseReader {
  static const channel = MethodChannel(appleCaptureMethodChannel);
  static const _maximumTextBytes = 2 * 1024 * 1024;
  static const _maximumTotalBytes = 32 * 1024 * 1024;

  static Future<List<NativeLicenseNotice>> apple() async {
    final values = await channel.invokeListMethod<dynamic>('nativeLicenses');
    if (values == null || values.isEmpty || values.length > 1024) {
      throw const NativeLicenseFailure(
        'Native licence notices are missing from this build.',
      );
    }
    final notices = <NativeLicenseNotice>[];
    var total = 0;
    for (final item in values) {
      if (item is! Map || item['name'] is! String || item['text'] is! String) {
        throw const NativeLicenseFailure('Native licence notices are invalid.');
      }
      final name = item['name'] as String;
      final text = item['text'] as String;
      final bytes = utf8.encode(text).length;
      total += bytes;
      if (name.trim().isEmpty ||
          name.length > 256 ||
          RegExp(r'[\x00-\x1f]').hasMatch(name) ||
          text.trim().isEmpty ||
          bytes > _maximumTextBytes ||
          total > _maximumTotalBytes) {
        throw const NativeLicenseFailure(
          'Native licence notices exceed the supported bounds.',
        );
      }
      notices.add(NativeLicenseNotice(packageName: name, text: text));
    }
    return List.unmodifiable(notices);
  }

  /// The installer places the notice tree beside studio_app.exe. The optional
  /// OBS directory must be the isolated managed binary installation, not a profile.
  static Future<List<NativeLicenseNotice>> windows(
    Directory executableDirectory, {
    Directory? managedObsDirectory,
  }) async {
    try {
      final budget = _LicenseBudget(_maximumTotalBytes);
      final distribution = await _LicenseTree.open(executableDirectory, budget);
      final noticesTree = await _LicenseTree.open(
        Directory.fromUri(
          distribution.root.uri.resolve('THIRD_PARTY_LICENSES/'),
        ),
        budget,
      );
      final inventory = jsonDecode(
        await noticesTree.read('RESOLVED_PACKAGES.json'),
      );
      if (inventory is! Map ||
          inventory['schemaVersion'] != 1 ||
          inventory['packages'] is! List ||
          (inventory['packages'] as List).length > 1024) {
        throw const NativeLicenseFailure(
          'The packaged licence inventory is invalid.',
        );
      }
      final result = <NativeLicenseNotice>[];
      final visited = <String>{};
      for (final raw in inventory['packages'] as List) {
        if (raw is! Map ||
            raw['package'] is! String ||
            raw['version'] is! String ||
            raw['licenseFiles'] is! List ||
            (raw['licenseFiles'] as List).isEmpty ||
            (raw['licenseFiles'] as List).length > 16) {
          throw const NativeLicenseFailure(
            'The packaged licence inventory is incomplete.',
          );
        }
        final package = raw['package'] as String;
        final version = raw['version'] as String;
        if (!RegExp(r'^[a-zA-Z0-9_]{1,120}$').hasMatch(package) ||
            !RegExp(r'^[a-zA-Z0-9_.+\-]{1,64}$').hasMatch(version)) {
          throw const NativeLicenseFailure(
            'The packaged licence inventory is invalid.',
          );
        }
        for (final relative in raw['licenseFiles'] as List) {
          if (relative is! String || !relative.startsWith('$package/')) {
            throw const NativeLicenseFailure(
              'The packaged licence path is invalid.',
            );
          }
          if (visited.add(relative)) {
            result.add(
              NativeLicenseNotice(
                packageName: '$package $version',
                text: await noticesTree.read(relative),
              ),
            );
          }
        }
      }
      // Includes exact Swift/native licences copied by distribution_sources.py.
      final nativeDirectory = await noticesTree.directory('native');
      if (nativeDirectory != null) {
        await for (final item in nativeDirectory.list(
          recursive: true,
          followLinks: false,
        )) {
          if (item is Link) {
            throw const NativeLicenseFailure(
              'Linked licence files are not accepted.',
            );
          }
          if (item is! File) continue;
          final relative = item.path
              .substring(noticesTree.root.path.length + 1)
              .replaceAll(Platform.pathSeparator, '/');
          final name = item.uri.pathSegments.last;
          if (!_isNotice(name)) continue;
          if (visited.add(relative)) {
            result.add(
              NativeLicenseNotice(
                packageName: name.replaceFirst(
                  RegExp(r'\.(txt|md)$', caseSensitive: false),
                  '',
                ),
                text: await noticesTree.read(relative),
              ),
            );
          }
        }
      }
      // The selected FFmpeg build has its own reviewed, copied licence path.
      if (await distribution.exists('tools/release-manifest.json')) {
        final media = jsonDecode(
          await distribution.read('tools/release-manifest.json'),
        );
        if (media is! Map ||
            media['schemaVersion'] != 1 ||
            media['licenseFile'] is! String ||
            media['version'] is! String) {
          throw const NativeLicenseFailure(
            'The media dependency licence manifest is invalid.',
          );
        }
        final version = media['version'] as String;
        if (version.length > 120 || RegExp(r'[\x00-\x1f]').hasMatch(version)) {
          throw const NativeLicenseFailure(
            'The media dependency version is invalid.',
          );
        }
        result.add(
          NativeLicenseNotice(
            packageName: 'FFmpeg $version',
            text: await distribution.read('tools/${media['licenseFile']}'),
          ),
        );
      }
      if (managedObsDirectory != null && await managedObsDirectory.exists()) {
        final obs = await _LicenseTree.open(managedObsDirectory, budget);
        var found = false;
        for (final relative in const [
          'COPYING',
          'COPYING.txt',
          'LICENSE',
          'LICENSE.txt',
          'data/obs-studio/COPYING',
          'data/obs-studio/LICENSE',
        ]) {
          if (!await obs.exists(relative)) continue;
          result.add(
            NativeLicenseNotice(
              packageName: 'OBS Studio',
              text: await obs.read(relative),
            ),
          );
          found = true;
          break;
        }
        // OBS also ships component-specific notices in its data/licences folder.
        for (final directory in const ['data/licenses/', 'data/licences/']) {
          final root = await obs.directory(
            directory.substring(0, directory.length - 1),
          );
          if (root == null) continue;
          await for (final item in root.list(
            recursive: true,
            followLinks: false,
          )) {
            if (item is Link)
              throw const NativeLicenseFailure(
                'Linked licence files are not accepted.',
              );
            if (item is! File) continue;
            final relative = item.path
                .substring(obs.root.path.length + 1)
                .replaceAll(Platform.pathSeparator, '/');
            final name = item.uri.pathSegments.last;
            if (!_isNotice(name)) continue;
            result.add(
              NativeLicenseNotice(
                packageName: 'OBS component: $name',
                text: await obs.read(relative),
              ),
            );
            found = true;
          }
        }
        if (!found)
          throw const NativeLicenseFailure(
            'The managed recording engine licence notices are missing.',
          );
      }
      if (result.isEmpty)
        throw const NativeLicenseFailure(
          'The installation contains no dependency licence texts.',
        );
      return List.unmodifiable(result);
    } on NativeLicenseFailure {
      rethrow;
    } catch (_) {
      // File-system exceptions can contain private installation paths. The
      // product reports a generic repair error rather than logging those paths.
      throw const NativeLicenseFailure(
        'Packaged dependency licence notices could not be read.',
      );
    }
  }

  static bool _isNotice(String name) {
    final lower = name.toLowerCase();
    return lower.endsWith('.txt') ||
        lower.endsWith('.md') ||
        lower.startsWith('license') ||
        lower.startsWith('copying') ||
        lower.startsWith('notice');
  }
}

final class _LicenseBudget {
  _LicenseBudget(this.remaining);
  int remaining;
  int files = 0;
  void accept(int bytes) {
    if (++files > 2048 || bytes > remaining) {
      throw const NativeLicenseFailure(
        'The dependency licence bundle is too large.',
      );
    }
    remaining -= bytes;
  }
}

final class _LicenseTree {
  _LicenseTree(this.root, this.budget);
  final Directory root;
  final _LicenseBudget budget;
  static Future<_LicenseTree> open(
    Directory directory,
    _LicenseBudget budget,
  ) async {
    if (await FileSystemEntity.type(directory.path, followLinks: false) !=
        FileSystemEntityType.directory) {
      throw const NativeLicenseFailure(
        'The dependency licence directory is missing or linked.',
      );
    }
    return _LicenseTree(
      Directory(await directory.resolveSymbolicLinks()),
      budget,
    );
  }

  Future<Directory?> directory(String relative) async {
    final path = await _safeFile(
      relative,
      allowMissing: true,
      asDirectory: true,
    );
    return path == null ? null : Directory(path.path);
  }

  Future<bool> exists(String relative) async {
    final file = await _safeFile(relative, allowMissing: true);
    return file != null;
  }

  Future<String> read(String relative) async {
    final file = await _safeFile(relative);
    if (file == null)
      throw const NativeLicenseFailure('A dependency licence file is missing.');
    final handle = await file.open();
    try {
      final length = await handle.length();
      if (length <= 0 || length > NativeLicenseReader._maximumTextBytes) {
        throw const NativeLicenseFailure(
          'A dependency licence text is empty or too large.',
        );
      }
      final bytes = await handle.read(length + 1);
      if (bytes.length != length)
        throw const NativeLicenseFailure(
          'A dependency licence file changed while reading.',
        );
      budget.accept(length);
      final text = utf8.decode(bytes);
      if (text.trim().isEmpty)
        throw const NativeLicenseFailure('A dependency licence text is empty.');
      return text;
    } finally {
      await handle.close();
    }
  }

  Future<File?> _safeFile(
    String relative, {
    bool allowMissing = false,
    bool asDirectory = false,
  }) async {
    final parts = relative.split('/');
    if (relative.isEmpty ||
        relative.length > 2048 ||
        relative.contains('\\') ||
        parts.any(
          (part) =>
              part.isEmpty ||
              part == '.' ||
              part == '..' ||
              part.contains(':') ||
              RegExp(r'[\x00-\x1f]').hasMatch(part),
        )) {
      throw const NativeLicenseFailure('A dependency licence path is unsafe.');
    }
    var current = root.uri;
    for (var index = 0; index < parts.length; index++) {
      current = current.resolveUri(
        Uri(pathSegments: [parts[index], if (index < parts.length - 1) '']),
      );
      final type = await FileSystemEntity.type(
        File.fromUri(current).path,
        followLinks: false,
      );
      if (type == FileSystemEntityType.notFound && allowMissing) return null;
      if (type == FileSystemEntityType.link ||
          (index < parts.length - 1 &&
              type != FileSystemEntityType.directory)) {
        throw const NativeLicenseFailure(
          'A dependency licence path is linked or invalid.',
        );
      }
      if (index == parts.length - 1 &&
          type !=
              (asDirectory
                  ? FileSystemEntityType.directory
                  : FileSystemEntityType.file)) {
        throw const NativeLicenseFailure(
          'A dependency licence file is missing.',
        );
      }
    }
    final canonical = await File.fromUri(current).resolveSymbolicLinks();
    final prefix = root.path.endsWith(Platform.pathSeparator)
        ? root.path
        : '${root.path}${Platform.pathSeparator}';
    final contained = Platform.isWindows
        ? canonical.toLowerCase().startsWith(prefix.toLowerCase())
        : canonical.startsWith(prefix);
    if (!contained)
      throw const NativeLicenseFailure(
        'A dependency licence path is outside its bundle.',
      );
    return File(canonical);
  }
}
