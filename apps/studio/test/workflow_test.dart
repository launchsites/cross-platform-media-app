import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_media/studio_media.dart';
import 'package:studio_storage/studio_storage.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';

/// Host integration evidence only: real SQLite, independently configured folder
/// providers, actual H.264/AAC media, FFmpeg reconstruction and WAV extraction.
/// No capture engine, native Files implementation or editor is substituted.
final class WorkflowParticipant {
  WorkflowParticipant._(this.model, this.provider, this.root);
  final WorkspaceController model;
  final LocalFolderProvider provider;
  final Directory root;
  static Future<WorkflowParticipant> open(
    Directory root,
    Directory shared,
    String id,
  ) async {
    await root.create(recursive: true);
    final db = StudioDatabase.open(p.join(root.path, 'metadata.sqlite'));
    final workspace = WorkspaceRecord(
      id: id,
      name: 'Friends',
      destinationPath: shared.path,
      autoShare: true,
    );
    db.saveWorkspace(workspace);
    db.writeSetting('workspaceId', id);
    db.close();
    final provider = LocalFolderProvider(id: id, root: shared);
    final model = WorkspaceController(
      applicationDirectory: root,
      recordingEngineFactory: (_) => UnsupportedRecordingEngine(),
      ffmpegExecutable: 'ffmpeg',
      ffprobeExecutable: 'ffprobe',
    );
    await model.initialize();
    expect(model.error, isNull);
    // Full application initialization establishes the foreground/runtime gate.
    // Media capture stays explicitly unavailable; all transferred fixture bytes
    // and the actual sharing/export implementations remain real.
    await model.saveWorkspace(model.workspace!);
    final deadline = DateTime.now().add(const Duration(seconds: 10));
    while (model.indexing) {
      if (DateTime.now().isAfter(deadline)) {
        throw StateError('Initial shared scan did not settle.');
      }
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    return WorkflowParticipant._(model, provider, root);
  }

  Future<void> close() async {
    await model.shutdown();
    model.dispose();
  }
}

void main() {
  late Directory fixtures;
  late List<File> parts;
  late List<MediaInfo> partInfo;
  late Directory root, shared;
  late WorkflowParticipant sender, receiver;
  const recordingId = 'gameplay-session-001';
  const participantId = '11111111-1111-4111-8111-111111111111';
  const deviceId = '22222222-2222-4222-8222-222222222222';
  final start = DateTime.utc(2026, 12, 2, 23, 59, 59);

  setUpAll(() async {
    fixtures = await Directory.systemTemp.createTemp(
      'studio-workflow-fixtures-',
    );
    final generated = await Process.run('ffmpeg', [
      '-v',
      'error',
      '-nostdin',
      '-n',
      '-f',
      'lavfi',
      '-i',
      'testsrc2=size=128x72:rate=30:duration=2',
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=440:sample_rate=48000:duration=2',
      '-f',
      'lavfi',
      '-i',
      'sine=frequency=880:sample_rate=48000:duration=2',
      '-map',
      '0:v:0',
      '-map',
      '1:a:0',
      '-map',
      '2:a:0',
      '-c:v',
      'libx264',
      '-threads',
      '1',
      '-preset',
      'ultrafast',
      '-pix_fmt',
      'yuv420p',
      '-g',
      '30',
      '-keyint_min',
      '30',
      '-sc_threshold',
      '0',
      '-bf',
      '0',
      '-c:a',
      'aac',
      '-b:a',
      '96k',
      '-shortest',
      '-f',
      'segment',
      '-segment_time',
      '1',
      '-reset_timestamps',
      '1',
      p.join(fixtures.path, 'part-%03d.mp4'),
    ], runInShell: false);
    expect(generated.exitCode, 0, reason: generated.stderr.toString());
    parts =
        (await fixtures
              .list()
              .where((f) => f is File && p.extension(f.path) == '.mp4')
              .cast<File>()
              .toList())
          ..sort((a, b) => a.path.compareTo(b.path));
    expect(parts, hasLength(2));
    final probe = MediaProbe(
      MediaToolchain(ffmpegPath: 'ffmpeg', ffprobePath: 'ffprobe'),
    );
    partInfo = [
      for (final part in parts)
        await probe.inspect(part.path, fullDecode: true),
    ];
    expect(partInfo.every((info) => info.audio.length == 2), isTrue);
  });
  tearDownAll(() async {
    await fixtures.delete(recursive: true);
  });
  setUp(() async {
    root = await Directory.systemTemp.createTemp('studio-workflow-');
    shared = await Directory(p.join(root.path, 'shared')).create();
    sender = await WorkflowParticipant.open(
      Directory(p.join(root.path, 'sender')),
      shared,
      'sender-workspace',
    );
    receiver = await WorkflowParticipant.open(
      Directory(p.join(root.path, 'receiver')),
      shared,
      'receiver-workspace',
    );
  });
  tearDown(() async {
    await sender.close();
    await receiver.close();
    await root.delete(recursive: true);
  });

  Future<void> beginSender() async {
    sender.model.database!.beginRecording(
      RecordingRecord(
        id: recordingId,
        workspaceId: sender.model.workspace!.id,
        creatorName: 'Player One',
        creatorId: participantId,
        deviceId: deviceId,
        sourceName: 'Gameplay',
        startUtc: start,
        width: 128,
        height: 72,
        fps: 30,
        videoCodec: 'h264',
        timing: CaptureTiming(
          confidence: 'deviceClockOnly',
          uncertaintyUs: 25000,
        ),
        audioTracks: [
          AudioTrackDescription(
            index: 0,
            name: 'Gameplay Audio',
            role: 'gameplay',
            codec: 'aac',
            sampleRate: 48000,
            channels: 1,
          ),
          AudioTrackDescription(
            index: 1,
            name: 'Microphone',
            role: 'microphone',
            codec: 'aac',
            sampleRate: 48000,
            channels: 1,
          ),
        ],
      ),
    );
    final workspace = sender.model.workspace!;
    sender.model.database!.writeSetting('sharing.$recordingId', {
      'autoShare': true,
      'destinationPath': workspace.destinationPath,
      'storageProviderId': workspace.storageProviderId,
      'storageDestinationId': workspace.storageDestinationId,
    });
  }

  Future<void> addSenderPart(int index) async {
    final destination = File(
      p.join(sender.root.path, 'recordings', recordingId, 'part-$index.mp4'),
    );
    await destination.parent.create(recursive: true);
    await parts[index].copy(destination.path);
    final startOffset = partInfo
        .take(index)
        .fold<int>(0, (sum, item) => sum + item.duration.inMicroseconds);
    await sender.model.database!.addReadySegment(
      SegmentRecord(
        id: '$recordingId-$index',
        recordingId: recordingId,
        sequence: index,
        path: destination.path,
        startOffsetUs: startOffset,
        endOffsetUs: startOffset + partInfo[index].duration.inMicroseconds,
        sizeBytes: await destination.length(),
        sha256: await sha256File(destination),
      ),
    );
  }

  Future<void> finaliseAndPublish() async {
    final expected = sender.model.database!
        .segments(recordingId)
        .last
        .endOffsetUs;
    sender.model.database!.markCaptureComplete(
      recordingId,
      expectedSegmentCount: 2,
      endUtc: start.add(Duration(microseconds: expected)),
    );
    await sender.model.saveWorkspace(sender.model.workspace!);
    await waitForJob(sender.model, 'manifest-$recordingId');
    await sender.model.transfers!.awaitCompleted([
      '$recordingId-0',
      '$recordingId-1',
      'manifest-$recordingId',
    ], timeout: const Duration(seconds: 20));
  }

  Future<void> publishCompleteRecording() async {
    await beginSender();
    await addSenderPart(0);
    await addSenderPart(1);
    await finaliseAndPublish();
  }

  test(
    'independent participants share parts then one action downloads, validates and prepares actual editing media',
    () async {
      await publishCompleteRecording();
      final originals = sender.model.database!.segments(recordingId);
      final originalHashes = {
        for (final segment in originals)
          segment.path: await sha256File(File(segment.path)),
      };
      await receiver.model.synchronizeLibrary();
      final remote = receiver.model.remoteRecordings.single;
      expect(remote.isComplete, isTrue);
      expect(remote.expectedSegmentCount, 2);
      expect(remote.creatorId, participantId);
      expect(remote.deviceId, deviceId);
      expect(
        remote.segments.every(
          (s) => s.remoteFile.providerId == 'receiver-workspace',
        ),
        isTrue,
      );
      expect(receiver.model.library(), isEmpty);
      final editingStatuses = <String>{};
      final downloadFractions = <double>[];
      receiver.model.transfers!.setBandwidthLimit(128 * 1024);
      receiver.model.addListener(() {
        if (receiver.model.editingProgress case final progress?) {
          editingStatuses.add(progress.status);
          final fraction = progress.fraction;
          if (fraction != null &&
              progress.status.startsWith('Downloading footage')) {
            downloadFractions.add(fraction);
          }
          expect(receiver.model.editingCanContinueOffline, isFalse);
        }
      });
      final output = await receiver.model.prepareSelectionForEditing({
        recordingId,
      }, p.join(root.path, 'Editing'));
      expect(
        editingStatuses,
        containsAllInOrder([
          'Finding footage',
          'Downloading footage',
          'Checking downloaded footage',
          'Checking source footage',
          'Joining footage',
          'Checking editing files',
          'Saving editing files',
        ]),
      );
      expect(downloadFractions, isNotEmpty);
      expect(downloadFractions.every((fraction) => fraction < 1), isTrue);
      expect(editingStatuses.any((status) => status.contains('100%')), isFalse);
      expect(receiver.model.editingProgress, isNull);
      final imported = receiver.model.database!.recording(recordingId)!;
      expect(imported.workspaceId, 'receiver-workspace');
      expect(imported.creatorId, participantId);
      expect(imported.captureComplete, isTrue);
      expect(
        receiver.model.database!.recordingMediaComplete(recordingId),
        isTrue,
      );
      expect(imported.audioTracks.map((track) => track.name), [
        'Gameplay Audio',
        'Microphone',
      ]);
      expect(imported.timing.uncertaintyUs, 25000);
      final manifest =
          jsonDecode(
                await File(
                  p.join(output, 'Recording Manifest.json'),
                ).readAsString(),
              )
              as Map;
      final exported = (manifest['recordings'] as List).single as Map;
      expect(exported['id'], recordingId);
      expect(exported['segments'], hasLength(2));
      final tracks = (exported['audioTracks'] as List).cast<Map>();
      expect(tracks.map((track) => track['name']), [
        'Gameplay Audio',
        'Microphone',
      ]);
      final video = File(p.join(output, exported['videoFile'] as String));
      final probe = await MediaProbe(
        MediaToolchain(ffmpegPath: 'ffmpeg', ffprobePath: 'ffprobe'),
      ).inspect(video.path, fullDecode: true);
      expect(probe.audio, hasLength(2));
      expect(probe.duration.inMilliseconds, closeTo(2000, 100));
      final frames = await Process.run('ffprobe', [
        '-v',
        'error',
        '-select_streams',
        'v:0',
        '-count_frames',
        '-show_entries',
        'stream=nb_read_frames',
        '-of',
        'default=nw=1:nk=1',
        video.path,
      ]);
      expect(frames.exitCode, 0);
      expect(int.parse((frames.stdout as String).trim()), 60);
      for (var i = 0; i < tracks.length; i++) {
        final wav = File(p.join(output, tracks[i]['file'] as String));
        expect(await wav.length(), greaterThan(44));
        final samples = await wavSamples(wav);
        final wanted = i == 0 ? 440 : 880, other = i == 0 ? 880 : 440;
        expect(
          toneEnergy(samples, wanted),
          greaterThan(toneEnergy(samples, other) * 20),
          reason:
              'Separate gameplay and microphone signals must not be mixed or duplicated.',
        );
      }
      expect(
        receiver.model.jobs.where(
          (job) => job.direction == TransferDirection.download,
        ),
        hasLength(2),
      );
      expect(
        receiver.model.jobs.every(
          (job) => job.status == TransferStatus.completed,
        ),
        isTrue,
      );
      for (final segment in receiver.model.database!.segments(recordingId)) {
        expect(
          await sha256File(File(segment.path)),
          originals[segment.sequence].sha256,
        );
      }
      for (final original in originalHashes.entries) {
        expect(await sha256File(File(original.key)), original.value);
      }

      // Remote index completeness can later become unknown; independently
      // validated local footage must still export without another download.
      await File(
        p.join(shared.path, recordingId, 'Recording Manifest.json'),
      ).delete();
      await receiver.model.synchronizeLibrary();
      expect(receiver.model.remoteRecordings.single.isComplete, isFalse);
      final downloaded = receiver.model.database!.segments(recordingId);
      final modified = {
        for (final part in downloaded)
          part.path: await File(part.path).lastModified(),
      };
      final again = await receiver.model.prepareSelectionForEditing({
        recordingId,
      }, p.join(root.path, 'Editing Again'));
      expect(
        await File(p.join(again, 'Recording Manifest.json')).exists(),
        isTrue,
      );
      expect(
        receiver.model.jobs.where(
          (job) => job.direction == TransferDirection.download,
        ),
        hasLength(2),
      );
      for (final entry in modified.entries) {
        expect(await File(entry.key).lastModified(), entry.value);
      }
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'cancelled download attempts and later missing local files can be recovered for editing',
    () async {
      await publishCompleteRecording();
      await receiver.model.synchronizeLibrary();
      final remote = receiver.model.remoteRecordings.single;
      receiver.model.transfers!.suspend();
      await receiver.model.downloadRecording(remote);
      final cancelled = receiver.model.jobs.firstWhere(
        (job) => job.direction == TransferDirection.download,
      );
      receiver.model.transfers!.cancel(cancelled.id);
      receiver.model.transfers!.start();
      final first = await receiver.model.prepareSelectionForEditing({
        recordingId,
      }, p.join(root.path, 'Recovered Cancelled Download'));
      expect(
        await File(p.join(first, 'Recording Manifest.json')).exists(),
        isTrue,
      );
      expect(
        receiver.model.jobs.any(
          (job) =>
              job.id == cancelled.id && job.status == TransferStatus.cancelled,
        ),
        isTrue,
      );
      final local = receiver.model.database!.segments(recordingId);
      final retained = local.last;
      final retainedTime = await File(retained.path).lastModified();
      await File(local.first.path).delete();
      final before = receiver.model.jobs.length;
      final restored = await receiver.model.prepareSelectionForEditing({
        recordingId,
      }, p.join(root.path, 'Restored Missing Local File'));
      expect(
        await File(p.join(restored, 'Recording Manifest.json')).exists(),
        isTrue,
      );
      expect(receiver.model.jobs.length, greaterThan(before));
      expect(
        await sha256File(
          File(receiver.model.database!.segments(recordingId).first.path),
        ),
        local.first.sha256,
      );
      expect(await File(retained.path).lastModified(), retainedTime);
      expect(
        receiver.model.database!.recordingMediaComplete(recordingId),
        isTrue,
      );
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'native expected count delays final publication until every independently validated part is ready',
    () async {
      await beginSender();
      await addSenderPart(0);
      final total = partInfo.fold<int>(
        0,
        (sum, info) => sum + info.duration.inMicroseconds,
      );
      sender.model.database!.markCaptureComplete(
        recordingId,
        expectedSegmentCount: 2,
        endUtc: start.add(Duration(microseconds: total)),
      );
      await sender.model.saveWorkspace(sender.model.workspace!);
      await sender.model.transfers!.awaitCompleted([
        '$recordingId-0',
      ], timeout: const Duration(seconds: 20));
      expect(
        sender.model.jobs.any((job) => job.id == 'manifest-$recordingId'),
        isFalse,
      );
      final before = (await RemoteRecordingIndex(
        receiver.provider,
      ).scan()).recordings.single;
      expect(before.isComplete, isFalse);
      expect(
        sender.model.database!.recordingMediaComplete(recordingId),
        isFalse,
      );
      await addSenderPart(1);
      await sender.model.saveWorkspace(sender.model.workspace!);
      await waitForJob(sender.model, 'manifest-$recordingId');
      await sender.model.transfers!.awaitCompleted([
        '$recordingId-1',
        'manifest-$recordingId',
      ], timeout: const Duration(seconds: 20));
      expect(
        (await RemoteRecordingIndex(
          receiver.provider,
        ).scan()).recordings.single.isComplete,
        isTrue,
      );
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );

  test(
    'missing authoritative final part prevents preparation without inventing progress or empty exports',
    () async {
      await publishCompleteRecording();
      await File(p.join(shared.path, recordingId, 'Part001.mp4')).delete();
      await receiver.model.synchronizeLibrary();
      expect(receiver.model.remoteRecordings.single.missingSegmentSequences, [
        1,
      ]);
      final output = p.join(root.path, 'Must Not Export');
      await expectLater(
        receiver.model.prepareSelectionForEditing({recordingId}, output),
        throwsStateError,
      );
      expect(receiver.model.jobs, isEmpty);
      expect(receiver.model.library(), isEmpty);
      expect(await Directory(output).exists(), isFalse);
      expect(
        sender.model.database!
            .segments(recordingId)
            .every((s) => File(s.path).existsSync()),
        isTrue,
      );
    },
  );

  test(
    'native bookmark and provider identities cannot be rebound after recording metadata exists',
    () async {
      final original = WorkspaceRecord(
        id: receiver.model.workspace!.id,
        name: 'Friends',
        storageProviderId: 'nativeFolder',
        storageDestinationId: 'bookmark-original',
        autoShare: true,
      );
      receiver.model.database!.saveWorkspace(original);
      receiver.model.workspace = original;
      receiver.model.database!.beginRecording(
        RecordingRecord(
          id: 'native-session',
          workspaceId: original.id,
          creatorName: 'Player Two',
          sourceName: 'Capture card',
          startUtc: start,
        ),
      );
      await expectLater(
        receiver.model.saveWorkspace(
          WorkspaceRecord(
            id: original.id,
            name: 'Friends',
            storageProviderId: 'nativeFolder',
            storageDestinationId: 'bookmark-other',
            autoShare: true,
          ),
        ),
        throwsStateError,
      );
      await expectLater(
        receiver.model.saveWorkspace(
          WorkspaceRecord(
            id: original.id,
            name: 'Friends',
            destinationPath: shared.path,
            autoShare: true,
          ),
        ),
        throwsStateError,
      );
      final stored = receiver.model.database!.workspaces.single;
      expect(stored.storageProviderId, 'nativeFolder');
      expect(stored.storageDestinationId, 'bookmark-original');
      expect(receiver.model.jobs, isEmpty);
    },
  );
}

Future<void> waitForJob(WorkspaceController model, String id) async {
  if (model.jobs.any((job) => job.id == id)) return;
  await model.transfers!.changes
      .firstWhere((jobs) => jobs.any((job) => job.id == id))
      .timeout(const Duration(seconds: 15));
}

Future<List<double>> wavSamples(File wav) async {
  final result = await Process.run('ffmpeg', [
    '-v',
    'error',
    '-nostdin',
    '-i',
    wav.path,
    '-ss',
    '0.1',
    '-t',
    '0.1',
    '-ac',
    '1',
    '-ar',
    '8000',
    '-f',
    'f32le',
    '-acodec',
    'pcm_f32le',
    'pipe:1',
  ], stdoutEncoding: null);
  expect(result.exitCode, 0, reason: result.stderr.toString());
  final bytes = ByteData.sublistView(
    Uint8List.fromList(result.stdout as List<int>),
  );
  return [
    for (var i = 0; i + 3 < bytes.lengthInBytes; i += 4)
      bytes.getFloat32(i, Endian.little),
  ];
}

double toneEnergy(List<double> samples, int frequency) {
  var real = 0.0, imaginary = 0.0;
  for (var i = 0; i < samples.length; i++) {
    final phase = 2 * math.pi * frequency * i / 8000;
    real += samples[i] * math.cos(phase);
    imaginary += samples[i] * math.sin(phase);
  }
  return real * real + imaginary * imaginary;
}
