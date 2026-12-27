import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:studio_storage/studio_storage.dart';

/// Keep full content verification off the UI isolate, including revalidation.
Future<String> cleanupDigest(File file) async {
  if (Platform.isIOS || Platform.isMacOS) {
    final path = file.path;
    final result = await Isolate.run(() => appleFileDigest(path));
    if (result != null) return result;
  }
  return sha256File(file);
}

String? appleFileDigest(String path) {
  final lib = DynamicLibrary.process();
  if (![
    'Init',
    'Update',
    'Final',
  ].every((name) => lib.providesSymbol('CC_SHA256_$name'))) {
    return null;
  }
  final init = lib
      .lookupFunction<
        Int32 Function(Pointer<Uint32>),
        int Function(Pointer<Uint32>)
      >('CC_SHA256_Init');
  final update = lib
      .lookupFunction<
        Int32 Function(Pointer<Uint32>, Pointer<Uint8>, Uint32),
        int Function(Pointer<Uint32>, Pointer<Uint8>, int)
      >('CC_SHA256_Update');
  final finish = lib
      .lookupFunction<
        Int32 Function(Pointer<Uint8>, Pointer<Uint32>),
        int Function(Pointer<Uint8>, Pointer<Uint32>)
      >('CC_SHA256_Final');
  return using((arena) {
    // CommonDigest.h CC_SHA256_CTX has count[2], hash[8], wbuf[16].
    final ctx = arena<Uint32>(26);
    const size = 1024 * 1024;
    final buffer = arena<Uint8>(size);
    final bytes = buffer.asTypedList(size);
    if (init(ctx) != 1) return null;
    final input = File(path).openSync();
    try {
      while (true) {
        final count = input.readIntoSync(bytes);
        if (count == 0) break;
        if (update(ctx, buffer, count) != 1) return null;
      }
      if (finish(buffer, ctx) != 1) return null;
      return bytes
          .take(32)
          .map((b) => b.toRadixString(16).padLeft(2, '0'))
          .join();
    } finally {
      input.closeSync();
    }
  });
}
