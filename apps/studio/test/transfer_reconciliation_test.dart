import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:studio_app/workspace_controller.dart';
import 'package:studio_database/studio_database.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';
import 'package:studio_storage/studio_storage.dart';

import 'fixture_media_tools.dart';

/// Delays actual streamed integrity verification after a real folder download.
/// All file bytes, SQLite writes, media probes and decoding remain real.
final class _HashGate extends IOOverrides {
  String? path;
  final release = Completer<void>();
  int reads = 0;
  final unexpected = <Symbol>[];

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return p.equals(path, this.path ?? '') ? _GatedFile(file, this) : file;
  }
}

final class _GatedFile implements File {
  _GatedFile(this.delegate, this.gate);
  final File delegate;
  final _HashGate gate;
  @override
  String get path => delegate.path;
  @override
  Directory get parent => delegate.parent;
  @override
  File get absolute => _GatedFile(delegate.absolute, gate);
  @override
  Future<bool> exists() => delegate.exists();
  @override
  bool existsSync() => delegate.existsSync();
  @override
  Future<int> length() => delegate.length();
  @override
  Future<FileStat> stat() => delegate.stat();
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) =>
      delegate.open(mode: mode);
  @override
  Stream<List<int>> openRead([int? start, int? end]) async* {
    gate.reads++;
    await gate.release.future;
    yield* delegate.openRead(start, end);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) {
    gate.unexpected.add(invocation.memberName);
    throw StateError(
      'Unexpected gated File operation: ${invocation.memberName}',
    );
  }
}

Future<void> _until(bool Function() done) async {
  final deadline = DateTime.now().add(const Duration(seconds: 15));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) {
      throw StateError('Synthetic transfer reconciliation did not settle.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 2));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'slow integrity checking coalesces history/progress snapshots and explicit reconciliation without losing completed downloads',
    () async {
      final ffmpeg = fixtureMediaTool('ffmpeg');
      final ffprobe = fixtureMediaTool('ffprobe');
      final root = await Directory.systemTemp.createTemp(
        'transfer-reconciliation-',
      );
      final support = await Directory(p.join(root.path, 'app')).create();
      final shared = await Directory(p.join(root.path, 'shared')).create();
      final fixture = File(p.join(root.path, 'generated.mp4'));
      final generated = await Process.run(ffmpeg, [
        '-v',
        'error',
        '-nostdin',
        '-n',
        '-f',
        'lavfi',
        '-i',
        'testsrc2=size=64x64:rate=30:duration=0.2',
        '-c:v',
        'libx264',
        '-threads',
        '1',
        '-preset',
        'ultrafast',
        '-pix_fmt',
        'yuv420p',
        fixture.path,
      ]);
      expect(generated.exitCode, 0, reason: generated.stderr.toString());
      final hash = await sha256File(fixture);
      const workspaceId = 'friends';
      final db = StudioDatabase.open(p.join(support.path, 'metadata.sqlite'));
      db.saveWorkspace(
        WorkspaceRecord(
          id: workspaceId,
          name: 'Friends',
          destinationPath: shared.path,
        ),
      );
      db.writeSetting('workspaceId', workspaceId);
      db.close();
      final transfers = TransferDatabase.open(
        p.join(support.path, 'transfers.sqlite'),
      );
      // Terminal history is deliberately larger than the configured pending cap.
      for (var i = 0; i < 128; i++) {
        final job = transfers.enqueue(
          providerId: workspaceId,
          direction: TransferDirection.upload,
          localPath: fixture.path,
          remoteKey: 'history/$i.mp4',
          metadata: {'kind': 'sharedFile'},
        );
        transfers.setStatus(job.id, TransferStatus.completed);
      }
      transfers.close();
      final provider = LocalFolderProvider(id: workspaceId, root: shared);
      final remotes = <RemoteFile>[];
      for (var i = 0; i < 2; i++) {
        final id = 'recording-$i';
        remotes.add(
          await provider.upload(
            sourcePath: fixture.path,
            key: '$id/part-0.mp4',
            cancellation: CancellationToken(),
            onProgress: (_) {},
            metadata: {
              'schemaVersion': 1,
              'recording': RecordingRecord(
                id: id,
                workspaceId: 'remote',
                creatorName: 'Synthetic QA',
                sourceName: 'Generated test pattern',
                startUtc: DateTime.utc(2026, 1, 1),
                width: 64,
                height: 64,
                fps: 30,
              ).toJson(),
              'segment': {
                'id': '$id-0',
                'recordingId': id,
                'sequence': 0,
                'path': 'part-0.mp4',
                'startOffsetUs': 0,
                'endOffsetUs': 200000,
                'sizeBytes': await fixture.length(),
                'sha256': hash,
              },
            },
          ),
        );
      }
      final gate = _HashGate();
      WorkspaceController? model;
      var notifications = 0;
      final explicit = <Future<void>>[];
      try {
        await IOOverrides.runWithIOOverrides(() async {
          final app = model = WorkspaceController(
            applicationDirectory: support,
            recordingEngineFactory: (_) => UnsupportedRecordingEngine(),
            ffmpegExecutable: ffmpeg,
            ffprobeExecutable: ffprobe,
          );
          await app.initialize();
          expect(app.error, isNull);
          await _until(() => !app.indexing);
          gate.path = p.join(support.path, 'download-0.mp4');
          final first = app.transfers!.enqueueDownload(
            providerId: workspaceId,
            remoteKey: remotes[0].key,
            expectedFile: remotes[0],
            destinationPath: gate.path!,
          );
          await app.transfers!.awaitCompleted([
            first.id,
          ], timeout: const Duration(seconds: 15));
          await _until(() {
            final importFailure = app.database!.readSetting(
              app.importErrorMarker(first.id),
            );
            if (importFailure != null) {
              throw StateError(
                'Fixture media validation failed before the hash gate: '
                '${app.error ?? importFailure}',
              );
            }
            if (app.database!.readSetting(app.importMarker(first.id)) == true &&
                gate.reads == 0) {
              throw StateError(
                'The fixture import bypassed the expected hash gate.',
              );
            }
            return gate.reads > 0;
          });
          expect(
            app.transferDatabase!.get(first.id)!.status,
            TransferStatus.completed,
          );
          final second = app.transfers!.enqueueDownload(
            providerId: workspaceId,
            remoteKey: remotes[1].key,
            expectedFile: remotes[1],
            destinationPath: p.join(support.path, 'download-1.mp4'),
          );
          await app.transfers!.awaitCompleted([
            second.id,
          ], timeout: const Duration(seconds: 15));
          app.transfers!.suspend();
          // A changing bandwidth setting emits authentic queue snapshots without
          // generating any extra remote requests or fabricated byte progress.
          for (var i = 0; i < 300; i++) {
            app.transfers!.setBandwidthLimit(100000 + i);
          }
          explicit.addAll([app.reconcileDownloads(), app.reconcileDownloads()]);
          await Future<void>.delayed(const Duration(milliseconds: 20));
          expect(
            gate.reads,
            1,
            reason:
                'Concurrent explicit requests must join the blocked import rather than duplicate its validation.',
          );
          app.addListener(() => notifications++);
          gate.release.complete();
          await Future.wait(explicit);
          // This public configuration barrier waits for the same closed-media
          // lane, so the assertion covers the entire deferred progress backlog.
          await app.saveWorkspace(app.workspace!);
          expect(
            notifications,
            lessThan(30),
            reason:
                'A slow consumer must not replay hundreds of obsolete history snapshots after recovering.',
          );
          for (final job in [first, second]) {
            expect(
              app.database!.readSetting(app.importMarker(job.id)),
              isTrue,
              reason:
                  "${job.remoteKey}: ${app.error}; unexpected=${gate.unexpected}; import=${app.database!.readSetting(app.importErrorMarker(job.id))}",
            );
            expect(
              app.database!.readSetting(app.importErrorMarker(job.id)),
              isNull,
            );
            final record = job.remoteKey.split('/').first;
            expect(app.database!.segments(record), hasLength(1));
            expect(
              await sha256File(
                File(app.database!.segments(record).single.path),
              ),
              hash,
            );
          }
          expect(gate.unexpected, isEmpty);
          stdout.writeln(
            "Reconciliation stress: history=128 events=300 downloads=2 postReleaseNotifications=$notifications",
          );
          expect(app.database!.recordings(), hasLength(2));
          expect(app.jobs.where((j) => j.terminal), hasLength(130));
        }, gate);
      } finally {
        if (!gate.release.isCompleted) gate.release.complete();
        await Future.wait(explicit);
        await model?.shutdown();
        model?.dispose();
        await root.delete(recursive: true);
      }
    },
  );

  test(
    'terminal jobs arriving at microtask handoff are ingested before their manual reconciliation completes',
    () async {
      final root = await Directory.systemTemp.createTemp('transfer-handoff-');
      final shared = await Directory(p.join(root.path, 'shared')).create();
      final support = await Directory(p.join(root.path, 'app')).create();
      final original = await File(
        p.join(root.path, 'Generated.prproj'),
      ).writeAsString('Synthetic scheduling fixture');
      final provider = LocalFolderProvider(id: 'friends', root: shared);
      final remote = await provider.upload(
        sourcePath: original.path,
        key: 'shared-files/generated/Generated.prproj',
        cancellation: CancellationToken(),
        onProgress: (_) {},
        metadata: {
          'schemaVersion': 1,
          'kind': 'sharedFile',
          'displayName': 'Generated.prproj',
        },
      );
      final db = StudioDatabase.open(p.join(support.path, 'metadata.sqlite'));
      db.saveWorkspace(
        WorkspaceRecord(
          id: 'friends',
          name: 'Friends',
          destinationPath: shared.path,
        ),
      );
      db.close();
      final app = WorkspaceController(
        applicationDirectory: support,
        recordingEngineFactory: (_) => UnsupportedRecordingEngine(),
      );
      void defer(int depth, void Function() action) {
        if (depth == 0) {
          action();
        } else {
          scheduleMicrotask(() => defer(depth - 1, action));
        }
      }

      try {
        await app.initialize();
        expect(app.error, isNull);
        await _until(() => !app.indexing);
        app.transfers!.suspend();
        // Different depths place the event before, during and after the worker's
        // final awaited pass. The producer remains an authentic durable job/event.
        for (var depth = 0; depth < 12; depth++) {
          await app.reconcileDownloads();
          final submitted = Completer<void>();
          Future<void>? manual;
          TransferJob? late;
          var armed = true;
          void changed() {
            if (!armed) return;
            armed = false;
            defer(depth, () {
              late = app.transferDatabase!.enqueue(
                id: 'handoff-$depth',
                providerId: 'friends',
                direction: TransferDirection.download,
                localPath: original.path,
                remoteKey: remote.key,
              );
              app.transferDatabase!.setStatus(
                late!.id,
                TransferStatus.completed,
                remote: remote,
              );
              manual = app.reconcileDownloads();
              submitted.complete();
            });
          }

          app.addListener(changed);
          try {
            final trigger = app.reconcileDownloads();
            await submitted.future.timeout(const Duration(seconds: 5));
            await manual!;
            expect(
              app.database!.readSetting(app.importMarker(late!.id)),
              isTrue,
              reason:
                  'The public completion barrier stranded the terminal import at microtask depth $depth.',
            );
            await trigger;
          } finally {
            app.removeListener(changed);
          }
        }
        expect(await sha256File(original), remote.sha256);
        expect(
          app.jobs.where((job) => job.status == TransferStatus.completed),
          hasLength(12),
        );
      } finally {
        await app.shutdown();
        app.dispose();
        await root.delete(recursive: true);
      }
    },
  );
}
