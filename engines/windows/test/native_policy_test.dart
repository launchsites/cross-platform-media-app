import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:studio_windows/src/native_policy.dart';
import 'package:test/test.dart';

void main() {
  late Directory root;
  late File policy;
  late String original;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('native-policy-replace-');
    policy = File('${root.path}/policy.json');
    original = jsonEncode({
      'schemaVersion': 1,
      'durationSeconds': 300,
      'targetBytes': 1700000000,
      'generation': 'armed-generation',
    });
    await policy.writeAsString(original, flush: true);
  });
  tearDown(() async => root.delete(recursive: true));

  test(
    'serialized policy changes retain an armed generation and each acknowledged field',
    () async {
      await Future.wait([
        NativeRecordingPolicy.update(policy, {'durationSeconds': 120}),
        NativeRecordingPolicy.update(policy, {'targetBytes': 123456}),
      ]);
      final result = jsonDecode(await policy.readAsString()) as Map;
      expect(result['generation'], 'armed-generation');
      expect(result['durationSeconds'], 120);
      expect(result['targetBytes'], 123456);
      expect(await File('${policy.path}.next').exists(), false);
    },
  );

  test(
    'unrelated rename errors fail immediately without replacing or deleting policy',
    () async {
      final fault = _RenameFault(code: 2, failures: 99);
      await expectLater(
        IOOverrides.runWithIOOverrides(
          () => NativeRecordingPolicy.update(policy, {'durationSeconds': 120}),
          fault,
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(fault.attempts, 1);
      expect(fault.deletes, 0);
      expect(await policy.readAsString(), original);
      expect(await File('${policy.path}.next').exists(), true);
    },
  );

  test(
    'persistent access denial is bounded and preserves old policy plus complete stage',
    () async {
      final fault = _RenameFault(code: 5, failures: 99);
      await expectLater(
        IOOverrides.runWithIOOverrides(
          () => NativeRecordingPolicy.update(policy, {'durationSeconds': 120}),
          fault,
        ),
        throwsA(isA<FileSystemException>()),
      );
      expect(fault.attempts, Platform.isWindows ? 8 : 1);
      expect(fault.deletes, 0);
      expect(await policy.readAsString(), original);
      expect(fault.prepared.toSet(), hasLength(1));
      expect(
        (jsonDecode(await File('${policy.path}.next').readAsString())
            as Map)['durationSeconds'],
        120,
      );
      // A failed update must release its queue, retain the old acknowledged
      // settings and permit a later independent change when access returns.
      await NativeRecordingPolicy.update(policy, {'targetBytes': 123456});
      final saved = jsonDecode(await policy.readAsString()) as Map;
      expect(saved['durationSeconds'], 300);
      expect(saved['targetBytes'], 123456);
      expect(saved['generation'], 'armed-generation');
    },
  );

  test(
    'Windows transient replacement failures retry the exact prepared file only',
    () async {
      for (final code in [5, 32, 33]) {
        final fault = _RenameFault(code: code, failures: 2);
        await IOOverrides.runWithIOOverrides(
          () => NativeRecordingPolicy.update(policy, {
            'durationSeconds': 120 + code,
          }),
          fault,
        );
        expect(fault.attempts, 3);
        expect(fault.deletes, 0);
        expect(fault.prepared.toSet(), hasLength(1));
        expect(
          (jsonDecode(await policy.readAsString()) as Map)['durationSeconds'],
          120 + code,
        );
      }
    },
    skip: !Platform.isWindows,
  );

  test(
    'Windows held reader temporarily blocks atomic policy replacement then releases',
    () async {
      final reader = await policy.open();
      Future<void>? closing;
      Future<void> closeReader() => closing ??= reader.close();
      Timer? release;
      final fault = _RenameFault(
        code: 0,
        failures: 0,
        onNativeFailure: () => release ??= Timer(
          const Duration(milliseconds: 150),
          () => unawaited(closeReader()),
        ),
      );
      try {
        await IOOverrides.runWithIOOverrides(
          () => NativeRecordingPolicy.update(policy, {'durationSeconds': 120}),
          fault,
        );
        expect(fault.nativeFailures, isNotEmpty);
        expect(fault.nativeFailures, everyElement(isIn([5, 32, 33])));
        expect(fault.attempts, greaterThan(1));
        expect(fault.attempts, lessThanOrEqualTo(8));
        expect(fault.prepared.toSet(), hasLength(1));
        expect(fault.deletes, 0);
        expect(
          (jsonDecode(await policy.readAsString()) as Map)['durationSeconds'],
          120,
        );
      } finally {
        release?.cancel();
        await closeReader();
      }
    },
    skip: !Platform.isWindows,
  );
}

// Test-only rename observation/fault injection; actual stage bytes and final
// replacement are real filesystem operations. No production platform switches.
final class _RenameFault extends IOOverrides {
  _RenameFault({
    required this.code,
    required this.failures,
    this.onNativeFailure,
  });
  final int code;
  final void Function()? onNativeFailure;
  int failures, attempts = 0, deletes = 0;
  final prepared = <String>[];
  final nativeFailures = <int?>[];
  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return path.endsWith('.next') ? _PreparedFile(file, this) : file;
  }
}

final class _PreparedFile implements File {
  _PreparedFile(this.delegate, this.fault);
  final File delegate;
  final _RenameFault fault;
  @override
  String get path => delegate.path;
  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) => delegate.writeAsString(
    contents,
    mode: mode,
    encoding: encoding,
    flush: flush,
  );
  @override
  Future<File> rename(String target) async {
    fault.attempts++;
    fault.prepared.add(await delegate.readAsString());
    if (fault.failures-- > 0)
      throw FileSystemException(
        'Simulated replacement denial',
        path,
        OSError('Access denied', fault.code),
      );
    try {
      return await delegate.rename(target);
    } on FileSystemException catch (error) {
      fault.nativeFailures.add(error.osError?.errorCode);
      fault.onNativeFailure?.call();
      rethrow;
    }
  }

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    fault.deletes++;
    return delegate.delete(recursive: recursive);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
