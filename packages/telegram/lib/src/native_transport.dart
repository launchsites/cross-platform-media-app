import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

/// JSON requests/responses in TDLib receive order. Implementations used in tests
/// must be explicitly test-only; production opens the actual native library.
abstract interface class TdJsonTransport {
  Stream<Map<String, Object?>> get messages;
  void send(Map<String, Object?> request);
  Future<void> close();
}

final class TdNativeUnavailable implements Exception {
  const TdNativeUnavailable(this.message);
  final String message;
  @override
  String toString() => message;
}

final class TdTransportFailure implements Exception {
  const TdTransportFailure(this.message);
  final String message;
  @override
  String toString() => message;
}

typedef _CreateNative = Pointer<Void> Function();
typedef _CreateDart = Pointer<Void> Function();
typedef _SendNative = Void Function(Pointer<Void>, Pointer<Utf8>);
typedef _SendDart = void Function(Pointer<Void>, Pointer<Utf8>);
typedef _ReceiveNative = Pointer<Utf8> Function(Pointer<Void>, Double);
typedef _ReceiveDart = Pointer<Utf8> Function(Pointer<Void>, double);
typedef _ExecuteNative = Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>);
typedef _ExecuteDart = Pointer<Utf8> Function(Pointer<Void>, Pointer<Utf8>);
typedef _DestroyNative = Void Function(Pointer<Void>);
typedef _DestroyDart = void Function(Pointer<Void>);

/// Actual TDLib 1.8.71 JSON C ABI, pinned to
/// d18edaa2992e9caf2968d44b5fb8bec52ebd1e66. The legacy per-client ABI remains
/// supported in this revision; it is scheduled for removal in TDLib 2.0.
///
/// TDLib owns receive buffers. They are copied before the next receive call and
/// never freed by Dart. Only request allocations belong to Dart and are freed.
final class NativeTdJsonTransport implements TdJsonTransport {
  NativeTdJsonTransport._(
    this._client,
    this._send,
    this._receive,
    this._destroy,
  ) {
    _timer = Timer.periodic(const Duration(milliseconds: 30), (_) => _poll());
  }

  static const upstreamRevision = 'd18edaa2992e9caf2968d44b5fb8bec52ebd1e66';
  static const upstreamVersion = '1.8.71';
  static const maximumResponseBytes = 16 * 1024 * 1024;
  static const maximumRequestBytes = 2 * 1024 * 1024;

  /// iPadOS resolves the statically linked library from this process. Windows
  /// looks only beside the executable, under tools/tdlib, never on the current
  /// working directory/PATH. An explicitly supplied absolute library path also
  /// enables native-library development checks on other hosts.
  static Future<NativeTdJsonTransport> open({String? libraryPath}) async {
    DynamicLibrary library;
    try {
      if (libraryPath != null) {
        final file = File(libraryPath);
        if (!file.isAbsolute ||
            FileSystemEntity.typeSync(libraryPath, followLinks: false) !=
                FileSystemEntityType.file) {
          throw const TdNativeUnavailable(
            'The Telegram native library is missing. Install the complete application package.',
          );
        }
        library = DynamicLibrary.open(file.path);
      } else if (Platform.isIOS) {
        library = DynamicLibrary.process();
      } else if (Platform.isWindows) {
        final base = File(Platform.resolvedExecutable).parent.path;
        final path =
            '$base${Platform.pathSeparator}tools${Platform.pathSeparator}tdlib${Platform.pathSeparator}tdjson.dll';
        if (FileSystemEntity.typeSync(path, followLinks: false) !=
            FileSystemEntityType.file) {
          throw const TdNativeUnavailable(
            'Telegram support is not installed. Install the application package containing TDLib.',
          );
        }
        library = DynamicLibrary.open(path);
      } else {
        throw const TdNativeUnavailable(
          'Telegram native support requires the Windows or iPad application, or an explicit development library.',
        );
      }
      final create = library.lookupFunction<_CreateNative, _CreateDart>(
        'td_json_client_create',
      );
      final send = library.lookupFunction<_SendNative, _SendDart>(
        'td_json_client_send',
      );
      final receive = library.lookupFunction<_ReceiveNative, _ReceiveDart>(
        'td_json_client_receive',
      );
      final execute = library.lookupFunction<_ExecuteNative, _ExecuteDart>(
        'td_json_client_execute',
      );
      final destroy = library.lookupFunction<_DestroyNative, _DestroyDart>(
        'td_json_client_destroy',
      );
      // These documented synchronous requests disable both file/stderr logs.
      // Native diagnostics must never expose phone numbers, codes or sessions.
      for (final command in <Map<String, Object?>>[
        {
          '@type': 'setLogStream',
          'log_stream': {'@type': 'logStreamEmpty'},
        },
        {'@type': 'setLogVerbosityLevel', 'new_verbosity_level': 0},
      ]) {
        final request = jsonEncode(command).toNativeUtf8();
        try {
          final response = execute(nullptr, request);
          if (response == nullptr || _decode(response)['@type'] != 'ok') {
            throw const TdNativeUnavailable(
              'Telegram could not initialize secure native logging.',
            );
          }
        } finally {
          calloc.free(request);
        }
      }
      // These are the two options explicitly documented as synchronous before
      // authorization. Refuse an unrelated system TDLib or untested update.
      for (final expectation in {
        'version': upstreamVersion,
        'commit_hash': upstreamRevision,
      }.entries) {
        final request = jsonEncode({
          '@type': 'getOption',
          'name': expectation.key,
        }).toNativeUtf8();
        try {
          final response = execute(nullptr, request);
          final result = response == nullptr ? null : _decode(response);
          if (result?['@type'] != 'optionValueString' ||
              result?['value'] != expectation.value) {
            throw const TdNativeUnavailable(
              'The Telegram native library is not the tested application version. Reinstall the complete application package.',
            );
          }
        } finally {
          calloc.free(request);
        }
      }
      final client = create();
      if (client == nullptr) {
        throw const TdNativeUnavailable(
          'Telegram could not create a local client. Restart the application.',
        );
      }
      return NativeTdJsonTransport._(client, send, receive, destroy);
    } on TdNativeUnavailable {
      rethrow;
    } catch (_) {
      // Library loader errors can reveal local paths; never expose them through
      // account flows or diagnostic exports.
      throw const TdNativeUnavailable(
        'Telegram native support could not be loaded. Install a complete compatible application package.',
      );
    }
  }

  final Pointer<Void> _client;
  final _SendDart _send;
  final _ReceiveDart _receive;
  final _DestroyDart _destroy;
  final _messages = StreamController<Map<String, Object?>>.broadcast(
    sync: true,
  );
  final _nativeClosed = Completer<void>();
  Timer? _timer;
  Future<void>? _closeFuture;
  bool _closing = false, _destroyed = false, _polling = false;

  @override
  Stream<Map<String, Object?>> get messages => _messages.stream;

  @override
  void send(Map<String, Object?> request) {
    if (_closing || _destroyed) {
      throw const TdTransportFailure(
        'The Telegram client has closed. Reconnect your account.',
      );
    }
    _sendRequest(request);
  }

  void _sendRequest(Map<String, Object?> request) {
    late final String encoded;
    try {
      encoded = jsonEncode(request);
      if (utf8.encode(encoded).length > maximumRequestBytes) {
        throw const TdTransportFailure('The Telegram request is too large.');
      }
    } on TdTransportFailure {
      rethrow;
    } catch (_) {
      throw const TdTransportFailure('The Telegram request is invalid.');
    }
    final allocation = encoded.toNativeUtf8();
    try {
      _send(_client, allocation);
    } finally {
      calloc.free(allocation);
    }
  }

  void _poll() {
    if (_destroyed || _polling) return;
    _polling = true;
    try {
      // Always timeout zero. Work per tick is bounded to avoid an unbounded
      // native update burst monopolizing the Flutter isolate.
      for (var i = 0; i < 64 && !_destroyed; i++) {
        final response = _receive(_client, 0);
        if (response == nullptr) break;
        final message = _decode(response);
        final authorization = message['authorization_state'];
        if (message['@type'] == 'updateAuthorizationState' &&
            authorization is Map &&
            authorization['@type'] == 'authorizationStateClosed' &&
            !_nativeClosed.isCompleted) {
          _nativeClosed.complete();
        }
        _messages.add(message);
      }
    } catch (_) {
      if (!_messages.isClosed) {
        _messages.addError(
          const TdTransportFailure(
            'Telegram returned an invalid native response. Reconnect your account.',
          ),
        );
      }
    } finally {
      _polling = false;
    }
  }

  static Map<String, Object?> _decode(Pointer<Utf8> response) {
    final bytes = response.cast<Uint8>();
    var length = 0;
    while (length < maximumResponseBytes && bytes[length] != 0) {
      length++;
    }
    if (length == maximumResponseBytes) {
      throw const TdTransportFailure(
        'Telegram returned an oversized response.',
      );
    }
    final value = jsonDecode(response.toDartString(length: length));
    if (value is! Map<String, dynamic> || value['@type'] is! String) {
      throw const TdTransportFailure('Telegram returned an invalid response.');
    }
    return Map<String, Object?>.from(value);
  }

  @override
  Future<void> close() => _closeFuture ??= _close();

  Future<void> _close() async {
    if (_destroyed) return;
    _closing = true;
    try {
      if (!_nativeClosed.isCompleted) {
        _sendRequest({'@type': 'close'});
        await _nativeClosed.future.timeout(const Duration(seconds: 15));
      }
    } on TimeoutException {
      // Destroy is TDLib's supported lifetime finalizer even when an update
      // could not be observed. No account logout/session deletion is performed.
    } finally {
      _timer?.cancel();
      _timer = null;
      _destroyed = true;
      _destroy(_client);
      await _messages.close();
    }
  }
}
