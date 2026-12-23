import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

/// Windows LocalSend only prepares a selection. The user reviews its contents
/// and chooses the receiving device in LocalSend. No upload or fallback shell.
///
/// Upstream installer and argv handling verified at localsend/localsend
/// c9c3e3fc01fbf96a835838b067a30f51787344bc
/// support/scripts/compile_windows_exe-inno.iss
/// app/lib/provider/selection/selected_sending_files_provider.dart
final class NearbySend {
  NearbySend._(this._folder, this._exe, this.files);
  final String _folder, _exe;
  final List<String> files;

  static Future<NearbySend?> prepare(String folder) async {
    if (!Platform.isWindows) return null;
    final executable = await _installed();
    if (executable == null) return null;
    final files = await exportFiles(folder);
    if (files.isEmpty ||
        executable.length +
                files.fold<int>(0, (total, f) => total + f.length + 3) >
            30000) {
      return null;
    }
    return NearbySend._(folder, executable, files);
  }

  static Future<String?> _installed() async {
    // No PATH or current-directory lookup. Only default Inno installation roots.
    for (final key in [
      'ProgramFiles',
      'ProgramW6432',
      'ProgramFiles(x86)',
      'LOCALAPPDATA',
    ]) {
      final base = Platform.environment[key];
      if (base == null || !RegExp(r'^[A-Za-z]:\\').hasMatch(base)) continue;
      final root = key == 'LOCALAPPDATA' ? p.join(base, 'Programs') : base;
      final dir = p.join(root, 'LocalSend');
      final app = p.join(dir, 'localsend_app.exe');
      try {
        if (!await _regular(dir, FileSystemEntityType.directory) ||
            !await _regular(app, FileSystemEntityType.file)) {
          continue;
        }
        if (p.equals(await File(app).resolveSymbolicLinks(), app)) return app;
      } on FileSystemException {
        continue;
      }
    }
    return null;
  }

  /// True means the external process started. Only LocalSend knows whether
  /// the user accepted or completed a transfer.
  Future<bool> open() async {
    if (!Platform.isWindows || await _installed() != _exe) return false;
    final now = await exportFiles(_folder);
    if (now.length != files.length) return false;
    for (var i = 0; i < now.length; i++) {
      if (now[i] != files[i]) return false;
    }
    try {
      await Process.start(
        _exe,
        files,
        workingDirectory: p.dirname(_exe),
        mode: ProcessStartMode.detached,
        runInShell: false,
      );
      return true;
    } on ProcessException {
      return false;
    }
  }

  static Future<bool> _regular(
    String path,
    FileSystemEntityType expected,
  ) async => await FileSystemEntity.type(path, followLinks: false) == expected;

  // Only accept a single filename component, even on a non-Windows test host.
  static String _child(String parent, Object? name) {
    if (name is! String ||
        name.isEmpty ||
        name.startsWith('.') ||
        name.endsWith('.') ||
        name.endsWith(' ') ||
        RegExp(r'[\\/:*?"<>|\x00-\x1f]').hasMatch(name)) {
      throw const FormatException();
    }
    return p.join(parent, name);
  }

  static Future<Map> _read(String path) async {
    if (!await _regular(path, FileSystemEntityType.file) ||
        await File(path).length() > 4000000) {
      throw const FormatException();
    }
    final json = jsonDecode(await File(path).readAsString());
    if (json is! Map || json['schemaVersion'] != 1) {
      throw const FormatException();
    }
    return json;
  }

  /// Never pass a folder to LocalSend. That would also select manifests,
  /// unrelated media and files subsequently copied into the directory.
  static Future<List<String>> exportFiles(
    String folder, {
    bool distinguishSessions = false,
  }) async {
    if (!p.isAbsolute(folder) || p.dirname(folder) == folder) return const [];
    try {
      if (!await _regular(folder, FileSystemEntityType.directory)) {
        return const [];
      }
      final root = await Directory(folder).resolveSymbolicLinks();
      final paths = <String>[];
      final names = <String>{};
      Future<void> add(String parent, Object? name, String suffix) async {
        final file = _child(parent, name);
        if (!file.toLowerCase().endsWith(suffix) ||
            paths.length >= 1000 ||
            !names.add(
              (distinguishSessions ? file : p.basename(file)).toLowerCase(),
            ) ||
            !await _regular(file, FileSystemEntityType.file) ||
            !p.equals(await File(file).resolveSymbolicLinks(), file) ||
            await File(file).length() == 0) {
          throw const FormatException();
        }
        paths.add(file);
      }

      Future<void> session(String path) async {
        if (!await _regular(path, FileSystemEntityType.directory) ||
            !p.equals(await Directory(path).resolveSymbolicLinks(), path)) {
          throw const FormatException();
        }
        final manifest = await _read(p.join(path, 'Recording Manifest.json'));
        final records = manifest['recordings'];
        if (records is! List || records.isEmpty) throw const FormatException();
        for (final record in records) {
          if (record is! Map || record['audioTracks'] is! List) {
            throw const FormatException();
          }
          await add(path, record['videoFile'], '.mp4');
          for (final track in record['audioTracks'] as List) {
            if (track is! Map) throw const FormatException();
            await add(path, track['file'], '.wav');
          }
        }
      }

      final batch = p.join(root, 'Sessions.json');
      if (await _regular(batch, FileSystemEntityType.file)) {
        final manifest = await _read(batch);
        final sessions = manifest['sessions'];
        if (manifest['kind'] != 'editingSessionCollection' ||
            sessions is! List ||
            sessions.length > 99) {
          throw const FormatException();
        }
        for (final item in sessions) {
          if (item is! Map) throw const FormatException();
          await session(_child(root, item['directory']));
        }
      } else if (p.basename(root).startsWith('Highlights ')) {
        // moment_render.dart creates a new folder of numbered MP4s only.
        final pattern = RegExp(r'^([1-9][0-9]*) - [a-zA-Z0-9 _-]{1,42}\.mp4$');
        final indexed = <int, String>{};
        await for (final item in Directory(root).list(followLinks: false)) {
          final name = p.basename(item.path);
          final match = pattern.firstMatch(name);
          if (match == null) continue;
          final number = int.tryParse(match[1]!);
          if (number == null ||
              indexed.containsKey(number) ||
              indexed.length >= 1000) {
            throw const FormatException();
          }
          indexed[number] = name;
        }
        for (var n = 1; n <= indexed.length; n++) {
          await add(root, indexed[n], '.mp4');
        }
        if (indexed.isNotEmpty &&
            await _regular(
              p.join(root, 'Voices.m4a'),
              FileSystemEntityType.file,
            )) {
          await add(root, 'Voices.m4a', '.m4a');
        }
      } else {
        await session(root);
      }
      return List.unmodifiable(paths);
    } on FileSystemException {
      return const [];
    } on FormatException {
      return const [];
    }
  }
}
