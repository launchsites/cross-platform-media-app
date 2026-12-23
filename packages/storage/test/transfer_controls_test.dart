import 'dart:async';
import 'dart:io';

import 'package:studio_storage/studio_storage.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late LocalFolderProvider provider;
  late TransferDatabase database;
  late TransferQueue queue;
  late File source;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('studio-controls-');
    provider = LocalFolderProvider(
      id: 'folder',
      root: await Directory('${directory.path}/remote').create(),
    );
    database = TransferDatabase.open('${directory.path}/jobs.sqlite');
    queue = TransferQueue(
      database: database,
      providers: {provider.id: provider},
    );
    source = await File(
      '${directory.path}/source.mp4',
    ).writeAsBytes(List.filled(65536, 7));
  });
  tearDown(() async {
    await queue.close();
    database.close();
    await directory.delete(recursive: true);
  });
  TransferJob enqueue(String id) => queue.enqueueUpload(
    providerId: provider.id,
    sourcePath: source.path,
    remoteKey: '$id.mp4',
    id: id,
  );

  test(
    'waits for selected stable jobs and ignores unrelated paused work',
    () async {
      final wanted = enqueue('wanted');
      final unrelated = enqueue('unrelated');
      queue.pause(unrelated.id);
      final waiting = queue.awaitCompleted([wanted.id]);
      queue.start();
      expect((await waiting).single.status, TransferStatus.completed);
      expect(database.get(unrelated.id)!.status, TransferStatus.paused);
      expect(await queue.awaitCompleted([]), isEmpty);
    },
  );
  test(
    'wait cancellation can cancel only selected jobs without deleting source',
    () async {
      enqueue('wanted');
      enqueue('other');
      final token = CancellationToken();
      final waiting = queue.awaitCompleted(
        ['wanted'],
        cancellation: token,
        cancelTransfersOnCancel: true,
      );
      final assertion = expectLater(
        waiting,
        throwsA(isA<TransferCancellation>()),
      );
      token.cancel();
      await assertion;
      expect(database.get('wanted')!.status, TransferStatus.cancelled);
      expect(database.get('other')!.status, TransferStatus.waiting);
      expect(await source.exists(), isTrue);
    },
  );
  test(
    'failed or cancelled required transfers fail immediately and timeout leaves work recoverable',
    () async {
      enqueue('wanted');
      database.setStatus(
        'wanted',
        TransferStatus.failed,
        error: 'Reconnect the folder.',
      );
      await expectLater(
        queue.awaitCompleted(['wanted']),
        throwsA(isA<TransferWaitFailure>()),
      );
      queue.resume('wanted');
      await expectLater(
        queue.awaitCompleted([
          'wanted',
        ], timeout: const Duration(milliseconds: 20)),
        throwsA(isA<TimeoutException>()),
      );
      expect(database.get('wanted')!.status, TransferStatus.waiting);
    },
  );
  test(
    'foreground lifecycle suspends publication and automatically resumes pending work',
    () async {
      enqueue('wanted');
      queue.setForeground(false);
      queue.start();
      expect(queue.holdReason, TransferHoldReason.appInactive);
      await Future<void>.delayed(const Duration(milliseconds: 25));
      expect(await provider.list().toList(), isEmpty);
      queue.setForeground(true);
      await queue.awaitCompleted([
        'wanted',
      ], timeout: const Duration(seconds: 5));
    },
  );
  test(
    'network loss retains jobs and connection restoration resumes them',
    () async {
      queue.setNetworkAvailable(false);
      enqueue('wanted');
      queue.start();
      expect(database.get('wanted')!.status, TransferStatus.waitingForNetwork);
      expect(queue.holdReason, TransferHoldReason.noNetwork);
      queue.setNetworkAvailable(true);
      await queue.awaitCompleted(['wanted']);
    },
  );
  test(
    'stream priority and congestion pause transfers until a real budget is allowed',
    () async {
      enqueue('wanted');
      queue.start();
      queue.setNetworkPolicy(streaming: true);
      expect(queue.holdReason, TransferHoldReason.streamPriority);
      queue.setNetworkPolicy(
        streaming: true,
        congested: true,
        backgroundBytesPerSecond: 1048576,
      );
      expect(queue.holdReason, TransferHoldReason.networkCongestion);
      await Future<void>.delayed(const Duration(milliseconds: 25));
      expect(await provider.list().toList(), isEmpty);
      queue.setNetworkPolicy(
        streaming: true,
        backgroundBytesPerSecond: 1048576,
      );
      await queue.awaitCompleted(['wanted']);
    },
  );
  test(
    'configured byte pacing constrains actual copy rather than fabricating progress',
    () async {
      queue.setBandwidthLimit(512 * 1024);
      enqueue('paced');
      final elapsed = Stopwatch()..start();
      queue.start();
      final done = await queue.awaitCompleted(['paced']);
      expect(elapsed.elapsedMilliseconds, greaterThanOrEqualTo(100));
      expect(done.single.transferredBytes, 65536);
    },
  );
  test(
    'pending job count is bounded and duplicate identity remains idempotent',
    () async {
      await queue.close();
      queue = TransferQueue(
        database: database,
        providers: {provider.id: provider},
        maximumPendingJobs: 1,
      );
      enqueue('first');
      enqueue('first');
      expect(() => enqueue('second'), throwsStateError);
      queue.cancel('first');
      enqueue('second');
      expect(queue.jobs.length, 2);
    },
  );
  test(
    'shared limiter budgets concurrent reservations and cancels long waits promptly',
    () async {
      final limiter = TransferBandwidthLimiter()..configure(32768);
      final clock = Stopwatch()..start();
      await Future.wait([
        limiter.acquire(2048, CancellationToken()),
        limiter.acquire(2048, CancellationToken()),
      ]);
      expect(clock.elapsedMilliseconds, greaterThanOrEqualTo(100));
      limiter.configure(1);
      final token = CancellationToken();
      final assertion = expectLater(
        limiter.acquire(1024, token),
        throwsA(isA<TransferCancellation>()),
      );
      token.cancel();
      await assertion;
    },
  );
  test('awaiting close twice waits for the same actual shutdown', () async {
    final first = queue.close();
    final second = queue.close();
    expect(identical(first, second), isTrue);
    await second;
  });
  test(
    'setting a live rate changes pace without retrying the current file',
    () async {
      queue.setBandwidthLimit(1);
      enqueue('active');
      final active = queue.changes.firstWhere(
        (jobs) => jobs.single.status == TransferStatus.uploading,
      );
      queue.start();
      await active.timeout(const Duration(seconds: 5));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      final before = database.get('active')!;
      queue.setBandwidthLimit(null);
      queue.setNetworkPolicy(streaming: true, backgroundBytesPerSecond: 250000);
      for (final rate in [125000, 375000, 500000]) {
        expect(database.get('active')!.status, TransferStatus.uploading);
        queue.setNetworkPolicy(streaming: true, backgroundBytesPerSecond: rate);
      }
      final done = await queue.awaitCompleted([
        'active',
      ], timeout: const Duration(seconds: 5));
      expect(done.single.attempts, before.attempts);
      expect(done.single.transferredBytes, 65536);
    },
  );
  for (final status in [TransferStatus.paused, TransferStatus.cancelled]) {
    test(
      'resource-pressure suspension preserves a racing user ${status.name} choice',
      () async {
        queue.setBandwidthLimit(1);
        enqueue('wanted');
        final active = queue.changes.firstWhere(
          (jobs) => jobs.single.status == TransferStatus.uploading,
        );
        queue.start();
        await active.timeout(const Duration(seconds: 5));
        if (status == TransferStatus.paused) {
          queue.pause('wanted');
        } else {
          queue.cancel('wanted');
        }
        queue.suspend();
        expect(database.get('wanted')!.status, status);
        await queue.close();
        database.recoverInterrupted();
        expect(
          database.get('wanted')!.status,
          status,
          reason:
              'Pressure and shutdown must not restart explicitly paused/cancelled uploads.',
        );
        expect(await source.exists(), isTrue);
        expect(await provider.list().toList(), isEmpty);
      },
    );
  }
}
