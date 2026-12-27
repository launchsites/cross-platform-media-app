import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:studio_app/account_connections.dart';
import 'package:studio_app/gift_tag.dart';
import 'package:studio_app/application_secrets.dart';
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';
import 'package:studio_storage/studio_storage.dart';
import 'package:studio_telegram/studio_telegram.dart';

import '../../../packages/telegram/test/support.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final (firstScanPending, retryProfile) in [
    (false, false),
    (true, false),
    (true, true),
  ]) {
    test(
      retryProfile
          ? 'missing Telegram profile retries on foreground and a nameless recipient gets a generic greeting'
          : 'Telegram ready refreshes the selected library when the initial unavailable scan is ${firstScanPending ? 'pending' : 'complete'}',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'studio-ready-index-',
        );
        final support = await Directory(p.join(root.path, 'app')).create();
        final shared = await Directory(p.join(root.path, 'shared')).create();
        final local = LocalFolderProvider(id: 'friends', root: shared);
        final original = await File(
          p.join(root.path, 'Project.prproj'),
        ).writeAsString('Synthetic test project, never account data.');
        final expected = await local.upload(
          sourcePath: original.path,
          key: 'shared-files/project/Project.prproj',
          cancellation: CancellationToken(),
          onProgress: (_) {},
          metadata: {
            'schemaVersion': 1,
            'kind': 'sharedFile',
            'displayName': 'Project.prproj',
          },
        );
        final db = StudioDatabase.open(p.join(support.path, 'metadata.sqlite'));
        db.saveWorkspace(
          WorkspaceRecord(
            id: 'friends',
            name: 'Friends',
            storageProviderId: 'telegram',
            storageDestinationId: '-100100',
          ),
        );
        db.writeSetting('workspaceId', 'friends');
        db.writeSetting('connected.telegram', true);
        db.close();
        final provider = _InitialUnavailableProvider(local, firstScanPending);
        final opening = Completer<TdJsonTransport>();
        final host = TestTdHost(
          Directory(p.join(support.path, 'td-test-session')),
        )..state = 'authorizationStateReady';
        var offline = retryProfile;
        host.responseOverride = (request) => request['@type'] == 'getMe'
            ? offline
                  ? {'@type': 'error', 'code': 500, 'message': 'TEST_FAILURE'}
                  : {
                      '@type': 'user',
                      'id': 1234,
                      'first_name': retryProfile ? '   ' : '  Taylor  ',
                      'last_name': 'Private',
                    }
            : null;
        final reference = PresentAccess.digest(
          "${PresentAccess.digest('synthetic payload')}|shared-files/greeting/greeting.mp4|2026",
        );
        final model = WorkspaceController(
          presentAccess: retryProfile
              ? PresentAccess(
                  reference: reference,
                  check: PresentAccess.digest('$reference|pearl'),
                )
              : const PresentAccess(),
          applicationDirectory: support,
          recordingEngineFactory: (_) => UnsupportedRecordingEngine(),
          storageProviderFactory: (_) => provider,
          accountConnectionsFactory: (directory, database) =>
              AccountConnections(
                support: directory,
                secretStore: _SyntheticSecrets(directory),
                readSetting: database.readSetting,
                writeSetting: database.writeSetting,
                telegramTransportOpener: () => opening.future,
                telegramConfigurationFactory: (_) => TelegramConfiguration(
                  apiId: 12345,
                  apiHash: '0' * 32,
                  sessionDirectory: host.directory,
                  deviceModel: 'Explicit test-only TDLib peer',
                  applicationVersion: 'test',
                ),
              ),
        );
        try {
          await model.initialize();
          expect(
            usesTelegramStorage(
              model.connections!.telegramProvider('test', -1234),
            ),
            isTrue,
          );
          expect(model.error, isNull);
          await provider.entered.future.timeout(const Duration(seconds: 5));
          if (!firstScanPending) {
            await _until(() => !model.indexing);
            expect(model.sharedIndexOffline, isTrue);
            expect(model.sharedLibraryStatus, 'Connecting to Telegram…');
            expect(model.notice, isNot(contains('sharing folder')));
          } else {
            expect(model.indexing, isTrue);
          }
          expect(model.sharedFiles, isEmpty);
          if (firstScanPending) model.setCreator('My alias');
          opening.complete(host);
          await model.connections!.initialize();
          expect(model.connections!.telegram!.ready, isTrue);
          provider.release.complete();
          if (firstScanPending) {
            await provider.refreshEntered.future.timeout(
              const Duration(seconds: 5),
            );
            model.notice = 'Unrelated guidance arriving during the refresh.';
            provider.refreshRelease.complete();
          }
          await _until(() => model.sharedFiles.length == 1 && !model.indexing);
          expect(model.sharedFiles.single.sha256, expected.sha256);
          expect(model.sharedFiles.single.providerId, 'friends');
          expect(model.sharedIndexOffline, isFalse);
          expect(
            model.notice,
            firstScanPending
                ? 'Unrelated guidance arriving during the refresh.'
                : isNull,
          );
          expect(model.creatorName, firstScanPending ? 'My alias' : 'Taylor');
          expect(model.identity!.participant.displayName, model.creatorName);
          expect(provider.checks, 2);
          expect(model.jobs, isEmpty);
          // Cache maintenance can run independently of the download retention policy.
          final normal = host.responseOverride;
          Map<String, Object?>? cleanup;
          host.responseOverride = (request) {
            if (request['@type'] == 'optimizeStorage') {
              cleanup = Map.of(request);
              return {
                '@type': 'storageStatistics',
                'size': 3456,
                'count': 1,
                'by_chat': [],
              };
            }
            return normal?.call(request);
          };
          expect(model.cleanupBlocker, isNull);
          expect(await model.clearTelegramMedia(), 3456);
          expect(model.clearingDownloads, isFalse);
          expect((cleanup!['file_types'] as List).map((v) => v['@type']), [
            'fileTypeVideo',
            'fileTypeDocument',
            'fileTypeUnknown',
          ]);
          expect(cleanup!['return_deleted_file_statistics'], isTrue);
          host.responseOverride = normal;
          model.exportPhase = 'Saving files';
          expect(model.canCleanMedia, isFalse);
          await expectLater(model.clearTelegramMedia(), throwsStateError);
          model.exportPhase = null;
          expect(await sha256File(original), expected.sha256);

          // Check both the targeted and the bystander account. The alias
          // must not affect eligibility. The native player is replaced here.
          final video = await File(
            p.join(root.path, 'greeting.mp4'),
          ).writeAsString('synthetic payload');
          final tag = GiftTag.forRecipient(
            telegramUserId: firstScanPending ? 1234 : 4321,
            year: 2026,
          );
          await local.upload(
            sourcePath: video.path,
            key: 'shared-files/greeting/greeting.mp4',
            cancellation: CancellationToken(),
            onProgress: (_) {},
            metadata: {
              'schemaVersion': 1,
              'kind': 'sharedFile',
              'displayName': 'greeting.mp4',
              'studioGift': tag.toJson(),
            },
          );
          await model.synchronizeLibrary();
          expect(model.jobs, isEmpty);
          expect(model.preparedGift, isNull);
          expect(model.sharedFiles, hasLength(2));
          if (!firstScanPending) {
            expect(model.availableGift, isNull);
          } else {
            if (retryProfile) {
              expect(model.availableGift, isNull);
              await model.setForeground(false);
              offline = false;
              await model.setForeground(true);
              await _until(() => model.availableGift != null);
              expect(model.creatorName, 'My alias');
            }
            final gift = model.availableGift!;
            expect(gift.name, retryProfile ? '' : 'Taylor');
            await model.prepareGift(gift);
            expect(model.preparedGift?.file.sha256, gift.file.sha256);
            var calls = 0;
            Future<bool> play(String path, String name) async {
              expect(name, retryProfile ? '' : 'Taylor');
              expect(await sha256File(File(path)), gift.file.sha256);
              calls++;
              return true;
            }

            model.completeOnboarding();
            final early = DateTime(2026, 12, 25, 5, 59, 59);
            final day = DateTime(2026, 12, 25, 6);
            await model.showGift(
              preview: false,
              present: play,
              clock: () => early,
            );
            expect(calls, 0);
            await model.showGift(
              preview: true,
              present: play,
              clock: () => early,
            );
            expect(calls, 1);
            expect(model.needsPresentCode(early), isFalse);
            expect(model.needsPresentCode(day), retryProfile);
            if (retryProfile) {
              expect(model.unlockPresent('pearl', early), isFalse);
              expect(model.unlockPresent('wrong', day), isFalse);
              await model.showGift(
                preview: false,
                present: play,
                clock: () => day,
              );
              expect(calls, 1);
              expect(model.unlockPresent('pearl', day), isTrue);
              expect(model.needsPresentCode(day), isFalse);
            }
            expect(model.giftOpened, isFalse);
            await model.showGift(
              preview: false,
              present: (_, _) async => false,
              clock: () => day,
            );
            expect(model.giftOpened, isFalse);
            await model.showGift(
              preview: false,
              present: play,
              clock: () => day,
            );
            expect(model.giftOpened, isTrue);
            expect(model.onboardingRequired, retryProfile);
            expect(model.needsPresentCode(day), isFalse);
            expect(model.workspace?.id, 'friends');
            model.completeOnboarding();
            await model.showGift(
              preview: false,
              present: play,
              clock: () => day,
            );
            expect(calls, 2);
            await model.showGift(
              preview: true,
              present: play,
              clock: () => day,
            );
            expect(calls, 3);
          }
        } finally {
          if (!opening.isCompleted) opening.complete(host);
          if (!provider.release.isCompleted) provider.release.complete();
          if (!provider.refreshRelease.isCompleted) {
            provider.refreshRelease.complete();
          }
          await model.shutdown();
          model.dispose();
          await root.delete(recursive: true);
        }
      },
    );
  }
}

Future<void> _until(bool Function() condition) async {
  final deadline = DateTime.now().add(const Duration(seconds: 5));
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('Library did not refresh after ready.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

/// Only availability is controlled. Actual folder bytes, index parsing and the
/// controller/account lifecycle remain production implementations.
final class _InitialUnavailableProvider implements StorageProvider {
  _InitialUnavailableProvider(this.delegate, this.delayFirst);
  final LocalFolderProvider delegate;
  final bool delayFirst;
  final entered = Completer<void>(), release = Completer<void>();
  final refreshEntered = Completer<void>(), refreshRelease = Completer<void>();
  int checks = 0;
  @override
  String get id => delegate.id;
  @override
  ProviderCapabilities get capabilities => delegate.capabilities;
  @override
  Future<void> checkAvailable() async {
    if (++checks == 1) {
      entered.complete();
      if (delayFirst) await release.future;
      throw const ProviderFailure(
        'Synthetic startup account unavailable.',
        retryable: true,
      );
    }
    if (delayFirst && checks == 2) {
      refreshEntered.complete();
      await refreshRelease.future;
    }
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

final class _SyntheticSecrets extends ApplicationSecrets {
  _SyntheticSecrets(super.directory);
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> delete(String key) async => values.remove(key);
}
