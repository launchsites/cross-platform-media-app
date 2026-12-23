import 'dart:io';

/// Windows may expose the final filename during a rename before the handle
/// that denies sharing has closed. Retry only sharing and lock violations.
/// One permanently locked file must not stall the rest of the recovery scan.
Future<List<int>> readManifestFile(File file, {required bool windows}) async {
  const limit = 2 * 1024 * 1024;
  for (var attempt = 0; ; attempt++) {
    try {
      if (await FileSystemEntity.type(file.path, followLinks: false) !=
          FileSystemEntityType.file) {
        throw const FormatException('Expected a local recording manifest.');
      }
      if (await file.length() > limit) {
        throw const FormatException('Recording manifest is too large.');
      }
      final bytes = await file.readAsBytes();
      if (bytes.length > limit) {
        throw const FormatException('Recording manifest is too large.');
      }
      return bytes;
    } on FileSystemException catch (error) {
      if (!windows ||
          !{32, 33}.contains(error.osError?.errorCode) ||
          attempt >= 5) {
        rethrow;
      }
      await Future<void>.delayed(Duration(milliseconds: 20 << attempt));
    }
  }
}
