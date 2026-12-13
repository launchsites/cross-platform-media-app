import 'dart:async';
import 'dart:io';

import 'package:studio_storage/studio_storage.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late TransferDatabase database;
  late File source;
  late AuthGateProvider provider, other;
  TransferQueue? queue;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('studio-auth-wait-');
    source = await File(
      '${directory.path}/original.mp4',
    ).writeAsBytes(List.generate(320000, (i) => i % 251));
    provider = AuthGateProvider(
      LocalFolderProvider(
        id: 'account',
        root: await Directory('${directory.path}/shared').create(),
      ),
    );
    other = AuthGateProvider(
      LocalFolderProvider(
        id: 'other-account',
        root: await Directory('${directory.path}/other').create(),
      ),
    );
    database = TransferDatabase.open('${directory.path}/transfers.sqlite');
  });
  tearDown(() async {
    if (!provider.releaseFailure.isCompleted)
      provider.releaseFailure.complete();
    await queue?.close();
    database.close();
    await directory.delete(recursive: true);
    queue = null;
  });
  TransferQueue create({int attempts = 1}) => queue = TransferQueue(
    database: database,
    providers: {provider.id: provider, other.id: other},
    maximumAttempts: attempts,
    baseRetryDelay: const Duration(milliseconds: 5),
  );
  void enqueue(TransferQueue q, String id, [String account = 'account']) {
    q.enqueueUpload(
      id: id,
      providerId: account,
      sourcePath: source.path,
      remoteKey: '$id.mp4',
    );
  }

  test(
    'authentication wait survives SQLite restart without retry exhaustion and only actual provider event resumes consented work',
    () async {
      var q = create();
      enqueue(q, 'cancelled');
      enqueue(q, 'paused');
      enqueue(q, 'ready');
      enqueue(q, 'unrelated', other.id);
      q.start();
      await until(
        () => q.jobs.every(
          (job) => job.status == TransferStatus.waitingForProvider,
        ),
      );
      expect(
        q.jobs.every((job) => job.attempts == 0 && job.nextAttemptUtc == null),
        isTrue,
      );
      expect(provider.checks, 3);
      expect(other.checks, 1);
      await Future<void>.delayed(const Duration(milliseconds: 120));
      expect(
        provider.checks,
        3,
        reason: 'There must be no timed authentication retry.',
      );
      await q.close();
      queue = null;
      database.close();
      database = TransferDatabase.open('${directory.path}/transfers.sqlite');
      q = create();
      q.recoverInterrupted();
      q.start();
      q.setNetworkAvailable(false);
      q.setNetworkAvailable(true);
      q.setForeground(false);
      q.setForeground(true);
      q.suspend();
      q.start();
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(provider.checks, 3);
      expect(
        q.jobs.every(
          (job) =>
              job.status == TransferStatus.waitingForProvider &&
              job.attempts == 0,
        ),
        isTrue,
      );
      q.cancel('cancelled');
      q.pause('paused');
      provider.signedIn = true;
      q.providerAvailable(provider.id);
      await q.awaitCompleted(['ready'], timeout: const Duration(seconds: 5));
      expect(database.get('cancelled')!.status, TransferStatus.cancelled);
      expect(database.get('paused')!.status, TransferStatus.paused);
      expect(
        database.get('unrelated')!.status,
        TransferStatus.waitingForProvider,
      );
      expect(database.get('unrelated')!.attempts, 0);
      expect(other.checks, 1);
      expect(database.get('ready')!.attempts, 1);
      final remote = await provider.delegate.metadata('ready.mp4');
      expect(remote!.sha256, await sha256File(source));
      expect(await provider.delegate.list().toList(), hasLength(1));
      expect(await source.exists(), isTrue);
      q.resume('paused');
      await q.awaitCompleted(['paused'], timeout: const Duration(seconds: 5));
      expect(await provider.delegate.list().toList(), hasLength(2));
    },
  );

  test(
    'provider-ready does not shorten ordinary provider backoff or reset its attempts',
    () async {
      provider.signedIn = true;
      provider.transientFailures = 1;
      final q = create(attempts: 3);
      enqueue(q, 'ordinary-retry');
      q.start();
      await until(
        () =>
            database.get('ordinary-retry')!.status ==
            TransferStatus.waitingForProvider,
      );
      final before = database.get('ordinary-retry')!;
      expect(before.nextAttemptUtc, isNotNull);
      expect(before.attempts, 1);
      q.providerAvailable(provider.id);
      final after = database.get('ordinary-retry')!;
      expect(after.status, TransferStatus.waitingForProvider);
      expect(after.nextAttemptUtc, before.nextAttemptUtc);
      expect(after.attempts, 1);
      await q.awaitCompleted([
        'ordinary-retry',
      ], timeout: const Duration(seconds: 5));
      expect(database.get('ordinary-retry')!.attempts, 2);
      expect(provider.checks, 2);
    },
  );

  test(
    'a provider-ready event racing a late auth error is retained instead of stranding the job',
    () async {
      provider.holdFirstAuthFailure = true;
      final q = create();
      enqueue(q, 'racing-sign-in');
      q.start();
      await provider.enteredFailure.future;
      provider.signedIn = true;
      q.providerAvailable(provider.id);
      provider.releaseFailure.complete();
      await q.awaitCompleted([
        'racing-sign-in',
      ], timeout: const Duration(seconds: 5));
      expect(provider.checks, 2);
      expect(database.get('racing-sign-in')!.attempts, 1);
      expect(
        (await provider.delegate.metadata('racing-sign-in.mp4'))!.sha256,
        await sha256File(source),
      );
    },
  );
}

Future<void> until(bool Function() condition) async {
  final end = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(end))
      throw TimeoutException('Transfer state did not settle.');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// Explicitly test-only authentication fault injection around real folder I/O.
final class AuthGateProvider implements StorageProvider {
  AuthGateProvider(this.delegate);
  final LocalFolderProvider delegate;
  bool signedIn = false, holdFirstAuthFailure = false;
  int checks = 0, transientFailures = 0;
  final enteredFailure = Completer<void>(), releaseFailure = Completer<void>();
  @override
  String get id => delegate.id;
  @override
  ProviderCapabilities get capabilities => delegate.capabilities;
  @override
  Future<void> checkAvailable() async {
    checks++;
    if (!signedIn) {
      if (holdFirstAuthFailure && checks == 1) {
        enteredFailure.complete();
        await releaseFailure.future;
      }
      throw const ProviderFailure(
        'Sign in to continue sharing.',
        requiresAuthentication: true,
      );
    }
    if (transientFailures-- > 0)
      throw const ProviderFailure(
        'Provider asked us to wait.',
        retryable: true,
        retryAfter: Duration(milliseconds: 180),
      );
    await delegate.checkAvailable();
  }

  @override
  Future<RemoteFile?> metadata(String key) => delegate.metadata(key);
  @override
  Stream<RemoteFile> list({String prefix = ''}) =>
      delegate.list(prefix: prefix);
  @override
  Future<RemoteFile> upload({
    required String sourcePath,
    required String key,
    required CancellationToken cancellation,
    required ProgressCallback onProgress,
    Map<String, Object?> metadata = const {},
  }) => delegate.upload(
    sourcePath: sourcePath,
    key: key,
    cancellation: cancellation,
    onProgress: onProgress,
    metadata: metadata,
  );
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
}
