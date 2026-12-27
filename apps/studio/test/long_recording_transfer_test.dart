import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_core/studio_core.dart';
import 'package:studio_media/studio_media.dart';
import 'package:studio_storage/studio_storage.dart';

import 'fixture_media_tools.dart';

const _partCount = 120;
const _partDuration = Duration(minutes: 1);
const _pendingLimit = 8;
const _diskLimit = 500 * 1000 * 1000;

/// Supplies the same closed-part events as capture. It never opens a device.
/// A valid MP4 free box changes each part's bytes without altering the media.
class _TimelineEngine implements RecordingEngine {
  _TimelineEngine(this.support, this.fixture);
  final Directory support;
  final Uint8List fixture;
  final _events = StreamController<EngineEvent>.broadcast(sync: true);
  static final startUtc = DateTime.utc(2026, 1, 2, 16);
  static const source = CaptureSource(
    id: 'synthetic-timeline',
    name: 'Generated color bars',
    kind: SourceKind.captureCard,
    formats: [
      CaptureFormat(index: 0, width: 96, height: 54, frameRates: [8]),
    ],
  );
  String? _id;
  int _parts = 0;
  bool _connected = false, _recording = false;

  @override
  Stream<EngineEvent> get events => _events.stream;
  @override
  bool get supportsStreaming => false;
  @override
  Future<void> connect() async => _connected = true;
  @override
  Future<List<CaptureSource>> sources({
    bool includeTestCameras = false,
  }) async => [source];
  @override
  Future<void> selectSource(
    CaptureSource selected, {
    CaptureFormat? format,
    double? fps,
  }) async {
    expect(selected.id, source.id);
  }

  @override
  Future<EngineSnapshot> snapshot() async => EngineSnapshot(
    connected: _connected,
    recording: _recording,
    duration: _partDuration * _parts,
  );

  @override
  Future<void> start(String recordingId) async {
    _id = recordingId;
    _recording = true;
    _events.add(
      EngineEvent('captureStarted', {
        'recordingId': recordingId,
        'startUTC': startUtc.toIso8601String(),
      }),
    );
  }

  Future<String> closePart() async {
    expect(_recording, isTrue);
    final directory = Directory(p.join(support.path, 'recordings', _id!));
    await directory.create(recursive: true);
    final file = File(p.join(directory.path, 'part-$_parts.mp4'));
    final marker = ByteData(12)
      ..setUint32(0, 12)
      ..setUint32(4, 0x66726565)
      ..setUint32(8, _parts);
    final contents = Uint8List(fixture.length + marker.lengthInBytes)
      ..setAll(0, fixture)
      ..setAll(fixture.length, marker.buffer.asUint8List());
    await file.writeAsBytes(contents, flush: true);
    final expectedHash = sha256.convert(contents).toString();
    final from = _partDuration * _parts;
    _parts++;
    _events.add(
      EngineEvent('segmentReady', {
        'recordingId': _id,
        'path': file.path,
        'sequence': _parts,
        'shareable': true,
        'startSeconds': from.inSeconds,
        'endSeconds': (_partDuration * _parts).inSeconds,
      }),
    );
    return expectedHash;
  }

  void lowSpaceAndHeat() {
    _events.add(EngineEvent('storage', {'availableBytes': 2200000000}));
    _events.add(EngineEvent('thermalState', {'value': 2}));
    cpuPressure(true);
  }

  void cpuPressure(bool active) {
    _events.add(EngineEvent('captureHealth', {'cpuPercent': active ? 95 : 15}));
  }

  @override
  Future<void> stop() async {
    _recording = false;
    _events.add(
      EngineEvent('recordingFinalized', {
        'recordingId': _id,
        'expectedSegmentCount': _parts,
        'endUTC': startUtc.add(_partDuration * _parts).toIso8601String(),
        'completeSequence': true,
        'successful': true,
      }),
    );
  }

  @override
  Future<void> dispose() => _events.close();
}

Future<void> _until(bool Function() ready, String what) async {
  final timer = Stopwatch()..start();
  while (!ready()) {
    if (timer.elapsed > const Duration(seconds: 25)) {
      throw TimeoutException('Timed out waiting for $what.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

Future<int> _diskBytes(Directory root) async {
  var bytes = 0;
  await for (final entity in root.list(recursive: true, followLinks: false)) {
    if (entity is File) {
      // Atomic replacements may remove the temporary filename after listing.
      final stat = await entity.stat();
      if (stat.type == FileSystemEntityType.file) bytes += stat.size;
    }
  }
  return bytes;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'two accelerated hours keep all recording parts through interrupted sharing and restart',
    () async {
      final timer = Stopwatch()..start();
      final root = await Directory.systemTemp.createTemp('studio-long-share-');
      addTearDown(() => root.delete(recursive: true));
      final support = await Directory(p.join(root.path, 'app')).create();
      final shared = await Directory(p.join(root.path, 'shared')).create();
      final fixtureFile = File(p.join(root.path, 'one-minute.mp4'));
      final generated = await Process.run('ffmpeg', [
        '-v',
        'error',
        '-nostdin',
        '-n',
        '-f',
        'lavfi',
        '-i',
        'testsrc2=size=96x54:rate=8:duration=60',
        '-f',
        'lavfi',
        '-i',
        'sine=frequency=440:sample_rate=16000:duration=60',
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
        '-b:a',
        '24k',
        '-shortest',
        fixtureFile.path,
      ]);
      expect(generated.exitCode, 0, reason: generated.stderr.toString());
      final fixture = await fixtureFile.readAsBytes();
      expect(fixture.length, inInclusiveRange(300000, 1400000));
      final media = await MediaProbe(
        const MediaToolchain(),
      ).inspect(fixtureFile.path, fullDecode: true);
      expect(media.videoDuration, _partDuration);
      expect(media.video.single.codec, 'h264');
      expect(media.audio.single.codec, 'aac');
      final fixtureHash = sha256.convert(fixture).toString();
      final transitions = <Map<String, Object?>>[];
      final expectedHashes = <String>[];
      var peakDisk = 0;
      var peakPending = 0;

      Future<void> observeDisk() async {
        peakDisk = math.max(peakDisk, await _diskBytes(root));
        expect(peakDisk, lessThan(_diskLimit));
      }

      late _TimelineEngine engine;
      WorkspaceController makeController() => WorkspaceController(
        applicationDirectory: support,
        recordingEngineFactory: (support) =>
            engine = _TimelineEngine(support, fixture),
        ffmpegExecutable: fixtureMediaTool('ffmpeg'),
        ffprobeExecutable: fixtureMediaTool('ffprobe'),
        maximumPendingTransfers: _pendingLimit,
      );

      var model = makeController();
      addTearDown(() async {
        await model.shutdown();
        model.dispose();
      });
      StreamSubscription<List<TransferJob>>? subscription;
      addTearDown(() async => subscription?.cancel());
      void watchQueue() {
        subscription = model.transfers!.changes.listen((jobs) {
          peakPending = math.max(
            peakPending,
            jobs.where((job) => !job.terminal).length,
          );
        });
      }

      await model.initialize();
      expect(model.error, isNull);
      await model.saveWorkspace(
        model.workspace!.copyWith(
          name: 'Synthetic local sharing',
          destinationPath: shared.path,
          autoShare: true,
        ),
      );
      await model.reconnect();
      await model.selectSource(
        _TimelineEngine.source,
        selectedFormat: _TimelineEngine.source.formats.single,
        rate: 8,
      );
      watchQueue();
      model.setBandwidthLimit(256 * 1024);
      model.setWaitUntilStopped(true);
      engine.lowSpaceAndHeat();
      expect(model.transfers!.holdReason, isNull);
      expect(model.captureHoldLabel, isNull);
      await model.start();
      expect(model.waitingForRecording, isTrue);
      expect(model.transfers!.holdReason, TransferHoldReason.userPaused);
      model.setWaitUntilStopped(false);
      expect(model.transfers!.holdReason, isNull);
      final id = model.activeRecordingId!;
      expect(model.recording, isTrue);

      Future<void> captureUntil(int count) async {
        while (expectedHashes.length < count) {
          expectedHashes.add(await engine.closePart());
          await _until(
            () => model.database!.segments(id).length == expectedHashes.length,
            'durable recording part ${expectedHashes.length}',
          );
          expect(model.error, isNull);
        }
        await observeDisk();
      }

      TransferJob? transfer(int sequence) =>
          model.transferDatabase!.get('$id-$sequence');

      Future<TransferJob> waitForPrefix(int sequence) async {
        await _until(() {
          final job = transfer(sequence);
          return job?.status == TransferStatus.uploading &&
              job!.transferredBytes > 0 &&
              job.transferredBytes < fixture.length + 12;
        }, 'a paced upload to have an incomplete prefix');
        return transfer(sequence)!;
      }

      Future<void> finish(int sequence) async {
        await _until(
          () => transfer(sequence) != null,
          'queue space for part ${sequence + 1}',
        );
        try {
          await model.transfers!.awaitCompleted([
            '$id-$sequence',
          ], timeout: const Duration(seconds: 25));
        } on TransferWaitFailure catch (error) {
          final job = transfer(sequence)!;
          stdout.writeln(
            jsonEncode({
              'phase': 'wait-for-upload',
              'part': sequence + 1,
              'status': job.status.name,
              'attempts': job.attempts,
              'reason': error.message,
            }),
          );
          rethrow;
        }
      }

      await captureUntil(1);
      final interrupted = await waitForPrefix(0);
      model.transfers!.setNetworkAvailable(false);
      expect(transfer(0)!.status, TransferStatus.waitingForNetwork);
      await captureUntil(30);
      expect(
        model.jobs.where((job) => !job.terminal),
        hasLength(_pendingLimit),
      );
      final lockKey = Platform.isWindows
          ? interrupted.remoteKey.toLowerCase()
          : interrupted.remoteKey;
      final partial = File(
        p.join(
          shared.path,
          '.studio-partials',
          '${sha256.convert(utf8.encode(lockKey))}.partial',
        ),
      );
      expect(await partial.length(), interrupted.transferredBytes);
      final resumeState = File('${partial.path}.json');
      expect(jsonDecode(await resumeState.readAsString()), isA<Map>());
      await resumeState.writeAsString('null', flush: true);
      transitions.add({
        'fault': 'network loss with malformed saved resume state',
        'atSimulatedMinute': 1,
        'prefixBytes': interrupted.transferredBytes,
        'queuedWhileOffline': _pendingLimit,
      });
      stdout.writeln(jsonEncode(transitions.last));
      model.setBandwidthLimit(null);
      model.transfers!.setNetworkAvailable(true);
      await finish(0);
      await finish(29);
      expect(transfer(0)!.attempts, greaterThan(interrupted.attempts));

      final away = await shared.rename(p.join(root.path, 'unmounted'));
      await captureUntil(31);
      await _until(
        () => transfer(30)?.status == TransferStatus.waitingForProvider,
        'sharing-drive retry wait',
      );
      await captureUntil(60);
      await away.rename(shared.path);
      await finish(59);
      expect(transfer(30)!.attempts, greaterThan(1));
      transitions.add({
        'fault': 'sharing folder disappeared during capture',
        'atSimulatedMinute': 31,
        'attemptsAfterRecovery': transfer(30)!.attempts,
      });
      stdout.writeln(jsonEncode(transitions.last));

      model.setBandwidthLimit(384 * 1024);
      await captureUntil(61);
      final pressurePrefix = await waitForPrefix(60);
      engine.cpuPressure(true);
      await _until(
        () => model.sharingPausedForCapture,
        'capture-priority pause',
      );
      expect(transfer(60)!.status, TransferStatus.waiting);
      model.setWaitUntilStopped(true);
      model.setWaitUntilStopped(false);
      expect(model.sharingPausedForCapture, isTrue);
      await captureUntil(90);
      transitions.add({
        'fault': 'capture-priority pause during a paced copy',
        'atSimulatedMinute': 61,
        'prefixBytes': pressurePrefix.transferredBytes,
      });
      stdout.writeln(jsonEncode(transitions.last));
      model.setBandwidthLimit(null);
      engine.cpuPressure(false);
      await finish(89);
      expect(transfer(60)!.attempts, greaterThan(pressurePrefix.attempts));

      model.transfers!.setNetworkAvailable(false);
      await captureUntil(_partCount);
      engine.lowSpaceAndHeat();
      expect(model.captureHoldLabel, 'Keeping space free for recording');
      model.setWaitUntilStopped(true);
      await model.stop();
      expect(model.captureHoldLabel, isNull);
      engine.lowSpaceAndHeat();
      expect(model.sharingPausedForCapture, isFalse);
      expect(model.waitingForRecording, isFalse);
      expect(model.transfers!.holdReason, TransferHoldReason.noNetwork);
      await _until(
        () => model.database!.recordingMediaComplete(id),
        'final recording metadata',
      );
      final pendingBeforeRestart = model.jobs.where((job) => !job.terminal);
      expect(pendingBeforeRestart, hasLength(_pendingLimit));
      expect(model.database!.segments(id), hasLength(_partCount));
      transitions.add({
        'fault': 'second network loss followed by a normal controller restart',
        'atSimulatedMinute': 120,
        'durableJobsPending': pendingBeforeRestart.length,
      });
      stdout.writeln(jsonEncode(transitions.last));
      await subscription?.cancel();
      await model.shutdown();
      model.dispose();
      model = makeController();
      await model.initialize();
      expect(model.error, isNull);
      watchQueue();

      expect(model.waitUntilStopped, isTrue);
      await finish(_partCount - 1);
      await _until(
        () => model.transferDatabase!.get('manifest-$id') != null,
        'final shared manifest queue entry',
      );
      await model.transfers!.awaitCompleted([
        'manifest-$id',
      ], timeout: const Duration(seconds: 25));
      await model.reconcileDownloads();
      final jobs = model.jobs;
      expect(jobs, hasLength(_partCount + 1));
      expect(jobs.every((j) => j.status == TransferStatus.completed), isTrue);
      expect(jobs.map((j) => j.remoteKey).toSet(), hasLength(_partCount + 1));
      expect(peakPending, _pendingLimit);

      final persisted = model.database!.recording(id)!;
      expect(persisted.status, 'completed');
      expect(persisted.startUtc, _TimelineEngine.startUtc);
      expect(
        persisted.endUtc!.difference(persisted.startUtc),
        const Duration(hours: 2),
      );
      expect(persisted.expectedSegmentCount, _partCount);
      final local = model.database!.segments(id);
      final peer = LocalFolderProvider(id: 'synthetic-peer', root: shared);
      final index = await RemoteRecordingIndex(peer).scan();
      expect(index.issues, isEmpty);
      final remote = index.recordings.single;
      expect(remote.isComplete, isTrue);
      expect(remote.hasGaps, isFalse);
      expect(remote.duration, const Duration(hours: 2));
      expect(remote.segments, hasLength(_partCount));
      expect(expectedHashes.toSet(), hasLength(_partCount));
      for (var sequence = 0; sequence < _partCount; sequence++) {
        final part = local[sequence];
        final sharedPart = remote.segments[sequence];
        expect(part.sequence, sequence);
        expect(part.startOffsetUs, _partDuration.inMicroseconds * sequence);
        expect(part.endOffsetUs, _partDuration.inMicroseconds * (sequence + 1));
        expect(part.sha256, expectedHashes[sequence]);
        expect(await sha256File(File(part.path)), expectedHashes[sequence]);
        expect(sharedPart.sequence, sequence);
        expect(sharedPart.sha256, expectedHashes[sequence]);
        expect(sharedPart.sizeBytes, part.sizeBytes);
        final published = File(
          p.joinAll([shared.path, ...sharedPart.remoteFile.key.split('/')]),
        );
        expect(await sha256File(published), expectedHashes[sequence]);
      }
      final finalMedia = await MediaProbe(
        const MediaToolchain(),
      ).inspect(local.last.path, fullDecode: true);
      expect(finalMedia.videoDuration, _partDuration);
      expect(await sha256File(fixtureFile), fixtureHash);
      final partials = Directory(p.join(shared.path, '.studio-partials'));
      expect(
        await partials
            .list()
            .where(
              (file) =>
                  file.path.endsWith('.partial') ||
                  file.path.endsWith('.partial.json'),
            )
            .toList(),
        isEmpty,
      );
      await observeDisk();
      stdout.writeln(
        jsonEncode({
          'kind': 'accelerated-recording-local-sharing-qa',
          'simulatedRecordingSeconds': remote.duration.inSeconds,
          'partSeconds': _partDuration.inSeconds,
          'localPartsHashVerified': local.length,
          'sharedPartsHashVerified': remote.segments.length,
          'completedTransferJobs': jobs.length,
          'peakPendingJobs': peakPending,
          'observedHighWaterFileBytes': peakDisk,
          'partBytes': fixture.length + 12,
          'orderedPartHashesSHA256': sha256
              .convert(utf8.encode(expectedHashes.join('\n')))
              .toString(),
          'wallMs': timer.elapsedMilliseconds,
          'transitions': transitions,
          'accountOrHardwareUsed': false,
        }),
      );
    },
    skip: Platform.environment['STUDIO_ACCELERATED_TRANSFER_QA'] == '1'
        ? false
        : 'Set STUDIO_ACCELERATED_TRANSFER_QA=1 for the generated local endurance test.',
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
