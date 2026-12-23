import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:studio_app/moments.dart';
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_storage/studio_storage.dart';
import 'onboarding_library_test.dart' show LibraryHarness;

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
}
