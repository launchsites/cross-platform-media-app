import 'dart:io';

import 'package:path/path.dart' as p;

/// Windows qualification prepends the verified native tools to PATH.
/// Flutter's test runner has no installed Studio tools beside its executable.
/// Use actual paths for both the recording preflight and child processes.
String fixtureMediaTool(String name) {
  if (!Platform.isWindows) return name;
  for (final folder in (Platform.environment['PATH'] ?? '').split(';')) {
    if (!p.isAbsolute(folder)) continue;
    final file = File(p.join(folder, '$name.exe'));
    if (file.existsSync()) return file.path;
  }
  throw StateError('Missing Windows fixture tool $name.exe on PATH');
}
