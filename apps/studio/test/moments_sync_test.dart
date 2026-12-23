import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/moments.dart';
import 'package:studio_app/managed_sandbox_paths.dart';
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_storage/studio_storage.dart';
import 'onboarding_library_test.dart' show LibraryHarness;

class _RecordingModel extends WorkspaceController {
  @override
  bool get recording => true;
  @override
  Duration get duration => const Duration(seconds: 315);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'replay segments from late messages sort by time and isolate other posts',
    () {
      final t = DateTime.utc(2026, 12, 24);
      RemoteFile post(String key, int? offset) => RemoteFile(
        providerId: 'test',
        key: key,
        bytes: 1,
        sha256: 'a' * 64,
        createdUtc: t,
        metadata: {
          'mediaCollection': {'id': 'one'},
          if (offset != null)
            'streamImport': {
              'schemaVersion': 1,
              'recordedUtc': t.toIso8601String(),
              'name': 'Player',
              'offsetUs': offset,
            },
        },
      );
      final groups = groupGalleryFiles([
        post('last', 100),
        post('other', null),
        post('first', 0),
      ]);
      expect(groups.map((g) => g.map((f) => f.key).toList()).toList(), [
        ['first', 'last'],
        ['other'],
      ]);
    },
  );
  test(
    'two editors publish independently and a fresh third gallery merges their marks',
    () async {
      final root = await Directory.systemTemp.createTemp('clip-gallery-');
      final a = await LibraryHarness.open(root);
      final other = await root.createTemp('other');
      final b = await LibraryHarness.open(other);
      addTearDown(() async {
        await a.close();
        await b.close();
        await root.delete(recursive: true);
      });
      final t = DateTime.utc(2026, 12, 25, 10).microsecondsSinceEpoch;
      for (final h in [a, b]) {
        final w = h.model.workspace!.copyWith(
          destinationPath: h.provider.root.path,
        );
        h.model.database!.saveWorkspace(w);
        h.model.workspace = w;
        h.model.transfers!.start();
      }
      a.model.creatorName = 'A';
      b.model.creatorName = 'B';
      await a.model.addMoment(Span(t, t + 5000000));
      expect(a.model.jobs, isEmpty);
      await a.model.publishMoments(explicit: true);
      await a.model.publishMoments(explicit: true);
      expect(a.model.jobs, hasLength(1));
      await b.model.addMoment(Span(t + 3000000, t + 9000000), share: true);
      final files = <RemoteFile>[];
      for (final h in [a, b]) {
        await h.model.transfers!
            .awaitCompleted([h.model.jobs.single.id])
            .timeout(const Duration(seconds: 6));
        files.addAll(await h.provider.list().toList());
      }
      expect(files, hasLength(2));
      final third = await LibraryHarness.open(await root.createTemp('third'));
      addTearDown(third.close);
      third.model.sharedFiles = [...files.reversed, files.first];
      expect(third.model.moments.single.authors, 'A, B');
      expect(third.model.moments.single.length, 9000000);
      third.model.sharedFiles = [files.last];
      expect(third.model.moments.single.authors, 'B');
      expect(a.model.moments.single.authors, 'A');
    },
  );
  group('durable clip sharing', () {
    late Directory root;
    late LibraryHarness h;
    final t = DateTime.utc(2026, 12, 25).microsecondsSinceEpoch;
    Span at(int s) => Span(t + s * 1000000, t + (s + 1) * 1000000);
    List<HighlightMark> marks(TransferJob j) =>
        readMarks(j.metadata['studioClips']);

    setUp(() async {
      root = await Directory.systemTemp.createTemp('clip-retry-');
      h = await LibraryHarness.open(root);
      final w = h.model.workspace!.copyWith(
        destinationPath: h.provider.root.path,
        autoShare: true,
      );
      h.model.database!.saveWorkspace(w);
      h.model.workspace = w;
    });
    tearDown(() async {
      await h.close();
      await root.delete(recursive: true);
    });

    test(
      'an iPad container change keeps the pending highlight index readable',
      () async {
        final parent = '${root.path}/Containers/Data/Application';
        const old = '11111111-1111-4111-8111-111111111111';
        const next = '22222222-2222-4222-8222-222222222222';
        h.model.support = Directory('$parent/$old/Library/Application Support');
        await h.model.addMoment(at(2), share: true);
        final job = h.model.jobs.single;
        final original = await File(job.localPath).readAsString();
        await Directory('$parent/$old').rename('$parent/$next');
        final docs = await Directory('$parent/$next/Documents').create();
        final resolver = ManagedSandboxPaths(
          support: Directory('$parent/$next/Library/Application Support'),
          documents: docs,
        );
        h.model.transferDatabase!.useLocalPathResolver(resolver.resolve);
        expect(
          await File(h.model.jobs.single.localPath).readAsString(),
          original,
        );
      },
      skip: Platform.isWindows,
    );
    test(
      'rapid clip taps across a five-minute boundary keep Undo bound to its own tap',
      () async {
        final model = _RecordingModel()
          ..workspace = h.model.workspace
          ..database = h.model.database
          ..creatorName = 'Player'
          ..activeRecordingId = 'capture';
        addTearDown(() async {
          model.database = null;
          await model.shutdown();
          model.dispose();
        });
        model.database!.beginRecording(
          RecordingRecord(
            id: 'capture',
            workspaceId: model.workspace!.id,
            creatorName: 'Player',
            sourceName: 'Gameplay',
            startUtc: DateTime.fromMicrosecondsSinceEpoch(t, isUtc: true),
          ),
        );
        final undo = await Future.wait([
          model.markLast(const Duration(seconds: 30)),
          model.markLast(const Duration(minutes: 10)),
          model.markLast(const Duration(minutes: 10)),
        ]);
        expect(model.moments.single.length, 315000000);
        expect(model.moments.single.marks, hasLength(2));
        expect(undo.last, isNull);
        expect(undo.first!(), isFalse);
        expect(undo[1]!(), isTrue);
        expect(model.moments.single.start, t + 285000000);
        expect(undo.first!(), isTrue);
        expect(model.moments, isEmpty);
      },
    );
    test(
      'cancel persists across restart, then Share explicitly requeues once',
      () async {
        await h.model.addMoment(at(0), share: true);
        final cancelled = h.model.jobs.single;
        h.model.transfers!.cancel(cancelled.id);
        await h.close();
        h = await LibraryHarness.open(root);
        await h.model.publishMoments();
        expect(h.model.jobs.single.status, TransferStatus.cancelled);
        await h.model.addMoment(at(2));
        await h.model.publishMoments();
        expect(marks(h.model.jobs.last).single.start, at(2).start);
        await h.model.publishMoments(explicit: true);
        await h.model.publishMoments(explicit: true);
        expect(h.model.jobs, hasLength(3));
        expect(h.model.jobs.first.status, TransferStatus.cancelled);
        expect(
          marks(h.model.jobs.last).map((m) => m.start),
          contains(at(0).start),
        );
        h.model.transfers!.start();
        await h.model.transfers!
            .awaitCompleted(h.model.jobs.skip(1).map((j) => j.id).toList())
            .timeout(const Duration(seconds: 6));
        h.model.sharedFiles = await h.provider.list().toList();
        expect(h.model.sharedFiles, hasLength(2));
        expect(h.model.moments, hasLength(2));
      },
    );

    test(
      'failed batch can be rebuilt even when its local JSON vanished',
      () async {
        await h.model.addMoment(at(0), share: true);
        final first = h.model.jobs.single;
        final original = await File(first.localPath).readAsString();
        await File(first.localPath).delete();
        h.model.transferDatabase!.setStatus(first.id, TransferStatus.failed);
        await h.model.publishMoments(explicit: true);
        expect(h.model.jobs.single.id, first.id);
        expect(h.model.jobs.single.status, TransferStatus.waiting);
        expect(await File(first.localPath).readAsString(), original);
        h.model.transfers!.pause(first.id);
        await h.model.publishMoments(explicit: true);
        expect(h.model.jobs.single.status, TransferStatus.paused);
      },
    );

    test(
      'overlapping share requests retain the second extension without duplicate jobs',
      () async {
        await Future.wait([
          h.model.addMoment(at(0), share: true),
          h.model.addMoment(at(2), share: true),
          h.model.publishMoments(explicit: true),
        ]);
        expect(h.model.jobs, hasLength(2));
        expect(marks(h.model.jobs.last).map((m) => m.start), [
          at(0).start,
          at(2).start,
        ]);
      },
    );

    test(
      'a missing first batch leaves its last eight entries in the next backup',
      () async {
        for (var i = 0; i < 51; i++) {
          await h.model.addMoment(at(i * 2));
        }
        await h.model.publishMoments(explicit: true);
        final jobs = h.model.jobs;
        expect(jobs, hasLength(2));
        expect(marks(jobs.first), hasLength(48));
        expect(marks(jobs.last), hasLength(11));
        expect(mergeMarks(jobs.expand(marks)), hasLength(51));
      },
    );
  });
}
