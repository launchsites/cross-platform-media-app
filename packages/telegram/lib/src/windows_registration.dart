import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

/// An optional distributor registration, never a user session or login.
final class WindowsTelegramRegistration {
  const WindowsTelegramRegistration._(this.apiId, this.apiHash);
  final int apiId;
  final String apiHash;

  static WindowsTelegramRegistration? load() {
    if (!Platform.isWindows ||
        const bool.hasEnvironment('TELEGRAM_API_ID') ||
        const bool.hasEnvironment('TELEGRAM_API_HASH')) {
      return null;
    }
    return registrationBeside(Platform.resolvedExecutable);
  }
}

// Windows reports some reparse points as ordinary directories. Check the
// reparse attribute on every component, including the executable's ancestors.
final _attributes = DynamicLibrary.open('kernel32.dll')
    .lookupFunction<
      Uint32 Function(Pointer<Utf16>),
      int Function(Pointer<Utf16>)
    >('GetFileAttributesW');

bool _ordinary(String path, FileSystemEntityType expected) {
  if (FileSystemEntity.typeSync(path, followLinks: false) != expected) {
    return false;
  }
  if (!Platform.isWindows) return true;
  final name = path.toNativeUtf16();
  try {
    final flags = _attributes(name);
    return flags != 0xffffffff && flags & 0x400 == 0;
  } finally {
    malloc.free(name);
  }
}

// Shared with the native loader so the fallback cannot enable a different
// TDLib path. No current directory, PATH or user setting is consulted.
String? packagedTdlibPath(String executable) {
  if (!p.isAbsolute(executable) ||
      p.normalize(executable) != executable ||
      (Platform.isWindows && !RegExp(r'^[a-zA-Z]:\\').hasMatch(executable))) {
    return null;
  }
  final base = p.dirname(executable);
  final td = p.join(base, 'tools', 'tdlib');
  final components = p.split(td);
  var dir = components.first;
  for (final component in components.skip(1)) {
    dir = p.join(dir, component);
    if (!_ordinary(dir, FileSystemEntityType.directory)) return null;
  }
  final dll = p.join(td, 'tdjson.dll');
  if (!_ordinary(executable, FileSystemEntityType.file) ||
      !_ordinary(dll, FileSystemEntityType.file) ||
      File(dll).lengthSync() == 0) {
    return null;
  }
  return dll;
}

// Internal entry for isolated package-layout fixtures. The app uses load().
WindowsTelegramRegistration? registrationBeside(String executable) {
  try {
    final dll = packagedTdlibPath(executable);
    if (dll == null) return null;
    final path = p.join(p.dirname(dll), 'studio-registration.json');
    if (!_ordinary(path, FileSystemEntityType.file)) return null;
    final handle = File(path).openSync();
    late final String text;
    try {
      final length = handle.lengthSync();
      if (length < 1 || length > 1024) return null;
      final bytes = handle.readSync(length + 1);
      if (bytes.length != length) return null;
      text = utf8.decode(bytes);
    } finally {
      handle.closeSync();
    }
    // JSON decoders commonly keep the last duplicate key. These two fields
    // require no escapes, so only literal, unique key names are accepted.
    if (text.contains('\\') ||
        RegExp(r'"TELEGRAM_API_(ID|HASH)"\s*:').allMatches(text).length != 2) {
      return null;
    }
    final data = jsonDecode(text);
    if (data is! Map || data.length != 2) return null;
    final id = data['TELEGRAM_API_ID'], hash = data['TELEGRAM_API_HASH'];
    if ((id is! String && id is! int) ||
        !RegExp(r'^[1-9][0-9]{0,9}$').hasMatch('$id') ||
        hash is! String ||
        !RegExp(r'^[a-fA-F0-9]{32}$').hasMatch(hash)) {
      return null;
    }
    final number = int.parse('$id');
    return number <= 2147483647
        ? WindowsTelegramRegistration._(number, hash)
        : null;
  } catch (_) {
    // Parsing and I/O errors may contain registration values or local paths.
    return null;
  }
}
