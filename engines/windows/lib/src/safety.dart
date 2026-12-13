import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;
import 'package:ffi/ffi.dart';
import 'obs_client.dart';

class DiskCapacity {
  final int availableBytes, totalBytes;
  const DiskCapacity(this.availableBytes, this.totalBytes);
}

abstract interface class RecordingDiskProbe {
  Future<DiskCapacity> capacity(Directory directory);
}

class WindowsRecordingDiskProbe implements RecordingDiskProbe {
  @override
  Future<DiskCapacity> capacity(Directory directory) async {
    if (!Platform.isWindows)
      throw UnsupportedError('Windows disk monitoring requires Windows.');
    final query = DynamicLibrary.open('kernel32.dll')
        .lookupFunction<
          Int32 Function(
            Pointer<Utf16>,
            Pointer<Uint64>,
            Pointer<Uint64>,
            Pointer<Uint64>,
          ),
          int Function(
            Pointer<Utf16>,
            Pointer<Uint64>,
            Pointer<Uint64>,
            Pointer<Uint64>,
          )
        >('GetDiskFreeSpaceExW');
    final path = directory.absolute.path.toNativeUtf16();
    final available = calloc<Uint64>(),
        total = calloc<Uint64>(),
        free = calloc<Uint64>();
    try {
      if (query(path, available, total, free) == 0)
        throw const FileSystemException('Recording storage is unavailable.');
      return DiskCapacity(available.value, total.value);
    } finally {
      malloc.free(path);
      calloc.free(available);
      calloc.free(total);
      calloc.free(free);
    }
  }
}

class ObsCaptureHealth {
  final int availableBytes, reserveBytes;
  final double cpuPercent, memoryMegabytes, framesPerSecond, renderMilliseconds;
  final int renderSkippedFrames,
      renderTotalFrames,
      outputSkippedFrames,
      outputTotalFrames;
  final double? estimatedSecondsRemaining;
  const ObsCaptureHealth({
    required this.availableBytes,
    required this.reserveBytes,
    required this.cpuPercent,
    required this.memoryMegabytes,
    required this.framesPerSecond,
    required this.renderMilliseconds,
    required this.renderSkippedFrames,
    required this.renderTotalFrames,
    required this.outputSkippedFrames,
    required this.outputTotalFrames,
    this.estimatedSecondsRemaining,
  });
  Map<String, dynamic> toJson() => {
    'availableBytes': availableBytes,
    'reserveBytes': reserveBytes,
    'cpuPercent': cpuPercent,
    'memoryMegabytes': memoryMegabytes,
    'framesPerSecond': framesPerSecond,
    'renderMilliseconds': renderMilliseconds,
    'renderSkippedFrames': renderSkippedFrames,
    'renderTotalFrames': renderTotalFrames,
    'outputSkippedFrames': outputSkippedFrames,
    'outputTotalFrames': outputTotalFrames,
    'estimatedSecondsRemaining': estimatedSecondsRemaining,
  };
}

/// Recording-only protection. Low disk space never stops an independent stream.
/// Storage estimates use measured output bytes, not invented bitrate progress.
class ObsRecordingSafety {
  final ObsClient client;
  Directory directory;
  final RecordingDiskProbe disk;
  final void Function(Object error) onError;
  final int minimumReserveBytes;
  final _health = StreamController<ObsCaptureHealth>.broadcast();
  Timer? _timer;
  bool _busy = false, _disposed = false, _warnedSpace = false;
  int _lastWarningMs = -60000;
  final Stopwatch _clock = Stopwatch()..start();
  int? _previousSkipped, _previousTotal;
  ObsCaptureHealth? latest;
  ObsRecordingSafety(
    this.client, {
    required this.directory,
    required this.onError,
    RecordingDiskProbe? disk,
    this.minimumReserveBytes = 536870912,
  }) : disk = disk ?? WindowsRecordingDiskProbe() {
    if (minimumReserveBytes < 128 * 1024 * 1024)
      throw ArgumentError('Finalisation reserve must be at least128MiB.');
  }
  Stream<ObsCaptureHealth> get states => _health.stream;
  Future<void> changeRecordingDirectory(Directory next) async {
    await client.connect();
    final state = await client.refreshState();
    if (state.recording || state.streaming)
      throw const ObsException(
        'Stop capture before changing recording storage monitoring.',
      );
    if (!next.isAbsolute)
      throw ArgumentError('Choose an absolute recording folder.');
    final resolved = Directory(await next.resolveSymbolicLinks());
    await disk.capacity(resolved);
    directory = resolved;
    _warnedSpace = false;
  }

  Future<void> ensureCapacity() async {
    final capacity = await disk.capacity(directory);
    if (capacity.availableBytes < minimumReserveBytes * 2) {
      throw const ObsException(
        'There is not enough free space to start safely. Free some storage or choose another recording folder.',
      );
    }
  }

  Future<void> start() async {
    if (_disposed) throw StateError('Capture monitor is disposed.');
    _timer ??= Timer.periodic(const Duration(seconds: 2), (_) {
      unawaited(sample());
    });
    await sample();
  }

  Future<void> sample() async {
    if (_busy || _disposed || !client.connected) return;
    _busy = true;
    try {
      final state = await client.refreshState();
      final capacity = await disk.capacity(directory);
      final stats = await client.request('GetStats');
      final average = state.recording && state.recordingMilliseconds > 3000
          ? state.recordingBytes * 1000 / state.recordingMilliseconds
          : 0.0;
      final reserve = math.max(
        minimumReserveBytes,
        math.min(4 * 1024 * 1024 * 1024, (average * 30).ceil()),
      );
      latest = ObsCaptureHealth(
        availableBytes: capacity.availableBytes,
        reserveBytes: reserve,
        cpuPercent: (stats['cpuUsage'] as num).toDouble(),
        memoryMegabytes: (stats['memoryUsage'] as num).toDouble(),
        framesPerSecond: (stats['activeFps'] as num).toDouble(),
        renderMilliseconds: (stats['averageFrameRenderTime'] as num).toDouble(),
        renderSkippedFrames: (stats['renderSkippedFrames'] as num).toInt(),
        renderTotalFrames: (stats['renderTotalFrames'] as num).toInt(),
        outputSkippedFrames: (stats['outputSkippedFrames'] as num).toInt(),
        outputTotalFrames: (stats['outputTotalFrames'] as num).toInt(),
        estimatedSecondsRemaining: average > 0
            ? math.max(0, capacity.availableBytes - reserve) / average
            : null,
      );
      if (!_disposed) _health.add(latest!);
      if (capacity.availableBytes <= reserve && state.recording) {
        await client.stopRecording();
        onError(
          const ObsException(
            'Storage is nearly full. Finishing your recording safely. Completed footage has been kept.',
          ),
        );
      } else if (capacity.availableBytes < reserve * 3 && !_warnedSpace) {
        _warnedSpace = true;
        onError(
          const ObsException(
            'Recording storage is running low. Free storage or stop recording soon.',
          ),
        );
      } else if (capacity.availableBytes >= reserve * 4) {
        _warnedSpace = false;
      }
      final skipped = latest!.outputSkippedFrames,
          total = latest!.outputTotalFrames;
      if (_previousTotal != null &&
          total > _previousTotal! + 30 &&
          _previousSkipped != null &&
          (skipped - _previousSkipped!) / (total - _previousTotal!) > 0.02 &&
          _clock.elapsedMilliseconds - _lastWarningMs > 30000) {
        _lastWarningMs = _clock.elapsedMilliseconds;
        onError(
          const ObsException(
            'The encoder is dropping frames. Choose a lower recording quality after stopping, or reduce game graphics load.',
          ),
        );
      }
      _previousSkipped = skipped;
      _previousTotal = total;
    } catch (error) {
      // A disappeared recording drive is a reason to finalise, never to switch
      // into an unrelated folder or erase existing footage.
      if (error is FileSystemException) {
        try {
          if ((await client.refreshState()).recording)
            await client.stopRecording();
        } catch (_) {
          /* Preserve original error. */
        }
      }
      onError(error);
    } finally {
      _busy = false;
    }
  }

  Future<void> dispose() async {
    _disposed = true;
    _timer?.cancel();
    await _health.close();
  }
}
