import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'provider.dart';
import 'transfer_database.dart';
import 'transfer_controls.dart';

/// Foreground transfer worker. start() is explicit so construction never shares
/// user media. The app must check workspace/destination/opt-in before enqueueing.
final class TransferQueue {
  TransferQueue({
    required this.database,
    required this.providers,
    this.concurrency = 1,
    this.maximumAttempts = 6,
    this.baseRetryDelay = const Duration(seconds: 2),
    this.maximumPendingJobs = 512,
    this.localPathForIO,
    this.automaticUploadLimit,
    int? bytesPerSecond,
  }) {
    _automaticUploads.configure(
      bytesPerSecond == null ? automaticUploadLimit : null,
    );
    _userBytesPerSecond = bytesPerSecond;
    _bandwidth.configure(bytesPerSecond);
    if (maximumPendingJobs < 1 || maximumPendingJobs > 100000) {
      throw ArgumentError.value(maximumPendingJobs, 'maximumPendingJobs');
    }
    if (concurrency < 1 || concurrency > 3) {
      throw ArgumentError.value(
        concurrency,
        'concurrency',
        'Must be between 1 and 3',
      );
    }
    if (maximumAttempts < 1 || baseRetryDelay.isNegative) {
      throw ArgumentError('Invalid retry configuration');
    }
  }
  final TransferDatabase database;
  final String Function(String)? localPathForIO;
  final Map<String, StorageProvider> providers;
  final int concurrency;
  final int maximumAttempts;
  final Duration baseRetryDelay;
  final int maximumPendingJobs;
  final int? automaticUploadLimit;
  final _automaticUploads = TransferBandwidthLimiter();
  final TransferBandwidthLimiter _bandwidth = TransferBandwidthLimiter();
  int? _userBytesPerSecond;
  int? _networkBytesPerSecond;
  bool _foreground = true, _networkAvailable = true;
  bool _streaming = false, _congested = false;
  int? get bytesPerSecond => _bandwidth.bytesPerSecond;
  TransferHoldReason? get holdReason {
    if (!_started) return TransferHoldReason.userPaused;
    if (!_foreground) return TransferHoldReason.appInactive;
    if (!_networkAvailable) return TransferHoldReason.noNetwork;
    if (_congested) return TransferHoldReason.networkCongestion;
    if (_streaming && bytesPerSecond == null)
      return TransferHoldReason.streamPriority;
    return null;
  }

  final _changes = StreamController<List<TransferJob>>.broadcast();
  final Map<String, CancellationToken> _active = {};
  final Map<String, Stopwatch> _progressClocks = {};
  final Set<Future<void>> _workers = {};
  final Map<String, int> _providerAvailabilityVersions = {};
  Timer? _retryTimer;
  bool _started = false;
  bool _closed = false;
  Stream<List<TransferJob>> get changes => _changes.stream;
  List<TransferJob> get jobs => database.list();
  static const progressFreshness = Duration(seconds: 5);

  /// Measures movement within the current attempt. Repeated provider reports
  /// and bytes already present when resuming never restart this clock.
  Duration? timeSinceLastMeasuredProgress(String id) =>
      _progressClocks[id]?.elapsed;

  TransferJob enqueueUpload({
    required String providerId,
    required String sourcePath,
    required String remoteKey,
    String? id,
    Map<String, Object?> metadata = const {},
  }) => _enqueue(
    providerId,
    TransferDirection.upload,
    sourcePath,
    remoteKey,
    id,
    metadata,
  );
  TransferJob enqueueDownload({
    required String providerId,
    required String remoteKey,
    required String destinationPath,
    String? id,
    RemoteFile? expectedFile,
  }) {
    if (expectedFile != null &&
        (expectedFile.providerId != providerId ||
            expectedFile.key != remoteKey)) {
      throw ArgumentError(
        'The selected file does not belong to this provider and key.',
      );
    }
    return _enqueue(
      providerId,
      TransferDirection.download,
      destinationPath,
      remoteKey,
      id,
      expectedFile == null
          ? const {}
          : {'expectedRemoteFile': expectedFile.toJson()},
    );
  }

  TransferJob _enqueue(
    String providerId,
    TransferDirection direction,
    String localPath,
    String remoteKey,
    String? id,
    Map<String, Object?> metadata,
  ) {
    _checkOpen();
    if (!providers.containsKey(providerId))
      throw ArgumentError('Unknown storage provider');
    if ((id == null || database.get(id) == null) &&
        database.pendingCount >= maximumPendingJobs) {
      throw StateError(
        'The transfer queue is full. Finish or cancel pending transfers before adding more.',
      );
    }
    final job = database.enqueue(
      providerId: providerId,
      direction: direction,
      localPath: localPath,
      remoteKey: remoteKey,
      id: id,
      metadata: metadata,
    );
    if (!_networkAvailable && job.status == TransferStatus.waiting) {
      database.setStatus(
        job.id,
        TransferStatus.waitingForNetwork,
        error: 'Waiting for a network connection.',
      );
    }
    _emit();
    _pump();
    return database.get(job.id)!;
  }

  /// Call once after opening the exclusively locked database, before start().
  void recoverInterrupted() {
    _checkOpen();
    if (_active.isNotEmpty) throw StateError('Cannot recover an active queue');
    database.recoverInterrupted();
    _emit();
  }

  void start() {
    _checkOpen();
    _started = true;
    _pump();
  }

  /// Invoke only after an actual provider/account-ready event. Authentication
  /// waits have no timer; waking this provider does not release timed backoff or
  /// overwrite an explicit pause/cancel. No upload consent/destination changes.
  void providerAvailable(String providerId) {
    _checkOpen();
    _providerAvailabilityVersions.update(
      providerId,
      (v) => v + 1,
      ifAbsent: () => 1,
    );
    database.providerAvailable(providerId);
    _emit();
    _pump();
  }

  /// Invoke from the real native application lifecycle. No background execution
  /// is requested. Pending work remains in SQLite and resumes on foreground.
  void setForeground(bool active) {
    _checkOpen();
    if (_foreground == active) return;
    _foreground = active;
    if (!active) _interruptForPolicy();
    _pump();
    _emit();
  }

  /// Only use actual connectivity evidence, never a fabricated percentage.
  void setNetworkAvailable(bool available) {
    _checkOpen();
    if (_networkAvailable == available) return;
    _networkAvailable = available;
    if (!available) _interruptForPolicy(networkUnavailable: true);
    _pump();
    _emit();
  }

  bool get progressStalled => _progressClocks.values.any(
    (clock) => clock.elapsed >= const Duration(seconds: 8),
  );

  void setBandwidthLimit(int? bytesPerSecond) {
    _checkOpen();
    if (bytesPerSecond != null && bytesPerSecond <= 0)
      throw ArgumentError('Bandwidth limit must be positive.');
    _userBytesPerSecond = bytesPerSecond;
    _applyBandwidth();
  }

  /// A stream has priority. Without an explicit background byte budget all
  /// transfers pause during streaming. Observed congestion always pauses them.
  /// This paces app copies; a cloud Files provider's own sync is OS-controlled.
  void setNetworkPolicy({
    bool streaming = false,
    bool congested = false,
    int? backgroundBytesPerSecond,
  }) {
    _checkOpen();
    if (backgroundBytesPerSecond != null && backgroundBytesPerSecond <= 0) {
      throw ArgumentError('Background bandwidth budget must be positive.');
    }
    if (_streaming == streaming &&
        _congested == congested &&
        _networkBytesPerSecond == backgroundBytesPerSecond)
      return;
    _streaming = streaming;
    _congested = congested;
    _networkBytesPerSecond = backgroundBytesPerSecond;
    _applyBandwidth();
  }

  void _applyBandwidth() {
    final limits = [
      _userBytesPerSecond,
      _networkBytesPerSecond,
    ].whereType<int>();
    final limit = limits.isEmpty ? null : limits.reduce(min);
    // Active providers consult their token at each checkpoint. A new rate
    // must not cancel and re-send the current Telegram part.
    _bandwidth.configure(limit);
    _automaticUploads.configure(
      _userBytesPerSecond == null ? automaticUploadLimit : null,
    );
    if (holdReason != null) _interruptForPolicy();
    _pump();
    _emit();
  }

  void _interruptForPolicy({bool networkUnavailable = false}) {
    _automaticUploads.resetReservations();
    _bandwidth.resetReservations();
    for (final entry in _active.entries) {
      final job = database.get(entry.key)!;
      if ({
        TransferStatus.preparing,
        TransferStatus.uploading,
        TransferStatus.downloading,
        TransferStatus.verifying,
      }.contains(job.status)) {
        database.setStatus(
          entry.key,
          networkUnavailable
              ? TransferStatus.waitingForNetwork
              : TransferStatus.waiting,
          error: networkUnavailable
              ? 'Waiting for a network connection.'
              : null,
        );
      }
      entry.value.cancel();
    }
  }

  /// Waits for these stable jobs, including resumed work after app recovery.
  /// Paused jobs remain pending. Explicit cancellation may optionally cancel
  /// only the selected transfers; it never deletes original files.
  Future<List<TransferJob>> awaitCompleted(
    Iterable<String> jobIds, {
    CancellationToken? cancellation,
    Duration? timeout,
    bool cancelTransfersOnCancel = false,
  }) async {
    _checkOpen();
    final ids = jobIds.toSet();
    for (final id in ids) {
      _require(id);
    }
    if (ids.isEmpty) return const [];
    if (timeout != null && timeout.isNegative)
      throw ArgumentError('Invalid timeout');
    final complete = Completer<List<TransferJob>>();
    var finished = false;
    void inspect(List<TransferJob> jobs) {
      if (complete.isCompleted) return;
      final selected = jobs.where((job) => ids.contains(job.id)).toList();
      for (final job in selected) {
        if (job.status == TransferStatus.failed ||
            job.status == TransferStatus.cancelled) {
          complete.completeError(
            TransferWaitFailure(
              job.id,
              job.error ??
                  (job.status == TransferStatus.cancelled
                      ? 'A required transfer was cancelled.'
                      : 'A required transfer failed.'),
            ),
          );
          return;
        }
      }
      if (selected.length == ids.length &&
          selected.every((job) => job.status == TransferStatus.completed)) {
        complete.complete(List.unmodifiable(selected));
      }
    }

    final subscription = changes.listen(
      inspect,
      onDone: () {
        if (!complete.isCompleted)
          complete.completeError(
            const TransferWaitFailure(
              '',
              'Transfers paused because the application closed. Reopen it to continue.',
            ),
          );
      },
    );
    void cancelled() {
      if (finished || complete.isCompleted) return;
      if (cancelTransfersOnCancel && !_closed) {
        for (final id in ids) {
          if (!database.get(id)!.terminal) cancel(id);
        }
      }
      complete.completeError(const TransferCancellation());
    }

    cancellation?.whenCancelled.then((_) => cancelled());
    if (cancellation?.isCancelled == true) cancelled();
    inspect(database.list());
    try {
      return await (timeout == null
          ? complete.future
          : complete.future.timeout(timeout));
    } finally {
      finished = true;
      await subscription.cancel();
    }
  }

  /// Recording and livestreaming may suspend background work under pressure.
  /// Partial data is retained; later start() resumes supported providers.
  void suspend() {
    _checkOpen();
    _started = false;
    _retryTimer?.cancel();
    // A user may have paused/cancelled a job while its I/O is unwinding.
    // Resource pressure must not revive that job or erase a provider retry wait.
    _interruptForPolicy();
    _emit();
  }

  void pause(String id) {
    _checkOpen();
    final job = _require(id);
    if (job.terminal || job.status == TransferStatus.paused) return;
    database.setStatus(id, TransferStatus.paused);
    _active[id]?.cancel();
    _emit();
    _pump();
  }

  void resume(String id) {
    _checkOpen();
    final job = _require(id);
    if (job.status == TransferStatus.completed ||
        job.status == TransferStatus.cancelled)
      return;
    if (job.status == TransferStatus.failed &&
        database.pendingCount >= maximumPendingJobs) {
      throw StateError(
        'The transfer queue is full. Finish or cancel pending transfers before retrying.',
      );
    }
    database.setStatus(id, TransferStatus.waiting);
    _emit();
    _pump();
  }

  void cancel(String id) {
    _checkOpen();
    final job = _require(id);
    if (job.status == TransferStatus.completed) return;
    database.setStatus(id, TransferStatus.cancelled);
    _active[id]?.cancel();
    _emit();
    _pump();
  }

  String? _playbackDownload;
  String? get playbackDownload => _playbackDownload;

  // Only the current playback request may borrow one extra worker. All
  // holds, throttling, backoff and verification still apply.
  Future<void> awaitPlaybackDownload(String id) async {
    if (database.get(id)?.direction != TransferDirection.download) {
      throw ArgumentError('Playback requires a download');
    }
    _playbackDownload = id;
    try {
      _pump();
      _emit();
      await awaitCompleted([id]);
    } finally {
      if (_playbackDownload == id) _playbackDownload = null;
    }
  }

  DateTime? _storageRetry;
  void _pump() {
    _retryTimer?.cancel();
    if (_closed || holdReason != null) return;
    final now = DateTime.now().toUtc();
    final retry = _storageRetry;
    if (retry != null && retry.isAfter(now)) {
      _retryTimer = Timer(retry.difference(now), _pump);
      return;
    }
    DateTime? next;
    for (final job in database.pendingJobs(limit: maximumPendingJobs)) {
      if (_active.containsKey(job.id)) continue;
      if (job.status != TransferStatus.waiting &&
          job.status != TransferStatus.waitingForNetwork &&
          job.status != TransferStatus.waitingForProvider)
        continue;
      if (job.status == TransferStatus.waitingForProvider &&
          job.nextAttemptUtc == null)
        continue;
      if (job.nextAttemptUtc != null && job.nextAttemptUtc!.isAfter(now)) {
        if (next == null || job.nextAttemptUtc!.isBefore(next))
          next = job.nextAttemptUtc;
        continue;
      }
      if (_active.length >= concurrency &&
          (job.id != _playbackDownload ||
              _active.length >= min(3, concurrency + 1)))
        continue;
      TransferBandwidthLimiter limiter() {
        final cap = _automaticUploads.bytesPerSecond;
        if (job.direction == TransferDirection.upload &&
            cap != null &&
            (bytesPerSecond == null || cap < bytesPerSecond!))
          return _automaticUploads;
        return _bandwidth;
      }

      late final CancellationToken token;
      token = CancellationToken(
        beforeBytes: (bytes) => limiter().acquire(bytes, token),
        bytesPerSecond: () {
          final rate = limiter().bytesPerSecond;
          return rate == null ? null : max(1, rate ~/ concurrency);
        },
      );
      _active[job.id] = token;
      late final Future<void> worker;
      worker = _run(job, token).whenComplete(() {
        _active.remove(job.id);
        _progressClocks.remove(job.id);
        _workers.remove(worker);
        if (!_closed) _pump();
      });
      _workers.add(worker);
    }
    if (next != null) {
      _retryTimer = Timer(next.difference(now), _pump);
    }
  }

  Future<void> _run(TransferJob job, CancellationToken token) async {
    final providerVersion = _providerAvailabilityVersions[job.providerId] ?? 0;
    final provider = providers[job.providerId];
    if (provider == null) {
      database.setStatus(
        job.id,
        TransferStatus.waitingForProvider,
        error: 'Reconnect the storage provider to continue.',
        nextAttemptUtc: DateTime.now().toUtc().add(const Duration(seconds: 30)),
      );
      _emit();
      return;
    }
    database.setStatus(
      job.id,
      TransferStatus.preparing,
      incrementAttempt: true,
    );
    _emit();
    try {
      final localPath = localPathForIO?.call(job.localPath) ?? job.localPath;
      await provider.checkAvailable();
      token.throwIfCancelled();
      RemoteFile? expected;
      if (job.direction == TransferDirection.download &&
          job.metadata.containsKey('expectedRemoteFile')) {
        expected = RemoteFile.fromJson(
          Map<String, Object?>.from(job.metadata['expectedRemoteFile'] as Map),
        );
        final current = await provider.metadata(job.remoteKey);
        if (current == null || !_sameRemoteFile(expected, current)) {
          throw const ProviderFailure(
            'This shared file changed. Refresh the shared library before downloading it.',
          );
        }
        token.throwIfCancelled();
      }
      final transferring = job.direction == TransferDirection.upload
          ? TransferStatus.uploading
          : TransferStatus.downloading;
      database.setStatus(job.id, transferring);
      _emit();
      final clock = Stopwatch()..start();
      var lastMicros = 0;
      var lastBytes = 0;
      var speed = 0.0;
      int? observedBytes;
      var lastEmittedMicros = -200000;
      (int, int)? emitted;
      var verifying = false;
      void progress(TransferProgress value) {
        if (token.isCancelled) return;
        final elapsed = clock.elapsedMicroseconds;
        final previous = observedBytes;
        observedBytes = value.transferredBytes;
        if (previous == null || value.transferredBytes < previous) {
          lastBytes = value.transferredBytes;
          lastMicros = elapsed;
          speed = 0;
          _progressClocks.remove(job.id);
        } else if (value.transferredBytes > previous) {
          final progressClock = _progressClocks.putIfAbsent(
            job.id,
            () => Stopwatch()..start(),
          );
          if (progressClock.elapsed >= progressFreshness) {
            // A stream waking up must earn a new rate sample.
            lastBytes = value.transferredBytes;
            lastMicros = elapsed;
            speed = 0;
          }
          progressClock.reset();
        }
        if (elapsed - lastMicros >= 200000) {
          final delta = value.transferredBytes - lastBytes;
          final sample = max(0, delta) * 1000000 / (elapsed - lastMicros);
          speed = speed == 0 ? sample : speed * 0.75 + sample * 0.25;
          lastBytes = value.transferredBytes;
          lastMicros = elapsed;
        }
        final allBytesTransferred = value.transferredBytes == value.totalBytes;
        if (elapsed - lastEmittedMicros < 200000 &&
            verifying == allBytesTransferred)
          return;
        final sampleKey = (value.transferredBytes, value.totalBytes);
        if (sampleKey == emitted) return;
        emitted = sampleKey;
        lastEmittedMicros = elapsed;
        if (verifying && !allBytesTransferred) {
          database.setStatus(job.id, transferring);
        }
        database.setProgress(job.id, value, allBytesTransferred ? 0 : speed);
        if (allBytesTransferred && !verifying) {
          database.setStatus(job.id, TransferStatus.verifying);
        }
        verifying = allBytesTransferred;
        _emit(progressId: job.id);
      }

      final movedUpload =
          job.direction == TransferDirection.upload &&
          job.storedLocalPath != null &&
          job.storedLocalPath != job.localPath;
      if (movedUpload && provider is! RelocatedUploadProvider) {
        throw const ProviderFailure(
          'Choose the moved local file again to share. Original files and completed transfers were kept.',
        );
      }
      final upload = movedUpload
          ? (provider as RelocatedUploadProvider).uploadRelocated
          : provider.upload;
      final remote = job.direction == TransferDirection.upload
          ? await upload(
              sourcePath: localPath,
              key: job.remoteKey,
              cancellation: token,
              onProgress: progress,
              metadata: job.metadata,
            )
          : await provider.download(
              key: job.remoteKey,
              destinationPath: localPath,
              cancellation: token,
              onProgress: progress,
            );
      token.throwIfCancelled();
      if (expected != null && !_sameRemoteFile(expected, remote)) {
        throw const ProviderFailure(
          'This shared file changed during download. The saved file was kept for review.',
        );
      }
      database.setProgress(
        job.id,
        TransferProgress(remote.bytes, remote.bytes),
        0,
      );
      // The provider returns only after durable publication and confirmation.
      database.setStatus(job.id, TransferStatus.completed, remote: remote);
    } on TransferCancellation {
      // pause, cancel, suspend and close already committed the desired state.
    } on ProviderFailure catch (error) {
      // The next job needs the same staging space. Avoid failing the whole
      // queue while the user frees storage.
      if (error.storageFull && !token.isCancelled) {
        _storageRetry = DateTime.now().toUtc().add(const Duration(minutes: 1));
      }
      if (!token.isCancelled)
        _fail(
          job,
          error.message,
          retryable: error.retryable,
          retryAfter: error.retryAfter,
          networkUnavailable: error.networkUnavailable,
          requiresAuthentication: error.requiresAuthentication,
          providerVersion: providerVersion,
        );
    } on FileSystemException {
      if (!token.isCancelled)
        _fail(
          job,
          'The file or sharing drive is unavailable. Check the drive and available space.',
          retryable: true,
        );
    } catch (_) {
      // Do not put filenames, credentials or provider error payloads in UI logs.
      if (!token.isCancelled)
        _fail(
          job,
          'The transfer could not finish. Retry it or open diagnostics.',
          retryable: false,
        );
    }
    _emit();
  }

  void _fail(
    TransferJob job,
    String message, {
    required bool retryable,
    Duration? retryAfter,
    bool networkUnavailable = false,
    bool requiresAuthentication = false,
    int? providerVersion,
  }) {
    if (requiresAuthentication) {
      database.waitForAuthentication(job.id, error: message);
      // Account-ready can race an already outstanding failed request. Its
      // event still counts; do not strand the job behind the late auth error.
      if (providerVersion != null &&
          providerVersion !=
              (_providerAvailabilityVersions[job.providerId] ?? 0)) {
        database.providerAvailable(job.providerId);
      }
      return;
    }
    final attempts = database.get(job.id)!.attempts;
    if (!retryable || attempts >= maximumAttempts) {
      database.setStatus(job.id, TransferStatus.failed, error: message);
    } else {
      final backoff = Duration(
        milliseconds:
            baseRetryDelay.inMilliseconds * (1 << min(attempts - 1, 8)),
      );
      final delay = retryAfter != null && retryAfter > backoff
          ? retryAfter
          : backoff;
      database.setStatus(
        job.id,
        networkUnavailable
            ? TransferStatus.waitingForNetwork
            : TransferStatus.waitingForProvider,
        error: message,
        nextAttemptUtc: DateTime.now().toUtc().add(delay),
      );
    }
  }

  TransferJob _require(String id) =>
      database.get(id) ??
      (throw ArgumentError.value(id, 'id', 'Transfer does not exist'));
  void _checkOpen() {
    if (_closed) throw StateError('Transfer queue is closed');
  }

  List<TransferJob>? _lastSnapshot;
  void _emit({String? progressId}) {
    if (_closed) return;
    final previous = _lastSnapshot;
    // Only the active row changes on a byte tick. Avoid re-parsing every
    // completed recording's JSON and Telegram receipt on the UI isolate.
    final index = progressId == null || previous == null
        ? -1
        : previous.indexWhere((j) => j.id == progressId);
    final changed = index < 0 ? null : database.get(progressId!);
    final snapshot = changed == null
        ? database.list()
        : (List<TransferJob>.of(previous!)..[index] = changed);
    _lastSnapshot = List.unmodifiable(snapshot);
    _changes.add(_lastSnapshot!);
  }

  /// Does not own/close database. Await before closing database or process exit.
  Future<void>? _closing;
  Future<void> close() => _closing ??= _close();

  Future<void> _close() async {
    if (_closed) return;
    suspend();
    _closed = true;
    await Future.wait(_workers.toList());
    await _changes.close();
  }
}

bool _sameRemoteFile(RemoteFile expected, RemoteFile actual) =>
    jsonEncode(_canonicalJson(expected.toJson())) ==
    jsonEncode(_canonicalJson(actual.toJson()));

Object? _canonicalJson(Object? value) {
  if (value is Map) {
    final keys = value.keys.cast<String>().toList()..sort();
    return {for (final key in keys) key: _canonicalJson(value[key])};
  }
  if (value is List) return value.map(_canonicalJson).toList(growable: false);
  return value;
}
