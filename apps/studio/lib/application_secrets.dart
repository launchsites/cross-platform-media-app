import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:studio_windows/studio_windows.dart';
import 'dart:convert';

/// Account credentials share the native credential boundary, never SQLite.
class ApplicationSecrets {
  ApplicationSecrets(Directory support)
    : _windows = WindowsDpapiSecretStore(
        Directory(p.join(support.path, 'account-secrets')),
      );

  final WindowsDpapiSecretStore _windows;
  static const _apple = MethodChannel('media_workspace/apple');
  String _key(String key) => 'account_${sha256.convert(utf8.encode(key))}';

  Future<String?> read(String key) async {
    final id = _key(key);
    if (Platform.isWindows) {
      return (await _windows.read(id))?['value'] as String?;
    }
    if (Platform.isIOS) {
      return _apple.invokeMethod<String>('secureRead', {'key': id});
    }
    throw UnsupportedError('Account credentials require Windows or iPadOS.');
  }

  Future<void> write(String key, String value) async {
    if (value.length > 1024 * 1024) {
      throw ArgumentError('This account credential is too large.');
    }
    final id = _key(key);
    if (Platform.isWindows) return _windows.write(id, {'value': value});
    if (Platform.isIOS) {
      return _apple.invokeMethod<void>('secureWrite', {
        'key': id,
        'value': value,
      });
    }
    throw UnsupportedError('Account credentials require Windows or iPadOS.');
  }

  Future<void> delete(String key) async {
    final id = _key(key);
    if (Platform.isWindows) return _windows.remove(id);
    if (Platform.isIOS) {
      return _apple.invokeMethod<void>('secureDelete', {'key': id});
    }
    throw UnsupportedError('Account credentials require Windows or iPadOS.');
  }
}
