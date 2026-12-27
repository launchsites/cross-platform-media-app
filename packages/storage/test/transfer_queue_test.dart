import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:sqlite3/sqlite3.dart';
import 'package:studio_storage/studio_storage.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late TransferDatabase database;
  late LocalFolderProvider provider;
  late File source;
  TransferQueue? queue;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('studio-queue-');
    final remote = await Directory('${directory.path}/remote').create();
    provider = LocalFolderProvider(id: 'folder', root: remote);
    database = TransferDatabase.open('${directory.path}/queue.sqlite');
    source = await File(
      '${directory.path}/source.mp4',
    ).writeAsBytes(List<int>.generate(600000, (i) => i % 251));
  });
  tearDown(() async {
    await queue?.close();
    database.close();
    await directory.delete(recursive: true);
    queue = null;
  });

  TransferQueue createQueue({StorageProvider? override, int maxAttempts = 6}) =>
      queue = TransferQueue(
        database: database,
        providers: {'folder': override ?? provider},
        maximumAttempts: maxAttempts,
        baseRetryDelay: const Duration(milliseconds: 15),
      );

  TransferJob enqueue(TransferQueue q, {String id = 'stable-id'}) =>
      q.enqueueUpload(
        providerId: 'folder',
        sourcePath: source.path,
        remoteKey: 'game.mp4',
        id: id,
      );

  test(
    'automatic limits uploads and respects a slower stream budget',
    () async {
      final probe = RateProbe(provider);
      final q = queue = TransferQueue(
        database: database,
        providers: {'folder': probe},
        automaticUploadLimit: 500000,
      );
      enqueue(q);
      q.start();
      final token = await probe.entered.future.timeout(
        const Duration(seconds: 3),
      );
      expect(token.bytesPerSecond, 500000);
      q.setNetworkPolicy(
        streaming: true,
        congested: false,
        backgroundBytesPerSecond: 125000,
      );
      expect(token.bytesPerSecond, 125000);
      q.setNetworkPolicy(streaming: false, congested: false);
      q.setBandwidthLimit(750000);
      expect(token.bytesPerSecond, 750000);
      q.setBandwidthLimit(null);
      expect(token.bytesPerSecond, 500000);
      probe.release.complete();
    },
  );

  test(
    'transfer list and worker preserve insertion order within one clock tick',
    () {
      final q = createQueue();
      for (final id in ['z', 'b', 'a']) {
        enqueue(q, id: id);
      }
      final raw = sqlite3.open('${directory.path}/queue.sqlite');
      try {
        raw.execute(
          "UPDATE transfer_jobs SET created_utc='2026-01-01T00:00:00.123Z'",
        );
        expect(database.list().map((j) => j.id), ['z', 'b', 'a']);
        expect(database.pendingJobs(limit: 2).map((j) => j.id), ['z', 'b']);
        raw.execute(
          "UPDATE transfer_jobs SET created_utc='2026-01-01T00:00:00.123001Z' WHERE id='z'",
        );
        expect(database.pendingJobs().map((j) => j.id), ['b', 'a', 'z']);
      } finally {
        raw.close();
      }
    },
  );

  test(
    'playback can pass a busy queue but respects pause and the worker bound',
    () async {
      final blocking = BlockingProvider(provider);
      final q = createQueue(override: blocking);
      enqueue(q);
      TransferJob voice(String name) => q.enqueueDownload(
        providerId: 'folder',
        remoteKey: name,
        destinationPath: '${directory.path}/$name',
      );
      final older = voice('older.wav');
      final current = voice('current.wav');
      final done = expectLater(
        q.awaitPlaybackDownload(current.id),
        throwsA(isA<TransferWaitFailure>()),
      );
      try {
        expect(blocking.availabilityChecks, 0);
        q.start();
        await blocking.entered.future;
        await Future<void>.delayed(const Duration(milliseconds: 30));
        expect(blocking.availabilityChecks, 2);
        expect(database.get(older.id)!.status, TransferStatus.waiting);
        expect(database.get(current.id)!.status, isNot(TransferStatus.waiting));
      } finally {
        blocking.release.complete();
      }
      await done;
    },
  );

  test(
    'does not share until explicitly started and confirms completion with integrity evidence',
    () async {
      final q = createQueue();
      final job = enqueue(q);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(database.get(job.id)!.status, TransferStatus.waiting);
      expect(await provider.list().toList(), isEmpty);
      q.start();
      await waitFor(
        q,
        (jobs) => jobs.single.status == TransferStatus.completed,
      );
      final done = database.get(job.id)!;
      expect(done.transferredBytes, await source.length());
      expect(done.remoteFile!.sha256, await sha256File(source));
      expect(done.error, isNull);
    },
  );

  test('transfer identities are idempotent but cannot change destination', () {
    final q = createQueue();
    enqueue(q);
    enqueue(q);
    expect(q.jobs.length, 1);
    expect(
      () => q.enqueueUpload(
        providerId: 'folder',
        sourcePath: source.path,
        remoteKey: 'different.mp4',
        id: 'stable-id',
      ),
      throwsArgumentError,
    );
  });

  test('queue and interrupted state survive reopening SQLite', () async {
    final q = createQueue();
    final job = enqueue(q);
    database.setStatus(
      job.id,
      TransferStatus.uploading,
      incrementAttempt: true,
    );
    database.setProgress(job.id, const TransferProgress(32, 600000), 150);
    await q.close();
    queue = null;
    database.close();
    database = TransferDatabase.open('${directory.path}/queue.sqlite');
    final restarted = createQueue();
    restarted.recoverInterrupted();
    expect(database.get(job.id)!.status, TransferStatus.waiting);
    expect(database.get(job.id)!.transferredBytes, 32);
    restarted.start();
    await waitFor(
      restarted,
      (jobs) => jobs.single.status == TransferStatus.completed,
    );
    expect(await source.exists(), isTrue);
  });

  test('pause is durable; cancel does not remove original recording', () async {
    final q = createQueue();
    final job = enqueue(q);
    q.pause(job.id);
    q.start();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(database.get(job.id)!.status, TransferStatus.paused);
    expect(await provider.list().toList(), isEmpty);
    q.resume(job.id);
    q.cancel(job.id);
    await waitFor(q, (jobs) => jobs.single.status == TransferStatus.cancelled);
    expect(await source.exists(), isTrue);
  });

  test(
    'only increased bytes refresh the active transfer progress age',
    () async {
      final recorder = ProgressProvider(provider);
      final q = createQueue(override: recorder);
      final job = enqueue(q);
      q.start();
      final report = await recorder.ready.future;
      const total = 5000000000;
      const resumedBytes = 3902000000;
      const movedBytes = resumedBytes + 2000000;
      report(const TransferProgress(resumedBytes, total));
      expect(q.timeSinceLastMeasuredProgress(job.id), isNull);
      await Future<void>.delayed(const Duration(milliseconds: 220));
      report(const TransferProgress(movedBytes, total));
      expect(database.get(job.id)!.transferredBytes, movedBytes);
      expect(database.get(job.id)!.bytesPerSecond, greaterThan(0));
      expect(q.timeSinceLastMeasuredProgress(job.id), isNotNull);
      await Future<void>.delayed(const Duration(milliseconds: 220));
      final age = q.timeSinceLastMeasuredProgress(job.id)!;
      report(const TransferProgress(movedBytes, total));
      expect(
        q.timeSinceLastMeasuredProgress(job.id)!,
        greaterThanOrEqualTo(age),
      );

      report(const TransferProgress(total, total));
      expect(database.get(job.id)!.status, TransferStatus.verifying);
      report(const TransferProgress(movedBytes, total));
      expect(database.get(job.id)!.status, TransferStatus.uploading);
      expect(q.timeSinceLastMeasuredProgress(job.id), isNull);
      await q.close();
      expect(q.timeSinceLastMeasuredProgress(job.id), isNull);
      expect(await source.exists(), isTrue);
    },
  );

  test(
    'retries ambiguous successful publication and reconciles one remote file',
    () async {
      final fault = FaultProvider(provider, failAfterFirstUpload: true);
      final q = createQueue(override: fault);
      enqueue(q);
      final statuses = <TransferStatus>[];
      final sub = q.changes.listen((jobs) => statuses.add(jobs.single.status));
      q.start();
      await waitFor(
        q,
        (jobs) => jobs.single.status == TransferStatus.completed,
      );
      expect(database.get('stable-id')!.attempts, 2);
      expect(fault.calls, 2);
      expect(await provider.list().toList(), hasLength(1));
      expect(statuses, contains(TransferStatus.waitingForProvider));
      await sub.cancel();
    },
  );

  test('no space blocks later files until storage can be freed', () async {
    final fault = FaultProvider(provider, alwaysFail: true, storageFull: true);
    final q = createQueue(override: fault);
    enqueue(q);
    q.enqueueUpload(
      providerId: 'folder',
      sourcePath: source.path,
      remoteKey: 'other.mp4',
      id: 'other',
    );
    q.start();
    await waitFor(
      q,
      (jobs) => jobs.any((j) => j.status == TransferStatus.waitingForProvider),
    );
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(fault.calls, 1);
    expect(q.jobs.where((j) => j.attempts == 0), hasLength(1));
  });

  test('honors provider retry interval then allows a manual retry', () async {
    final fault = FaultProvider(
      provider,
      alwaysFail: true,
      retryAfter: const Duration(milliseconds: 150),
    );
    final q = createQueue(override: fault, maxAttempts: 2);
    enqueue(q);
    q.start();
    await waitFor(
      q,
      (jobs) => jobs.single.status == TransferStatus.waitingForProvider,
    );
    await waitFor(q, (jobs) => jobs.single.status == TransferStatus.failed);
    expect(fault.calls, 2);
    // A busy runner can wake a 50 ms observer after both attempts. Check
    // the actual provider calls against the same UTC clock as the scheduler.
    expect(
      fault.uploadTimes.last.difference(fault.uploadTimes.first),
      greaterThanOrEqualTo(fault.retryAfter!),
    );
    fault.alwaysFail = false;
    q.resume('stable-id');
    await waitFor(q, (jobs) => jobs.single.status == TransferStatus.completed);
  });

  test('download goes through same persistent lifecycle', () async {
    await provider.upload(
      sourcePath: source.path,
      key: 'game.mp4',
      cancellation: CancellationToken(),
      onProgress: (_) {},
    );
    final q = createQueue();
    final output = '${directory.path}/download.mp4';
    q.enqueueDownload(
      providerId: 'folder',
      remoteKey: 'game.mp4',
      destinationPath: output,
    );
    q.start();
    await waitFor(q, (jobs) => jobs.single.status == TransferStatus.completed);
    expect(await sha256File(File(output)), await sha256File(source));
  });

  test(
    'selected download identity persists and ignores JSON object key order',
    () async {
      final expected = await provider.upload(
        sourcePath: source.path,
        key: 'game.mp4',
        cancellation: CancellationToken(),
        onProgress: (_) {},
        metadata: {'a': 1, 'b': 2},
      );
      final q = createQueue();
      final output = '${directory.path}/download.mp4';
      q.enqueueDownload(
        providerId: 'folder',
        remoteKey: expected.key,
        destinationPath: output,
        id: 'selected',
        expectedFile: expected,
      );
      await q.close();
      queue = null;
      database.close();
      database = TransferDatabase.open('${directory.path}/queue.sqlite');
      final metadataFile = File('${provider.root.path}/game.mp4.studio.json');
      final sidecar = jsonDecode(await metadataFile.readAsString()) as Map;
      sidecar['metadata'] = {'b': 2, 'a': 1};
      await metadataFile.writeAsString(jsonEncode(sidecar));
      final restarted = createQueue();
      expect(
        database.get('selected')!.metadata['expectedRemoteFile'],
        isA<Map>(),
      );
      restarted.start();
      await waitFor(
        restarted,
        (jobs) => jobs.single.status == TransferStatus.completed,
      );
      expect(await sha256File(File(output)), expected.sha256);
    },
  );

  test(
    'changed remote selection fails before downloading replacement content',
    () async {
      final expected = await provider.upload(
        sourcePath: source.path,
        key: 'game.mp4',
        cancellation: CancellationToken(),
        onProgress: (_) {},
        metadata: {'recording': 'original'},
      );
      final q = createQueue();
      final output = '${directory.path}/download.mp4';
      q.enqueueDownload(
        providerId: 'folder',
        remoteKey: expected.key,
        destinationPath: output,
        expectedFile: expected,
      );
      final metadataFile = File('${provider.root.path}/game.mp4.studio.json');
      final sidecar = jsonDecode(await metadataFile.readAsString()) as Map;
      sidecar['metadata'] = {'recording': 'changed'};
      await metadataFile.writeAsString(jsonEncode(sidecar));
      q.start();
      await waitFor(q, (jobs) => jobs.single.status == TransferStatus.failed);
      expect(await File(output).exists(), isFalse);
      expect(q.jobs.single.error, contains('changed'));
    },
  );

  test(
    'a provider changing metadata during download cannot confirm completion',
    () async {
      final expected = await provider.upload(
        sourcePath: source.path,
        key: 'game.mp4',
        cancellation: CancellationToken(),
        onProgress: (_) {},
      );
      final changing = ChangingDownloadProvider(provider);
      final q = createQueue(override: changing);
      final output = '${directory.path}/download.mp4';
      q.enqueueDownload(
        providerId: 'folder',
        remoteKey: expected.key,
        destinationPath: output,
        expectedFile: expected,
      );
      q.start();
      await waitFor(q, (jobs) => jobs.single.status == TransferStatus.failed);
      expect(await File(output).exists(), isTrue);
      expect(q.jobs.single.remoteFile, isNull);
      expect(await source.exists(), isTrue);
    },
  );

  test(
    'database refuses a second queue owner and releases ownership on close',
    () {
      expect(
        () => TransferDatabase.open('${directory.path}/queue.sqlite'),
        throwsStateError,
      );
      database.close();
      database = TransferDatabase.open('${directory.path}/queue.sqlite');
    },
  );

  test(
    'migration version protects databases written by future application',
    () {
      final futurePath = '${directory.path}/future.sqlite';
      final raw = sqlite3.open(futurePath);
      raw.execute('PRAGMA user_version = 999');
      raw.close();
      expect(() => TransferDatabase.open(futurePath), throwsStateError);
    },
  );

  test(
    'bounded concurrency and suspend keep queued recordings private',
    () async {
      final blocker = BlockingProvider(provider);
      final q = createQueue(override: blocker);
      enqueue(q);
      enqueue(q, id: 'another-id');
      q.start();
      await blocker.entered.future;
      expect(blocker.availabilityChecks, 1);
      q.suspend();
      blocker.release.complete();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(
        q.jobs.every((job) => job.status == TransferStatus.waiting),
        isTrue,
      );
      expect(await provider.list().toList(), isEmpty);
      q.start();
      await waitFor(
        q,
        (jobs) => jobs.every((job) => job.status == TransferStatus.completed),
      );
    },
  );
}

Future<void> waitFor(
  TransferQueue queue,
  bool Function(List<TransferJob>) predicate,
) async {
  if (predicate(queue.jobs)) return;
  await queue.changes
      .firstWhere(predicate)
      .timeout(const Duration(seconds: 10));
}

/// Fault injection belongs only in automated tests, never in production UI.
class FaultProvider implements StorageProvider {
  FaultProvider(
    this.delegate, {
    this.failAfterFirstUpload = false,
    this.alwaysFail = false,
    this.retryAfter,
    this.storageFull = false,
  });
  final StorageProvider delegate;
  final bool failAfterFirstUpload;
  bool alwaysFail;
  final bool storageFull;
  final Duration? retryAfter;
  final uploadTimes = <DateTime>[];
  int get calls => uploadTimes.length;
  @override
  String get id => delegate.id;
  @override
  ProviderCapabilities get capabilities => delegate.capabilities;
  @override
  Future<void> checkAvailable() => delegate.checkAvailable();
  @override
  Future<RemoteFile?> metadata(String key) => delegate.metadata(key);
  @override
  Stream<RemoteFile> list({String prefix = ''}) =>
      delegate.list(prefix: prefix);
  @override
  Future<RemoteFile> download({
    required String key,
    required String destinationPath,
    required CancellationToken cancellation,
    required ProgressCallback onProgress,
  }) => delegate.download(
    key: key,
    destinationPath: destinationPath,
    cancellation: cancellation,
    onProgress: onProgress,
  );
  @override
  Future<RemoteFile> upload({
    required String sourcePath,
    required String key,
    required CancellationToken cancellation,
    required ProgressCallback onProgress,
    Map<String, Object?> metadata = const {},
  }) async {
    uploadTimes.add(DateTime.now().toUtc());
    if (alwaysFail)
      throw ProviderFailure(
        'Provider unavailable.',
        retryable: true,
        retryAfter: retryAfter,
        storageFull: storageFull,
      );
    final result = await delegate.upload(
      sourcePath: sourcePath,
      key: key,
      cancellation: cancellation,
      onProgress: onProgress,
      metadata: metadata,
    );
    if (failAfterFirstUpload && calls == 1) {
      throw const ProviderFailure(
        'Connection lost before confirmation.',
        retryable: true,
      );
    }
    return result;
  }
}

class RateProbe extends FaultProvider {
  RateProbe(super.delegate);
  final entered = Completer<CancellationToken>();
  final release = Completer<void>();
  @override
  Future<RemoteFile> upload({
    required String sourcePath,
    required String key,
    required CancellationToken cancellation,
    required ProgressCallback onProgress,
    Map<String, Object?> metadata = const {},
  }) async {
    entered.complete(cancellation);
    await Future.any([release.future, cancellation.whenCancelled]);
    return super.upload(
      sourcePath: sourcePath,
      key: key,
      cancellation: cancellation,
      onProgress: onProgress,
      metadata: metadata,
    );
  }
}

class BlockingProvider extends FaultProvider {
  BlockingProvider(super.delegate);
  int availabilityChecks = 0;
  final entered = Completer<void>();
  final release = Completer<void>();
  @override
  Future<void> checkAvailable() async {
    availabilityChecks++;
    if (!entered.isCompleted) entered.complete();
    await release.future;
    await super.checkAvailable();
  }

  @override
  Future<RemoteFile> upload({
    required String sourcePath,
    required String key,
    required CancellationToken cancellation,
    required ProgressCallback onProgress,
    Map<String, Object?> metadata = const {},
  }) {
    cancellation.throwIfCancelled();
    return super.upload(
      sourcePath: sourcePath,
      key: key,
      cancellation: cancellation,
      onProgress: onProgress,
      metadata: metadata,
    );
  }
}

class ProgressProvider extends FaultProvider {
  ProgressProvider(super.delegate);
  final ready = Completer<ProgressCallback>();

  @override
  Future<RemoteFile> upload({
    required String sourcePath,
    required String key,
    required CancellationToken cancellation,
    required ProgressCallback onProgress,
    Map<String, Object?> metadata = const {},
  }) async {
    ready.complete(onProgress);
    await cancellation.whenCancelled;
    throw const TransferCancellation();
  }
}

class ChangingDownloadProvider extends FaultProvider {
  ChangingDownloadProvider(super.delegate);
  @override
  Future<RemoteFile> download({
    required String key,
    required String destinationPath,
    required CancellationToken cancellation,
    required ProgressCallback onProgress,
  }) async {
    final result = await super.download(
      key: key,
      destinationPath: destinationPath,
      cancellation: cancellation,
      onProgress: onProgress,
    );
    return RemoteFile(
      providerId: result.providerId,
      key: result.key,
      bytes: result.bytes,
      sha256: result.sha256,
      createdUtc: result.createdUtc,
      metadata: {'changed': true},
    );
  }
}
