import 'package:studio_app/voice_recovery.dart';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/services.dart';
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_storage/studio_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:studio_app/moment_voice.dart';
import 'package:studio_app/moments.dart';
import 'package:studio_database/studio_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory docs;
  late Directory folder;
  final start = DateTime.utc(2026, 12, 25).microsecondsSinceEpoch;
  final records = [
    for (final id in ['one', 'two'])
      RecordingRecord(
        id: id,
        workspaceId: 'shared',
        creatorName: 'Test',
        sourceName: 'Generated',
        startUtc: DateTime.fromMicrosecondsSinceEpoch(start, isUtc: true),
      ),
  ];
  setUp(() async {
    docs = await Directory.systemTemp.createTemp('test-voice-');
    folder = Directory(p.join(docs.path, ifWindows, 'Discord Voice'));
  });
  tearDown(() async {
    await docs.delete(recursive: true);
  });
  Future<File> write(String id, List<int> halfSeconds) async {
    final dir = await folder.create(recursive: true);
    final game = await dir.createTemp('Game-$id-');
    final size = halfSeconds.length * 48000;
    final bytes = ByteData(size + 44);
    void text(int at, String s) =>
        bytes.buffer.asUint8List().setAll(at, s.codeUnits);
    void u32(int offset, int value) =>
        bytes.setUint32(offset, value, Endian.little);
    void u16(int offset, int value) =>
        bytes.setUint16(offset, value, Endian.little);
    text(0, 'RIFF');
    u32(4, 36 + size);
    text(8, 'WAVEfmt ');
    u32(16, 16);
    u16(20, 1);
    u16(22, 1);
    u32(24, 48000);
    u32(28, 96000);
    u16(32, 2);
    u16(34, 16);
    text(36, 'data');
    u32(40, size);
    for (int i = 0; i < halfSeconds.length; i++) {
      bytes.buffer.asUint8List().fillRange(
        44 + i * 48000,
        44 + (i + 1) * 48000,
        halfSeconds[i],
      );
    }
    return File(
      p.join(game.path, 'Voices.wav'),
    ).writeAsBytes(bytes.buffer.asUint8List());
  }

  test(
    'reconnected mix preserves game time, silence and original takes',
    () async {
      final a = await write('one', [1, 2]);
      final b = await write('piece', [0, 0, 0, 3]);
      final child = await b.parent.rename(p.join(a.parent.path, 'Resume-test'));
      await joinVoiceTakes(a.parent, child, 1500000);
      final mix = await localVoiceForSharing(records.first, documents: docs);
      final data = await mix.readAsBytes();
      expect(
        [for (int i = 44; i < data.length; i += 48000) data[i]],
        [1, 2, 0, 3],
      );
      expect(await a.length(), 96044);
      expect(await File(p.join(child.path, 'Voices.wav')).length(), 192044);
    },
  );
  for (final suffix in [
    'aZ0B9x',
    '0',
    '1f',
    'a42',
    '1234',
    '123ab',
    '123abc',
    'a7b3f27',
    '4313213b',
    'ABCDEF09',
    '12345678-abcd-0123-4567-123456789abc',
  ]) {
    test('voice lookup recognizes folder suffix $suffix', () async {
      final file = await write('one', [1, 2]);
      final renamed = await file.parent.rename(
        p.join(folder.path, 'Game-one-$suffix'),
      );
      final found = await localVoiceForSharing(records.first, documents: docs);
      expect(found.path, p.join(renamed.path, 'Voices.wav'));
      await renamed.rename(p.join(folder.path, 'Game-one-$suffix-extra'));
      expect(
        await momentVoices(
          [Span(start, start + 1000000)],
          records,
          documents: docs,
        ),
        isEmpty,
      );
    });
  }
  test(
    'missing audio, partial files and unrelated sessions are ignored',
    () async {
      final ranges = [Span(start, start + 3000000)];
      expect(await momentVoices(ranges, records, documents: docs), isEmpty);
      await write('unrelated', [1, 2, 3]);
      final bad = await write('one', [2]);
      await bad.writeAsBytes([1]);
      expect(await momentVoices(ranges, records, documents: docs), isEmpty);
    },
  );
  test(
    'single dialogue lane repairs a padded interruption without doubling voices',
    () async {
      final a = await write('one', [1, 0, 0, 1]);
      final b = await write('two', [2, 2, 2]);
      final output = await momentVoices(
        [Span(start, start + 2500000)],
        records,
        documents: docs,
      );
      expect(output.map((m) => m['path']), [a.path, b.path, a.path, null]);
      expect(output.map((m) => m['offsetUs']), [0, 500000, 1500000, 0]);
      expect(output.map((m) => m['durationUs']), [
        500000,
        1000000,
        500000,
        500000,
      ]);
    },
  );
  test('discarded gaps in highlights stay discarded for dialogue', () async {
    await write('one', [1, 1, 1, 1]);
    final output = await momentVoices(
      [Span(start, start + 500000), Span(start + 1500000, start + 2000000)],
      records,
      documents: docs,
    );
    expect(output.map((m) => m['offsetUs']), [0, 1500000]);
    expect(output.map((m) => m['durationUs']), [500000, 500000]);
  });
  test(
    'optional backup repairs a local gap, unrelated and corrupted mixes stay out',
    () async {
      final first = await write('one', [1, 0, 0, 1]);
      final backup = await write('remote', [2, 2, 2]);
      final sum = await sha256File(backup);
      RemoteFile mix(String digest, RecordingRecord r) => RemoteFile(
        providerId: 'shared',
        key: 'shared-files/12345678-1234-1234-1234-123456789012/Voices.wav',
        bytes: backup.lengthSync(),
        sha256: digest,
        createdUtc: DateTime.now().toUtc(),
        metadata: {
          'kind': 'sharedFile',
          'schemaVersion': 1,
          'displayName': 'Voices.wav',
          'studioVoice': voiceReference(r, digest),
        },
      );
      final requests = <String>[];
      final coverage = await momentVoices(
        [Span(start - 1000000, start + 3000000)],
        [records.last],
        documents: docs,
        shared: [mix(sum, records.last)],
        previewOnly: true,
        download: (f) async {
          requests.add(f.sha256);
          return backup.path;
        },
      );
      expect(requests, isEmpty);
      final playback = await momentVoices(
        [Span(start + 500000, start + 2000000)],
        [records.last],
        documents: docs,
        shared: [mix(sum, records.last)],
        streamVoice: (f) async => 'http://127.0.0.1:1234/token/0.wav',
        download: (_) async => fail('Playback fetched the whole WAV'),
      );
      expect(playback.first['offsetUs'], 500000);
      expect(playback.first['durationUs'], 1000000);
      expect(playback.first['path'], endsWith('.wav'));
      expect(playback.last['path'], isNull);
      expect(coverage.map((row) => row['path']), [null, 'available', null]);
      expect(coverage.map((row) => row['durationUs']), [
        1000000,
        1500000,
        1500000,
      ]);
      final output = await momentVoices(
        [Span(start, start + 2000000)],
        records,
        documents: docs,
        shared: [
          mix(sum, records.first),
          mix('0' * 64, records.last),
          mix(sum, records.last),
        ],
        download: (f) async {
          requests.add(f.sha256);
          return backup.path;
        },
      );
      expect(requests, ['0' * 64, sum]);
      expect(output.map((x) => x['path']), [
        first.path,
        backup.path,
        first.path,
      ]);
      expect(output.map((x) => x['durationUs']), [500000, 1000000, 500000]);
    },
  );
  test(
    'sharing a game mix is opt in even with auto sharing, bound to the confirmed destination',
    () async {
      const channel = MethodChannel('plugins.flutter.io/path_provider');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async => docs.path);
      final original = await write('one', [1, 0, 0, 1]);
      await File(
        p.join(original.parent.path, 'Speaker-1.wav'),
      ).writeAsString('private');
      final db = StudioDatabase.open(p.join(docs.path, 'voice.db'));
      final identity = db.ensureLocalIdentity(displayName: 'Sample');
      final dir = await Directory(p.join(docs.path, 'Shared')).create();
      final w = WorkspaceRecord(
        id: 'shared',
        name: 'Test',
        autoShare: true,
        destinationPath: dir.path,
      );
      db.saveWorkspace(w);
      db.beginRecording(
        RecordingRecord(
          id: 'one',
          workspaceId: w.id,
          creatorName: 'Sample',
          creatorId: identity.participantId,
          deviceId: identity.deviceId,
          sourceName: 'Test',
          startUtc: DateTime.utc(2026, 12, 25),
        ),
      );
      db.finishRecording(
        'one',
        endUtc: DateTime.utc(2026, 12, 25, 0, 0, 2),
        status: 'interrupted',
      );
      final jobs = TransferDatabase.open(p.join(docs.path, 'queue.db'));
      final model = WorkspaceController()
        ..database = db
        ..transferDatabase = jobs
        ..support = docs
        ..identity = identity
        ..workspace = w
        ..transfers = TransferQueue(
          database: jobs,
          providers: {w.id: LocalFolderProvider(id: w.id, root: dir)},
        );
      try {
        expect(model.jobs, isEmpty);
        await model.shareRecordingVoice(
          'one',
          confirm: (warning) async {
            expect(warning, contains('entire Discord conversation'));
            expect(warning, contains('access to the shared folder'));
            return false;
          },
        );
        expect(model.jobs, isEmpty);
        await expectLater(
          model.shareRecordingVoice(
            'one',
            confirm: (_) async {
              model.workspace = null;
              return true;
            },
          ),
          throwsStateError,
        );
        expect(model.jobs, isEmpty);
        model.workspace = w;
        await model.shareRecordingVoice('one', confirm: (_) async => true);
        final queued = model.jobs.single;
        expect(queued.remoteKey, endsWith('/Voices.wav'));
        expect(
          await sha256File(File(queued.localPath)),
          await sha256File(original),
        );
        expect(
          queued.metadata['studioVoice'],
          voiceReference(db.recording('one')!, await sha256File(original)),
        );
        await expectLater(
          model.shareRecordingVoice('one', confirm: (_) async => true),
          throwsStateError,
        );
        expect(await dir.list().toList(), isEmpty);
      } finally {
        messenger.setMockMethodCallHandler(channel, null);
        await model.shutdown();
        model.dispose();
      }
    },
  );
}

String get ifWindows => Platform.isWindows ? 'Studio' : '';
