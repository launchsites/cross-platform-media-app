import 'dart:convert';
import 'dart:io';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:studio_app/nearby_send.dart';
import 'package:studio_app/local_transfer.dart';

void main() {
  late Directory root;
  setUp(() async {
    final folder = await Directory.systemTemp.createTemp('Studio LocalSend ');
    root = Directory(await folder.resolveSymbolicLinks());
  });
  tearDown(() async => root.delete(recursive: true));
  Future<void> save(String name, [String body = 'sample']) async {
    final file = File(p.join(root.path, name));
    await file.parent.create(recursive: true);
    await file.writeAsString(body);
  }

  Future<void> session(String directory, String video, {String? audio}) async {
    await save(
      p.join(directory, 'Recording Manifest.json'),
      jsonEncode({
        'schemaVersion': 1,
        'recordings': [
          {
            'videoFile': video,
            'audioTracks': [
              if (audio != null) {'file': audio},
            ],
          },
        ],
      }),
    );
  }

  test(
    'only manifest videos and audio tracks are selected, even with spaces and shell metacharacters',
    () async {
      const video = '01 A & B Gameplay.mp4';
      const audio = '01 A & B 1 Voices.wav';
      await save(video);
      await save(audio);
      await save('Private.mp4');
      await session('', video, audio: audio);
      final files = await NearbySend.exportFiles(root.path);
      expect(files, [p.join(root.path, video), p.join(root.path, audio)]);
      if (!Platform.isWindows) {
        expect(await NearbySend.prepare(root.path), isNull);
      }
    },
  );
  test(
    'batch selection preserves session order and rejects duplicate receiving names',
    () async {
      await save(
        'Sessions.json',
        jsonEncode({
          'schemaVersion': 1,
          'kind': 'editingSessionCollection',
          'sessions': [
            {'directory': 'A'},
            {'directory': 'B'},
          ],
        }),
      );
      await session('A', '01 A Gameplay.mp4');
      await session('B', '01 B Gameplay.mp4');
      await save('A/01 A Gameplay.mp4');
      await save('B/01 B Gameplay.mp4');
      expect(await NearbySend.exportFiles(root.path), hasLength(2));
      await session('B', '01 A Gameplay.mp4');
      await save('B/01 A Gameplay.mp4');
      expect(await NearbySend.exportFiles(root.path), isEmpty);
      final direct = await SendBatch.open(root.path);
      expect(direct.items.map((f) => f.name), [
        'Session 1 - 01 A Gameplay.mp4',
        'Session 2 - 01 A Gameplay.mp4',
      ]);
    },
  );
  test(
    'corrupt, incomplete or unsafe exports fall back to manual review',
    () async {
      await save('Recording Manifest.json', '{oops');
      expect(await NearbySend.exportFiles(root.path), isEmpty);
      await save('empty.mp4', '');
      await save('test.mp4');
      for (final name in [
        '../test.mp4',
        '..\\test.mp4',
        'empty.mp4',
        'test.exe',
        'missing.mp4',
        '.video-1.mp4',
      ]) {
        await session('', name);
        expect(await NearbySend.exportFiles(root.path), isEmpty);
      }
      if (!Platform.isWindows) {
        await Link(
          p.join(root.path, 'link.mp4'),
        ).create(p.join(root.path, 'test.mp4'));
        await session('', 'link.mp4');
        expect(await NearbySend.exportFiles(root.path), isEmpty);
      }
    },
  );
  test('only numbered clip exports are selected', () async {
    const folder = 'Highlights d0f8';
    await save('$folder/2 - Player B.mp4');
    await save('$folder/notes.json');
    await save('$folder/private.mp4');
    final path = p.join(root.path, folder);
    expect(await NearbySend.exportFiles(path), isEmpty);
    await save('$folder/1 - Player A.mp4');
    expect((await NearbySend.exportFiles(path)).map(p.basename), [
      '1 - Player A.mp4',
      '2 - Player B.mp4',
    ]);
  });
}
