import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;
import 'package:studio_platform_bridge/studio_platform_bridge.dart';
import 'package:studio_windows/studio_windows.dart';

typedef NativeLicenseLoader = Future<List<NativeLicenseNotice>> Function();

/// About can show a repair message if the installation's real notices are absent.
/// Missing notices are not replaced by invented or abbreviated licence content.
final nativeLicenseLoadError = ValueNotifier<String?>(null);
bool _registered = false;

/// Register once after the Flutter binding is initialized. Texts are read lazily
/// when the standard licence page requests them; no capture permission is needed.
void registerNativeLicenses({NativeLicenseLoader? loader}) {
  if (_registered) return;
  _registered = true;
  LicenseRegistry.addLicense(() => collectNativeLicenses(loader: loader));
}

Stream<LicenseEntry> collectNativeLicenses({
  NativeLicenseLoader? loader,
}) async* {
  try {
    final notices = await (loader ?? _loadInstalledNotices)();
    nativeLicenseLoadError.value = null;
    final seen = <(String, String)>{};
    for (final notice in notices) {
      if (seen.add((notice.packageName, notice.text))) {
        yield LicenseEntryWithLineBreaks([notice.packageName], notice.text);
      }
    }
  } catch (_) {
    // Never log raw file-system errors containing private installation paths.
    nativeLicenseLoadError.value =
        'Native dependency notices could not be loaded. This installation needs repair.';
  }
}

Future<List<NativeLicenseNotice>> _loadInstalledNotices() async {
  if (Platform.isIOS) return NativeLicenseReader.apple();
  if (Platform.isWindows) {
    final base = Platform.environment['LOCALAPPDATA'];
    return NativeLicenseReader.windows(
      File(Platform.resolvedExecutable).parent,
      managedObsDirectory: base == null || base.isEmpty
          ? null
          : Directory(
              p.join(
                base,
                'MediaWorkspace',
                'Capture',
                'managed-engine',
                'obs-${ManagedObs.version}',
              ),
            ),
    );
  }
  // Host tooling platforms are not product builds and have no native payload.
  return const [];
}
