import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:studio_windows/studio_windows.dart';

/// Packaged AOT tool; the installer runs this without a visible console.
/// It controls only the exact managed installation and never prints credentials.
Future<void> main(List<String> arguments) async {
  if (arguments.length == 1 && arguments.single == '--version') {
    stdout.writeln('studio-engine-maintenance-v1');
    return;
  }
  if (!Platform.isWindows ||
      arguments.length != 1 ||
      arguments.single != '--close-idle') {
    stderr.writeln('This Windows maintenance tool accepts --close-idle only.');
    exitCode = 64;
    return;
  }
  final local = Platform.environment['LOCALAPPDATA'];
  if (local == null || !p.isAbsolute(local)) {
    stderr.writeln('The current user application directory is unavailable.');
    exitCode = 1;
    return;
  }
  final root = p.join(local, 'MediaWorkspace', 'Capture', 'managed-engine');
  if (!await File(p.join(root, 'engine-credential.dpapi')).exists() ||
      !await File(
        p.join(root, 'obs-${ManagedObs.version}', 'bin', '64bit', 'obs64.exe'),
      ).exists()) {
    return;
  }
  ObsClient? client;
  try {
    final managed = ManagedObs(
      rootDirectory: root,
      launcherScript: p.join(
        p.dirname(Platform.resolvedExecutable),
        '..',
        '..',
        'windows-engine.ps1',
      ),
    );
    client = await managed.launch();
    await client.connect();
    if (!await managed.closeIfIdle(client)) {
      stderr.writeln(
        'OBS did not close. Check for a recording, stream or open dialog in OBS, then try again.',
      );
      exitCode = 2;
    }
  } catch (_) {
    stderr.writeln(
      'The recording engine could not be safely closed. No process was forcibly stopped.',
    );
    exitCode = 1;
  } finally {
    if (client != null) {
      try {
        await client.dispose();
      } catch (_) {
        exitCode = 1;
      }
    }
  }
}
