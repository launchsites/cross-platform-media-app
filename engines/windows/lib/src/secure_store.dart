import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';
import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

abstract interface class EngineSecretStore {
  Future<void> write(String id, Map<String, dynamic> value);
  Future<Map<String, dynamic>?> read(String id);
  Future<void> remove(String id);
}

final class _DataBlob extends Struct {
  @Uint32()
  external int size;
  external Pointer<Uint8> data;
}

typedef _ProtectNative =
    Int32 Function(
      Pointer<_DataBlob>,
      Pointer<Utf16>,
      Pointer<_DataBlob>,
      Pointer<Void>,
      Pointer<Void>,
      Uint32,
      Pointer<_DataBlob>,
    );
typedef _ProtectDart =
    int Function(
      Pointer<_DataBlob>,
      Pointer<Utf16>,
      Pointer<_DataBlob>,
      Pointer<Void>,
      Pointer<Void>,
      int,
      Pointer<_DataBlob>,
    );

/// Windows user-scoped DPAPI, with UI forbidden. No key/session in plaintext files.
/// Store under the ACL-protected application support directory, never in media.
class WindowsDpapiSecretStore implements EngineSecretStore {
  final Directory directory;
  WindowsDpapiSecretStore(this.directory);
  File _file(String id) {
    if (!RegExp(r'^[a-zA-Z0-9_-]{1,80}$').hasMatch(id))
      throw ArgumentError('Invalid credential identifier.');
    return File(p.join(directory.path, '$id.dpapi'));
  }

  Uint8List _crypt(Uint8List input, {required bool encrypt}) {
    if (!Platform.isWindows)
      throw UnsupportedError('Windows credentials require DPAPI.');
    if (input.length > 1024 * 1024)
      throw ArgumentError('Credential data is too large.');
    final crypt = DynamicLibrary.open('crypt32.dll');
    final kernel = DynamicLibrary.open('kernel32.dll');
    final localFree = kernel
        .lookupFunction<
          Pointer<Void> Function(Pointer<Void>),
          Pointer<Void> Function(Pointer<Void>)
        >('LocalFree');
    final source = calloc<_DataBlob>();
    final result = calloc<_DataBlob>();
    source.ref.size = input.length;
    source.ref.data = calloc<Uint8>(input.length);
    source.ref.data.asTypedList(input.length).setAll(0, input);
    try {
      int success;
      if (encrypt) {
        success = crypt.lookupFunction<_ProtectNative, _ProtectDart>(
          'CryptProtectData',
        )(source, nullptr, nullptr, nullptr, nullptr, 1, result);
      } else {
        // ppszDataDescr is an optional out pointer; null is documented as allowed.
        final unprotect = crypt
            .lookupFunction<
              Int32 Function(
                Pointer<_DataBlob>,
                Pointer<Pointer<Utf16>>,
                Pointer<_DataBlob>,
                Pointer<Void>,
                Pointer<Void>,
                Uint32,
                Pointer<_DataBlob>,
              ),
              int Function(
                Pointer<_DataBlob>,
                Pointer<Pointer<Utf16>>,
                Pointer<_DataBlob>,
                Pointer<Void>,
                Pointer<Void>,
                int,
                Pointer<_DataBlob>,
              )
            >('CryptUnprotectData');
        success = unprotect(
          source,
          nullptr,
          nullptr,
          nullptr,
          nullptr,
          1,
          result,
        );
      }
      if (success == 0)
        throw StateError(
          'Windows could not access this account’s protected streaming credential.',
        );
      return Uint8List.fromList(result.ref.data.asTypedList(result.ref.size));
    } finally {
      source.ref.data.asTypedList(input.length).fillRange(0, input.length, 0);
      calloc.free(source.ref.data);
      calloc.free(source);
      if (result.ref.data.address != 0) localFree(result.ref.data.cast<Void>());
      calloc.free(result);
    }
  }

  @override
  Future<void> write(String id, Map<String, dynamic> value) async {
    final target = _file(id);
    await directory.create(recursive: true);
    final encrypted = _crypt(
      Uint8List.fromList(utf8.encode(jsonEncode(value))),
      encrypt: true,
    );
    final next = File('${target.path}.next');
    await next.writeAsBytes(encrypted, flush: true);
    await next.rename(target.path);
  }

  @override
  Future<Map<String, dynamic>?> read(String id) async {
    final target = _file(id);
    if (!await target.exists()) return null;
    if (await target.length() > 1024 * 1024)
      throw const FormatException('Invalid protected credential file.');
    final plaintext = _crypt(await target.readAsBytes(), encrypt: false);
    try {
      return jsonDecode(utf8.decode(plaintext)) as Map<String, dynamic>;
    } finally {
      plaintext.fillRange(0, plaintext.length, 0);
    }
  }

  @override
  Future<void> remove(String id) async {
    final file = _file(id);
    if (await file.exists()) await file.delete();
  }
}
