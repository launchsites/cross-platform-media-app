import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import 'storage_policy.dart';
import 'stream_import_service.dart'
    show ReplayLink, ImportProgress, ImportFailure;

typedef _Read = Int64 Function(Int32);
typedef _Download = Int64 Function(Pointer<Utf8>, Pointer<Utf8>);

String get _framework => p.join(
  p.dirname(Platform.resolvedExecutable),
  'Frameworks',
  'StudioReplay.framework',
  'StudioReplay',
);

int _worker(String url, String path) {
  final lib = DynamicLibrary.open(_framework);
  final run = lib
      .lookupFunction<_Download, int Function(Pointer<Utf8>, Pointer<Utf8>)>(
        'studio_replay',
      );
  final source = url.toNativeUtf8(), dest = path.toNativeUtf8();
  try {
    return run(source, dest);
  } finally {
    malloc.free(source);
    malloc.free(dest);
  }
}

/// Only the separately provisioned iPad build contains this framework. All
/// interpreter code is shipped with the app. UI and progress stay in Dart.
class EmbeddedReplay {
  static bool get available => Platform.isIOS && File(_framework).existsSync();
  void Function()? _stop;
  void pause() => _stop?.call();

  Future<DateTime?> download(
    ReplayLink link,
    File output,
    void Function(ImportProgress) emit, {
    Future<void> Function(int, void Function())? reserveBytes,
  }) async {
    const failure = ImportFailure(
      'We couldn’t download this replay. Try Studio on Windows or choose a saved MP4.',
    );
    if (!available) throw failure;
    final url = link.url, path = output.path;
    await output.parent.create(recursive: true);
    final lib = DynamicLibrary.open(_framework);
    final reserve = lib.lookupFunction<Int32 Function(), int Function()>(
      'studio_replay_reserve',
    );
    final stop = lib.lookupFunction<Void Function(), void Function()>(
      'studio_replay_pause',
    );
    final progress = lib.lookupFunction<_Read, int Function(int)>(
      'studio_replay_progress',
    );
    if (reserve() != 1) {
      throw const ImportFailure('Finish the current replay first.');
    }
    _stop = stop;
    Future<void>? checking;
    Object? spaceError;
    var pausedForSpace = false;
    var lastCount = -1;
    var largestTrack = 0;
    var previousTrack = 0;
    final poll = Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (checking != null || spaceError != null || pausedForSpace) return;
      final count = progress(0);
      final total = progress(1);
      if (reserveBytes != null &&
          count > 0 &&
          total != -2 &&
          (lastCount < 0 ||
              count < lastCount ||
              count - lastCount >= 128000000)) {
        if (count < lastCount) previousTrack = largestTrack;
        lastCount = count;
        if (total > largestTrack) largestTrack = total;
        final need =
            replayWorkingBytes(count, total, join: true) + previousTrack;
        checking =
            reserveBytes(need, () {
                  pausedForSpace = true;
                  stop();
                })
                .catchError((Object error) {
                  spaceError = error;
                  stop();
                })
                .whenComplete(() {
                  checking = null;
                });
      }
      if (progress(1) == -2) {
        emit(
          ImportProgress(
            'Joining picture and sound…',
            count <= 0 ? null : (count / 1000).clamp(0.0, 1.0),
          ),
        );
        return;
      }
      if (count < 1) return;
      final state = ImportProgress.parse(
        'studio|$count|${progress(1)}|NA|${progress(2)}',
      );
      if (state != null) emit(state);
    });
    try {
      final value = await Isolate.run(() => _worker(url, path));
      poll.cancel();
      await checking;
      if (spaceError != null) throw spaceError!;
      if (value == -1 && pausedForSpace) throw const ReplaySpacePause();
      if (value == -1) {
        throw const ImportFailure(
          'Download paused. Use the same link to continue.',
        );
      }
      if (value == -4) {
        throw const ImportFailure(
          'We couldn’t join the video and sound. Both downloads were kept. Check storage and try again.',
        );
      }
      if (value < 0 || !await output.exists()) throw failure;
      if (value >= 946684800 &&
          value <= DateTime.now().millisecondsSinceEpoch ~/ 1000) {
        return DateTime.fromMillisecondsSinceEpoch(value * 1000, isUtc: true);
      }
      return null;
    } finally {
      poll.cancel();
      _stop = null;
    }
  }
}

final class ReplaySpacePause implements Exception {
  const ReplaySpacePause();
}
