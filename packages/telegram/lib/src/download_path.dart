import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:studio_storage/studio_storage.dart';

final _iosContainer = RegExp(
  r'^/var/mobile/Containers/Data/Application/'
  r'[a-fA-F0-9]{8}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{4}-[a-fA-F0-9]{12}(?=/)',
);

Future<File> checkedTelegramDownloadTarget(
  String path, {
  required bool isIOS,
}) async {
  final paths = isIOS ? p.posix : p.context;
  if (!paths.isAbsolute(path) || paths.split(path).contains('..')) {
    throw const ProviderFailure('Choose a local download destination.');
  }

  // iOS gives the app /var/mobile/... while /var links to /private/var.
  // Verify only the existing container, never resolve a caller-controlled tail.
  // Keep all writes, ownership checks and no-follow checks on the same spelling.
  final container = isIOS ? _iosContainer.firstMatch(path)?.group(0) : null;
  if (container != null) {
    if (await Directory(container).resolveSymbolicLinks() !=
        '/private$container') {
      throw const ProviderFailure(
        'The download container could not be verified.',
      );
    }
    path = '/private$path';
  }
  var ancestor = path;
  while (paths.dirname(ancestor) != ancestor) {
    if (FileSystemEntity.typeSync(ancestor, followLinks: false) ==
        FileSystemEntityType.link) {
      throw const ProviderFailure(
        'The download destination must not contain symbolic links.',
      );
    }
    ancestor = paths.dirname(ancestor);
  }
  return File(path);
}
