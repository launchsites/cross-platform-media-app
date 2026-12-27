import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:studio_app/local_media_removal.dart';

void main() {
  const id = '00000000-0000-4000-8000-000000000001';
  late Directory root;
  late Directory recordings;
  late Directory scoped;
  late LocalMediaRemoval removal;
  Future<LocalMediaFile> indexed(
    String name, {
    List<int> bytes = const [1, 2, 3, 4],
    LocalMediaFileKind kind = LocalMediaFileKind.prepared,
  }) async {
    final file = File(
      p.join(
        kind == LocalMediaFileKind.prepared
            ? scoped.path
            : p.join(recordings.path, 'obs'),
        name,
      ),
    );
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes);
    return LocalMediaFile(
      path: file.path,
      sizeBytes: bytes.length,
      sha256: sha256.convert(bytes).toString(),
      kind: kind,
    );
  }

  setUp(() async {
    root = await Directory.systemTemp.createTemp('studio-local-removal-');
    recordings = await Directory(p.join(root.path, 'recordings')).create();
    scoped = await Directory(p.join(recordings.path, id)).create();
    removal = LocalMediaRemoval(recordingsRoot: recordings);
  });
  tearDown(() async {
    await root.delete(recursive: true);
  });

  for (final missing in [false, true]) {
    test(
      'recovery cleanup keeps playable media and requires it to remain present (missing=$missing)',
      () async {
        final source = await indexed('Part001.fragmented.mp4');
        final play = await indexed('Part001.mp4');
        final plan = await removal.validate(
          recordingId: id,
          files: [
            source,
            LocalMediaFile(
              path: play.path,
              sizeBytes: play.sizeBytes,
              sha256: play.sha256,
              retain: true,
            ),
          ],
        );
        expect(plan.bytes, source.sizeBytes);
        expect(plan.fileCount, 1);
        if (missing) await File(play.path).delete();
        final result = await removal.remove(plan);
        expect(result.completed, !missing);
        expect(await File(source.path).exists(), missing);
        expect(await File(play.path).exists(), !missing);
      },
    );
  }
  test(
    'changed file after receipt verification is protected even at equal size',
    () async {
      final item = await indexed('Part001.mp4');
      final f = File(item.path);
      final plan = await removal.validate(
        recordingId: id,
        files: [
          LocalMediaFile(
            path: item.path,
            sizeBytes: item.sizeBytes,
            sha256: item.sha256,
            verifiedStat: await f.stat(),
          ),
        ],
      );
      expect(plan.canRemove, isTrue);
      await f.writeAsBytes([4, 3, 2, 1]);
      await f.setLastModified(DateTime.utc(2019));
      expect((await removal.remove(plan)).completed, isFalse);
      expect(await f.exists(), isTrue);
    },
  );
  test(
    'explicit indexed MP4 and journaled original are removed without scanning other footage',
    () async {
      final prepared = await indexed('Part000.mp4');
      final original = await indexed(
        'OBS-original.mkv',
        kind: LocalMediaFileKind.recordedOriginal,
      );
      final unrelated = await indexed('Keep-this.mp4', bytes: [4, 5, 6]);
      final manifest = File(p.join(scoped.path, 'Recording Manifest.json'));
      await manifest.writeAsString('{}');
      final remote = File(p.join(root.path, 'shared.mp4'));
      await remote.writeAsBytes([9, 8, 7]);
      final plan = await removal.validate(
        recordingId: id,
        files: [prepared, original, prepared],
      );
      expect(plan.canRemove, isTrue);
      expect(plan.fileCount, 2);
      expect(plan.bytes, 8);
      final result = await removal.remove(plan);
      expect(result.completed, isTrue);
      expect(result.removedCount, 2);
      expect(await File(prepared.path).exists(), isFalse);
      expect(await File(original.path).exists(), isFalse);
      expect(await File(unrelated.path).exists(), isTrue);
      expect(await manifest.exists(), isTrue);
      expect(await remote.exists(), isTrue);
      expect(await scoped.exists(), isTrue);
      expect(await recordings.exists(), isTrue);
    },
  );
  test(
    'a mismatched hash refuses the whole request before deleting good footage',
    () async {
      final good = await indexed('good.mp4');
      final bad = await indexed('bad.mp4');
      await File(bad.path).writeAsBytes([4, 3, 2, 1]);
      final plan = await removal.validate(recordingId: id, files: [good, bad]);
      expect(plan.canRemove, isFalse);
      final result = await removal.remove(plan);
      expect(result.removedCount, 0);
      expect(result.refusals, hasLength(1));
      expect(await File(good.path).exists(), isTrue);
      expect(await File(bad.path).exists(), isTrue);
    },
  );
  test(
    'a change after review is caught by complete batch revalidation',
    () async {
      final first = await indexed('first.mp4');
      final second = await indexed('second.mp4');
      final plan = await removal.validate(
        recordingId: id,
        files: [first, second],
      );
      expect(plan.canRemove, isTrue);
      await File(second.path).writeAsBytes([9, 9, 9, 9]);
      final result = await removal.remove(plan);
      expect(result.removedCount, 0);
      expect(result.completed, isFalse);
      expect(await File(first.path).exists(), isTrue);
      expect(await File(second.path).exists(), isTrue);
    },
  );
  test(
    'traversal escaped paths other UUID folders and manifests are refused',
    () async {
      final good = await indexed('part.mp4');
      final external = File(p.join(root.path, 'external.mp4'));
      await external.writeAsBytes([1, 2, 3, 4]);
      final other = await Directory(
        p.join(recordings.path, '00000000-0000-4000-8000-000000000002'),
      ).create();
      final otherFile = await File(
        p.join(other.path, 'part.mp4'),
      ).writeAsBytes([1, 2, 3, 4]);
      final manifest = await File(
        p.join(scoped.path, 'Recording Manifest.json'),
      ).writeAsBytes([1, 2, 3, 4]);
      final unsafe = [
        p.join(scoped.path, '..', id, 'part.mp4'),
        external.path,
        otherFile.path,
        manifest.path,
        recordings.path,
      ];
      for (final path in unsafe) {
        final plan = await removal.validate(
          recordingId: id,
          files: [
            good,
            LocalMediaFile(path: path, sizeBytes: 4, sha256: good.sha256),
          ],
        );
        expect(plan.canRemove, isFalse, reason: path);
        expect((await removal.remove(plan)).removedCount, 0);
      }
      expect(await File(good.path).exists(), isTrue);
      expect(await external.exists(), isTrue);
      expect(await otherFile.exists(), isTrue);
      expect(await manifest.exists(), isTrue);
    },
  );
  test('leaf and ancestor symlinks preserve every target', () async {
    if (Platform.isWindows) {
      return;
    } // Creating links requires OS developer mode/privilege.
    final good = await indexed('good.mp4');
    final external = await Directory(p.join(root.path, 'external')).create();
    final target = await File(
      p.join(external.path, 'part.mp4'),
    ).writeAsBytes([1, 2, 3, 4]);
    final leaf = await Link(
      p.join(scoped.path, 'link.mp4'),
    ).create(target.path);
    final nested = await Link(
      p.join(scoped.path, 'linked-folder'),
    ).create(external.path);
    for (final path in [leaf.path, p.join(nested.path, 'part.mp4')]) {
      final plan = await removal.validate(
        recordingId: id,
        files: [
          good,
          LocalMediaFile(path: path, sizeBytes: 4, sha256: good.sha256),
        ],
      );
      expect(plan.canRemove, isFalse);
      expect((await removal.remove(plan)).removedCount, 0);
    }
    expect(await target.exists(), isTrue);
    expect(await leaf.exists(), isTrue);
    expect(await File(good.path).exists(), isTrue);
  });
  test(
    'protected shared storage inside a recording tree cannot be removed',
    () async {
      final good = await indexed('good.mp4');
      final shared = await Directory(p.join(scoped.path, 'shared')).create();
      final remote = await File(
        p.join(shared.path, 'shared.mp4'),
      ).writeAsBytes([1, 2, 3, 4]);
      final owner = LocalMediaRemoval(
        recordingsRoot: recordings,
        protectedRoots: [shared],
      );
      final plan = await owner.validate(
        recordingId: id,
        files: [
          good,
          LocalMediaFile(path: remote.path, sizeBytes: 4, sha256: good.sha256),
        ],
      );
      expect(plan.canRemove, isFalse);
      expect((await owner.remove(plan)).removedCount, 0);
      expect(await remote.exists(), isTrue);
      expect(await File(good.path).exists(), isTrue);
    },
  );
  test('filesystem roots and plans from another owner are refused', () async {
    final file = await indexed('part.mp4');
    final plan = await removal.validate(recordingId: id, files: [file]);
    await expectLater(
      LocalMediaRemoval(recordingsRoot: recordings).remove(plan),
      throwsArgumentError,
    );
    final driveRoot = Directory(p.rootPrefix(recordings.path));
    final invalid = await LocalMediaRemoval(
      recordingsRoot: driveRoot,
    ).validate(recordingId: id, files: [file]);
    expect(invalid.canRemove, isFalse);
    expect(await File(file.path).exists(), isTrue);
  });
  test(
    'missing indexed copies are reported without inventing removed files',
    () async {
      final file = await indexed('gone.mp4');
      await File(file.path).delete();
      final plan = await removal.validate(recordingId: id, files: [file]);
      expect(plan.canRemove, isTrue);
      expect(plan.fileCount, 0);
      final result = await removal.remove(plan);
      expect(result.completed, isTrue);
      expect(result.removedCount, 0);
      expect(result.missingPaths, [file.path]);
    },
  );
}
