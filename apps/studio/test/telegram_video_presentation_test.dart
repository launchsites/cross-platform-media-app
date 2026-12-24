import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart' show PlatformException;
import 'package:path/path.dart' as p;
import 'package:studio_app/telegram_video_presentation.dart';
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_media/studio_media.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';
import 'package:studio_storage/studio_storage.dart';
import 'package:studio_telegram/studio_telegram.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  late File original;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('studio-video-probe-');
    original = File(p.join(root.path, 'original.mp4'));
    await _ffmpeg([
      '-f',
      'lavfi',
      '-i',
      'testsrc2=size=64x48:rate=10:duration=0.3',
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=997:sample_rate=48000:duration=0.3',
      '-c:v',
      'libx264',
      '-threads',
      '1',
      '-preset',
      'ultrafast',
      '-pix_fmt',
      'yuv420p',
      '-c:a',
      'aac',
      original.path,
    ]);
  });
  tearDown(() async => root.delete(recursive: true));

  test(
    'real MP4 H264 AAC probe binds actual dimensions, duration and exact bytes',
    () async {
      final facts = await TelegramVideoInspector(
        tools: const MediaToolchain(),
      ).inspect(original.path);
      expect(facts, isNotNull);
      expect(facts!.sourceBytes, await original.length());
      expect(facts.sourceSha256, await sha256File(original));
      expect(facts.width, 64);
      expect(facts.height, 48);
      expect(facts.durationSeconds, 1);
      expect(facts.toJson()['supportsStreaming'], isFalse);
      expect(
        TelegramVideoPresentation.fromJson(facts.toJson()).sourceSha256,
        facts.sourceSha256,
      );
    },
  );

  test('accept an H.264 replay without a pixel aspect ratio tag', () async {
    final file = File(p.join(root.path, 'untagged.mp4'));
    await _ffmpeg([
      '-i',
      original.path,
      '-vf',
      'setsar=0',
      '-c:v',
      'libx264',
      '-threads',
      '1',
      '-c:a',
      'copy',
      file.path,
    ]);
    const tools = MediaToolchain();
    final media = await MediaProbe(tools).inspect(file.path, fullDecode: false);
    expect(media.video.single.raw['sample_aspect_ratio'], isNull);
    final info = await TelegramVideoInspector(tools: tools).inspect(file.path);
    expect(info?.width, 64);
    expect(info?.height, 48);
  });

  test(
    'fast-start proof survives metadata serialization for imports and recordings',
    () async {
      final file = File(p.join(root.path, 'fast.mp4'));
      await _ffmpeg([
        '-i',
        original.path,
        '-c',
        'copy',
        '-movflags',
        '+faststart',
        file.path,
      ]);
      final inspector = TelegramVideoInspector(tools: const MediaToolchain());
      for (final proof in [
        await inspector.inspect(file.path),
        await inspector.inspectSegment(
          file.path,
          await sha256File(file),
          CancellationToken(),
        ),
      ]) {
        expect(
          TelegramVideoPresentation.fromJson(proof!.toJson()).supportsStreaming,
          isTrue,
        );
      }
    },
  );
  test(
    'real unsupported containers, codecs, tracks and geometry remain documents',
    () async {
      final inspector = TelegramVideoInspector(tools: const MediaToolchain());
      final outputs = <String, List<String>>{
        'quicktime.mov': [
          '-i',
          original.path,
          '-map',
          '0',
          '-c',
          'copy',
          '-f',
          'mov',
        ],
        'renamed-matroska.mp4': [
          '-i',
          original.path,
          '-map',
          '0',
          '-c',
          'copy',
          '-f',
          'matroska',
        ],
        'mpeg4.mp4': [
          '-i',
          original.path,
          '-c:v',
          'mpeg4',
          '-threads',
          '1',
          '-c:a',
          'copy',
        ],
        'alac.mp4': ['-i', original.path, '-c:v', 'copy', '-c:a', 'alac'],
        'two-audio.mp4': [
          '-i',
          original.path,
          '-map',
          '0:v',
          '-map',
          '0:a',
          '-map',
          '0:a',
          '-c',
          'copy',
        ],
        'rotated.mp4': [
          '-display_rotation',
          '90',
          '-i',
          original.path,
          '-map',
          '0',
          '-c',
          'copy',
        ],
        'anamorphic.mp4': [
          '-i',
          original.path,
          '-vf',
          'setsar=2/1',
          '-c:v',
          'libx264',
          '-threads',
          '1',
          '-c:a',
          'copy',
        ],
      };
      for (final entry in outputs.entries) {
        final file = File(p.join(root.path, entry.key));
        await _ffmpeg([...entry.value, file.path]);
        final actual = await const MediaProbe(
          MediaToolchain(),
        ).inspect(file.path, fullDecode: false);
        if (entry.key == 'mpeg4.mp4') {
          expect(actual.video.single.codec, 'mpeg4');
        }
        if (entry.key == 'alac.mp4') expect(actual.audio.single.codec, 'alac');
        if (entry.key == 'two-audio.mp4') expect(actual.audio.length, 2);
        if (entry.key == 'rotated.mp4') {
          expect(actual.video.single.raw['side_data_list'], isNotEmpty);
        }
        if (entry.key == 'anamorphic.mp4') {
          expect(actual.video.single.raw['sample_aspect_ratio'], '2:1');
        }
        final segment = await inspector.inspectSegment(
          file.path,
          actual.sha256,
          CancellationToken(),
        );
        if (entry.key == 'two-audio.mp4') {
          expect(segment!.sourceSha256, actual.sha256);
          expect(segment.width, 64);
          expect(segment.height, 48);
          expect(segment.durationSeconds, 1);
        } else {
          expect(segment, isNull, reason: entry.key);
        }
        expect(await inspector.inspect(file.path), isNull, reason: entry.key);
      }
      final corrupt = await File(
        p.join(root.path, 'truncated.mp4'),
      ).writeAsBytes((await original.readAsBytes()).take(40).toList());
      expect(await inspector.inspect(corrupt.path), isNull);
      final project = await File(
        p.join(root.path, 'project.prproj'),
      ).writeAsString('Synthetic project fixture.');
      expect(await inspector.inspect(project.path), isNull);
      expect(await original.exists(), isTrue);
    },
  );

  test(
    'native qualification requires track, geometry and codec proof and brackets the probe with SHA',
    () async {
      final native = <String, dynamic>{
        'playable': true,
        'videoTrackCount': 1,
        'videoCodec': 'h264',
        'identityVideoTransform': true,
        'identityVideoGeometry': true,
        'audioTrackCount': 1,
        'audioCodec': 'aac',
        'width': 64,
        'height': 48,
        'durationSeconds': 0.3,
      };
      Future<TelegramVideoPresentation?> inspect(Map<String, dynamic> facts) =>
          TelegramVideoInspector(
            tools: const MediaToolchain(),
            useNative: true,
            nativeProbe: (_) async => facts,
          ).inspect(original.path);
      expect(await inspect(native), isNotNull);
      for (final bad in <String, Object>{
        'videoTrackCount': 2,
        'audioTrackCount': 2,
        'identityVideoTransform': false,
        'identityVideoGeometry': false,
        'videoCodec': 'hevc',
        'audioCodec': 'alac',
        'width': 0,
        'height': 20000,
        'durationSeconds': double.nan,
      }.entries) {
        expect(
          await inspect({...native, bad.key: bad.value}),
          isNull,
          reason: bad.key,
        );
      }
      final bytes = await original.readAsBytes();
      final mutating = TelegramVideoInspector(
        tools: const MediaToolchain(),
        useNative: true,
        nativeProbe: (_) async {
          final changed = [...bytes];
          changed[changed.length - 1] ^= 1;
          await original.writeAsBytes(changed, flush: true);
          return native;
        },
      );
      await expectLater(
        mutating.inspect(original.path),
        throwsA(isA<StateError>()),
      );
      await original.writeAsBytes(bytes, flush: true);
    },
  );

  test(
    'real MP4 clean-aperture metadata cannot manufacture identity geometry',
    () async {
      final file = await File(
        p.join(root.path, 'fractional-aperture.mp4'),
      ).writeAsBytes(_withAperture(await original.readAsBytes()));
      final decoded = await const MediaProbe(
        MediaToolchain(),
      ).inspect(file.path, fullDecode: true);
      expect(decoded.video.single.codec, 'h264');
      expect(
        await TelegramVideoInspector(
          tools: const MediaToolchain(),
        ).inspect(file.path),
        isNull,
      );
    },
  );

  test(
    'an optional native preview has a bounded wait and shutdown cancellation propagates',
    () async {
      final facts = <String, dynamic>{
        'playable': true,
        'videoTrackCount': 1,
        'videoCodec': 'h264',
        'identityVideoTransform': true,
        'identityVideoGeometry': true,
        'audioTrackCount': 1,
        'audioCodec': 'aac',
        'width': 64,
        'height': 48,
        'durationSeconds': 0.3,
      };
      final stalled = Completer<Map<String, dynamic>>();
      final cancelled = <String>[];
      final timed = TelegramVideoInspector(
        tools: const MediaToolchain(),
        useNative: true,
        probeTimeout: const Duration(milliseconds: 30),
        nativeProbe: (_) => stalled.future,
        nativeCancel: (id) async {
          cancelled.add(id);
        },
      );
      expect(
        await timed.inspect(original.path).timeout(const Duration(seconds: 2)),
        isNull,
      );
      stalled.complete(facts);
      expect(cancelled, hasLength(1));
      final pending = Completer<Map<String, dynamic>>(),
          entered = Completer<void>();
      final cancellation = MediaCancellation();
      final cancelable = TelegramVideoInspector(
        tools: const MediaToolchain(),
        useNative: true,
        nativeProbe: (_) {
          entered.complete();
          return pending.future;
        },
        nativeCancel: (id) async {
          cancelled.add(id);
        },
      );
      final inspecting = cancelable.inspect(
        original.path,
        cancellation: cancellation,
      );
      await entered.future;
      cancellation.cancel();
      await expectLater(inspecting, throwsA(isA<MediaCancelled>()));
      pending.complete(facts);
      expect(cancelled, hasLength(2));
      expect(cancelled.toSet(), hasLength(2));
    },
  );

  test(
    'source mutation cannot fall back to a changed document after unsupported facts or errors',
    () async {
      final bytes = await original.readAsBytes();
      for (final error in [false, true]) {
        final inspector = TelegramVideoInspector(
          tools: const MediaToolchain(),
          useNative: true,
          nativeProbe: (_) async {
            final changed = [...bytes];
            changed[changed.length - 1] ^= 1;
            await original.writeAsBytes(changed, flush: true);
            if (error) throw PlatformException(code: 'invalidMedia');
            return {'playable': false};
          },
        );
        await expectLater(
          inspector.inspect(original.path),
          throwsA(isA<StateError>()),
        );
        await original.writeAsBytes(bytes, flush: true);
      }
    },
  );

  test(
    'controller shutdown cancels its pending preview and never queues a changed or unchecked upload',
    () async {
      final support = await Directory(
        p.join(root.path, 'closing-app'),
      ).create();
      final shared = await Directory(
        p.join(root.path, 'closing-shared'),
      ).create();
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
      db.close();
      final entered = Completer<void>(),
          pending = Completer<Map<String, dynamic>>();
      var cancelled = 0;
      final model = WorkspaceController(
        applicationDirectory: support,
        recordingEngineFactory: (_) => UnsupportedRecordingEngine(),
        storageProviderFactory: (_) =>
            LocalFolderProvider(id: 'friends', root: shared),
        telegramVideoInspectorFactory: (tools) => TelegramVideoInspector(
          tools: tools,
          useNative: true,
          nativeProbe: (_) {
            entered.complete();
            return pending.future;
          },
          nativeCancel: (_) async {
            cancelled++;
          },
        ),
      );
      try {
        await model.initialize();
        final sharing = model.shareFile(original.path);
        await entered.future.timeout(const Duration(seconds: 2));
        expect(model.busy, isTrue);
        final closing = model.shutdown();
        await expectLater(sharing, throwsA(isA<MediaCancelled>()));
        await closing.timeout(const Duration(seconds: 2));
        expect(cancelled, 1);
        expect(model.busy, isFalse);
        final restored = TransferDatabase.open(
          p.join(support.path, 'transfers.sqlite'),
        );
        try {
          expect(restored.list(), isEmpty);
        } finally {
          restored.close();
        }
        expect(await original.exists(), isTrue);
      } finally {
        if (!pending.isCompleted) pending.complete({'playable': false});
        await model.shutdown();
        model.dispose();
      }
    },
  );

  test(
    'explicit Telegram shares persist local facts, while busy work keeps document mode',
    () async {
      final support = await Directory(p.join(root.path, 'app')).create();
      final shared = await Directory(p.join(root.path, 'shared')).create();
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
      db.close();
      final model = WorkspaceController(
        applicationDirectory: support,
        recordingEngineFactory: (_) => UnsupportedRecordingEngine(),
        storageProviderFactory: (_) =>
            LocalFolderProvider(id: 'friends', root: shared),
        ffmpegExecutable: 'ffmpeg',
        ffprobeExecutable: 'ffprobe',
      );
      try {
        await model.initialize();
        expect(model.error, isNull);
        await model.shareFile(original.path);
        final first = model.jobs.single;
        final facts = TelegramVideoPresentation.fromJson(
          first.metadata[telegramVideoPresentationKey],
        );
        expect(facts.sourceSha256, await sha256File(original));
        expect(model.busy, isFalse);
        model.busy = true;
        await model.shareFile(original.path);
        final second = model.jobs.singleWhere((j) => j.id != first.id);
        expect(
          second.metadata.containsKey(telegramVideoPresentationKey),
          isFalse,
        );
        expect(model.busy, isTrue);
        model.busy = false;
      } finally {
        await model.shutdown();
        model.dispose();
      }
    },
  );
}

Future<void> _ffmpeg(List<String> arguments) async {
  final result = await Process.run('ffmpeg', [
    '-nostdin',
    '-v',
    'error',
    '-n',
    ...arguments,
  ]);
  expect(result.exitCode, 0, reason: '${result.stderr}');
}

List<int> _withAperture(List<int> bytes, [bool entries = false]) {
  final result = <int>[];
  for (var offset = 0; offset < bytes.length;) {
    final size = ByteData.sublistView(
      Uint8List.fromList(bytes),
      offset,
      offset + 4,
    ).getUint32(0);
    final type = String.fromCharCodes(bytes.sublist(offset + 4, offset + 8));
    var payload = bytes.sublist(offset + 8, offset + size);
    if ({'moov', 'trak', 'mdia', 'minf', 'stbl'}.contains(type)) {
      payload = _withAperture(payload);
    } else if (type == 'stsd') {
      payload = [
        ...payload.take(8),
        ..._withAperture(payload.sublist(8), true),
      ];
    } else if (entries && type == 'avc1') {
      final aperture = ByteData(32);
      for (final entry in [64, 1, 48, 1, 1, 4, 0, 1].indexed) {
        aperture.setInt32(entry.$1 * 4, entry.$2);
      }
      payload = [...payload, ..._box('clap', aperture.buffer.asUint8List())];
    }
    result.addAll(_box(type, payload));
    offset += size;
  }
  return result;
}

List<int> _box(String type, List<int> payload) {
  final header = ByteData(8)..setUint32(0, payload.length + 8);
  header.buffer.asUint8List().setRange(4, 8, type.codeUnits);
  return [...header.buffer.asUint8List(), ...payload];
}
