import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:studio_storage/studio_storage.dart';
import 'package:test/test.dart';

void main() {
  test(
    'a real process lock rejects conflicting publication and releases after abrupt death so the validated partial can resume',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'studio-peer-process-',
      );
      Process? writer;
      Future<String>? errors;
      try {
        final shared = await Directory('${root.path}/shared').create();
        final first = await File(
          '${root.path}/first.mp4',
        ).writeAsBytes(List.generate(1024 * 1024 + 17, (index) => index % 251));
        final conflicting = await File(
          '${root.path}/conflicting.mp4',
        ).writeAsBytes(List.filled(1024 * 1024 + 17, 42));
        final firstHash = await sha256File(first);
        final conflictingHash = await sha256File(conflicting);
        final program = await File('${root.path}/writer.dart').writeAsString('''
import 'dart:convert';
import 'dart:io';
import 'package:studio_storage/src/local_folder_provider.dart';
import 'package:studio_storage/src/provider.dart';

Future<void> main(List<String> args) async {
  final provider = LocalFolderProvider(id: 'writer-process', root: Directory(args[0]));
  var chunks = 0;
  final token = CancellationToken(beforeBytes: (_) async {
    if (++chunks == 2) {
      // One real chunk is already written while this process still owns the
      // native file lock. The test terminates this process at that boundary.
      stdout.writeln('partial-ready');
      await stdout.flush();
      await stdin.transform(utf8.decoder).first;
    }
  });
  await provider.upload(sourcePath: args[1], key: 'capture/Part000.mp4',
    cancellation: token, onProgress: (_) {});
}
''');
        final packageConfig = _packageConfig();
        writer = await Process.start(Platform.resolvedExecutable, [
          '--packages=$packageConfig',
          program.path,
          shared.path,
          first.path,
        ]);
        errors = writer.stderr.transform(utf8.decoder).join();
        expect(
          await writer.stdout
              .transform(utf8.decoder)
              .transform(const LineSplitter())
              .first
              .timeout(const Duration(seconds: 15)),
          'partial-ready',
        );
        final reader = LocalFolderProvider(
          id: 'independent-peer',
          root: shared,
        );
        expect(await reader.list().toList(), isEmpty);
        final partial =
            (await Directory('${shared.path}/.studio-partials')
                    .list()
                    .where(
                      (file) => file is File && file.path.endsWith('.partial'),
                    )
                    .cast<File>()
                    .toList())
                .single;
        expect(await partial.length(), 256 * 1024);
        final partialHash = await sha256File(partial);
        await expectLater(
          reader
              .upload(
                sourcePath: conflicting.path,
                key: 'capture/Part000.mp4',
                cancellation: CancellationToken(),
                onProgress: (_) {},
              )
              .timeout(const Duration(seconds: 3)),
          throwsA(
            isA<ProviderFailure>().having(
              (error) => error.retryable,
              'native lock contention is retryable',
              isTrue,
            ),
          ),
        );
        expect(await sha256File(partial), partialHash);
        expect(await reader.list().toList(), isEmpty);
        expect(writer.kill(ProcessSignal.sigkill), isTrue);
        expect(
          await writer.exitCode.timeout(const Duration(seconds: 10)),
          isNot(0),
        );
        expect(await errors, isEmpty);
        writer = null;

        final progress = <int>[];
        final restored = await reader.upload(
          sourcePath: first.path,
          key: 'capture/Part000.mp4',
          cancellation: CancellationToken(),
          onProgress: (value) => progress.add(value.transferredBytes),
        );
        expect(progress.first, 256 * 1024);
        expect(progress.last, await first.length());
        expect(restored.sha256, firstHash);
        expect((await reader.list().toList()).single.sha256, firstHash);
        expect(
          await sha256File(File('${shared.path}/capture/Part000.mp4')),
          firstHash,
        );
        await expectLater(
          reader.upload(
            sourcePath: conflicting.path,
            key: restored.key,
            cancellation: CancellationToken(),
            onProgress: (_) {},
          ),
          throwsA(isA<ProviderFailure>()),
        );
        expect(await sha256File(first), firstHash);
        expect(await sha256File(conflicting), conflictingHash);
        expect(
          await sha256File(File('${shared.path}/capture/Part000.mp4')),
          firstHash,
        );
      } finally {
        if (writer != null) {
          writer.kill(ProcessSignal.sigkill);
          await writer.exitCode.timeout(const Duration(seconds: 10));
          await errors;
        }
        await root.delete(recursive: true);
      }
    },
    timeout: const Timeout(Duration(seconds: 45)),
  );
}

String _packageConfig() {
  final configured = Platform.packageConfig;
  if (configured != null) return configured;
  var current = Directory.current;
  while (true) {
    final file = File('${current.path}/.dart_tool/package_config.json');
    if (file.existsSync()) return file.absolute.path;
    final parent = current.parent;
    if (parent.path == current.path) {
      throw StateError(
        'Run this test with the resolved workspace package configuration.',
      );
    }
    current = parent;
  }
}
