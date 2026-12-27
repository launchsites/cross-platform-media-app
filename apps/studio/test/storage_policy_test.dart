import 'dart:io';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/storage_policy.dart';
import 'package:studio_app/local_media_removal.dart';

void main() {
  test('resumed tracks budget only remaining bytes plus join space', () {
    expect(replayWorkingBytes(300, 1000, join: true), 1700);
    expect(replayWorkingBytes(300, 1000, join: false), 700);
    expect(replayWorkingBytes(300, 0, join: true), 256000000);
  });
  test('ample space or unavailable readings never evict', () async {
    for (final free in <int?>[null, 100, 999]) {
      expect(
        await reclaimForReplay(
          requiredBytes: 100,
          capacity: () async => free,
          active: () => true,
          stages: [(_) async => fail('no cleanup needed')],
        ),
        0,
      );
    }
  });
  test(
    'eviction uses measured deficit and stops before newer copies',
    () async {
      var free = 10;
      final deficits = <int>[];
      expect(
        await reclaimForReplay(
          requiredBytes: 100,
          capacity: () async => free,
          active: () => true,
          stages: [
            (n) async {
              deficits.add(n);
              free += 35;
            },
            (n) async {
              deficits.add(n);
              free += 60;
            },
            (_) async => fail('enough space already'),
          ],
        ),
        0,
      );
      expect(deficits, [90, 55]);
    },
  );
  test(
    'shortfall and cancellation keep protected items out of cleanup',
    () async {
      var active = true;
      expect(
        await reclaimForReplay(
          requiredBytes: 100,
          capacity: () async => 25,
          active: () => active,
          stages: [(_) async {}],
        ),
        75,
      );
      await reclaimForReplay(
        requiredBytes: 100,
        capacity: () async => 25,
        active: () => active,
        stages: [
          (_) async {
            active = false;
          },
          (_) async => fail('cancelled'),
        ],
      );
    },
  );

  test(
    'recent downloads respect existing footage, scratch space and whole recordings',
    () {
      expect(
        recentDownloadBudget(used: 40, target: 100, free: 200, reserve: 10),
        60,
      );
      expect(
        recentDownloadBudget(used: 40, target: 100, free: 40, reserve: 10),
        15,
      );
      expect(
        recentDownloadBudget(used: 110, target: 100, free: 200, reserve: 10),
        0,
      );
      expect(newestWholeRecordings([10, 5, 30, 1], 20, (n) => n), [10, 5]);
    },
  );
  test('offline or ambiguous Telegram status cannot authorize cleanup', () {
    Map<String, Object?> state(List<String> statuses) => {
      '@type': 'updates',
      'updates': [
        for (final status in statuses)
          {
            '@type': 'updateConnectionState',
            'state': {'@type': status},
          },
      ],
    };
    expect(StudioStoragePolicy.telegramReady({}), isFalse);
    expect(StudioStoragePolicy.telegramReady(state([])), isFalse);
    expect(
      StudioStoragePolicy.telegramReady(
        state(['connectionStateReady', 'connectionStateWaitingForNetwork']),
      ),
      isFalse,
    );
    expect(
      StudioStoragePolicy.telegramReady(state(['connectionStateReady'])),
      isTrue,
    );
  });
  final now = DateTime.utc(2026, 12, 20);
  final items = [
    StudioCacheItem('latest', 2 * studioGigabyte, now),
    StudioCacheItem(
      'old',
      studioGigabyte,
      now.subtract(const Duration(days: 7)),
    ),
    StudioCacheItem(
      'mid',
      studioGigabyte,
      now.subtract(const Duration(days: 3)),
    ),
  ];
  List<String> choose(StudioStoragePolicy policy, {bool all = false}) =>
      policy.select(
        replaceable: items,
        now: now,
        totalBytes: 7 * studioGigabyte,
        clearAll: all,
      );
  test('default and malformed settings never enable removal', () {
    for (final value in [
      null,
      false,
      {'gb': -1, 'days': '5'},
      {'gb': 1.0, 'days': -1},
    ]) {
      final policy = StudioStoragePolicy.read(value);
      expect(policy.automatic, isFalse);
      expect(choose(policy), isEmpty);
    }
  });
  test('age is based on download time, not capture day', () {
    const policy = StudioStoragePolicy(days: 5);
    expect(choose(StudioStoragePolicy.read(policy.toJson())), ['old']);
  });
  test(
    'soft limit counts protected data but removes only replaceable downloads',
    () {
      const policy = StudioStoragePolicy(gigabytes: 5);
      expect(choose(policy), ['old', 'mid']);
      expect(policy.aboveTarget(5 * studioGigabyte), isFalse);
      expect(policy.aboveTarget(6 * studioGigabyte), isTrue);
      expect(
        policy.select(
          replaceable: [],
          now: now,
          totalBytes: 100 * studioGigabyte,
        ),
        isEmpty,
      );
    },
  );
  test('manual clear uses only supplied verified candidates', () {
    expect(choose(const StudioStoragePolicy(), all: true), [
      'old',
      'mid',
      'latest',
    ]);
  });
  test(
    'headroom includes native reserves and finalisation alongside media',
    () {
      final part = StudioStoragePolicy.nextPartBytes(
        300,
        videoBitsPerSecond: 9500000,
      );
      expect(part, greaterThan(360000000));
      expect(
        StudioStoragePolicy.neededFreeBytes(part, ios: true),
        3000000000 + part * 2,
      );
      expect(
        StudioStoragePolicy.neededFreeBytes(
          part,
          ios: false,
          sameDriveShare: true,
        ),
        536870912 + part * 3,
      );
      expect(
        StudioStoragePolicy.nextPartBytes(300, videoBitsPerSecond: 80000000),
        1800000000,
      );
      expect(
        StudioStoragePolicy.nextPartBytes(300, videoBitsPerSecond: double.nan),
        StudioStoragePolicy.nextPartBytes(300),
      );
    },
  );
  test('a transfer starting during validation prevents deletion', () async {
    const id = '00000000-0000-4000-8000-000000000001';
    final dir = await Directory.systemTemp.createTemp('storage-idle-test-');
    addTearDown(() => dir.delete(recursive: true));
    final folder = await Directory('${dir.path}/$id').create();
    final file = await File('${folder.path}/part.mp4').writeAsBytes([1, 2, 3]);
    final remover = LocalMediaRemoval(recordingsRoot: dir);
    final plan = await remover.validate(
      recordingId: id,
      files: [
        LocalMediaFile(
          path: file.path,
          sizeBytes: 3,
          sha256: sha256.convert([1, 2, 3]).toString(),
        ),
      ],
    );
    expect(plan.canRemove, isTrue);
    final result = await remover.remove(plan, stillSafe: () => false);
    expect(result.removedCount, 0);
    expect(await file.exists(), isTrue);
  });
}
