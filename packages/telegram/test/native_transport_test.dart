import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:studio_telegram/src/native_transport.dart';
import 'package:test/test.dart';

/// This is a deliberately test-only C ABI host. It proves ownership, dispatch
/// and lifecycle behavior across actual FFI; it is not TDLib or account proof.
const _fixture = r'''
#include <stdlib.h>
#include <string.h>
typedef struct Entry { char *json; struct Entry *next; } Entry;
typedef struct { Entry *first; Entry *last; char *returned; } Fixture;
static int live = 0, wrong_version = 0, waits = 0, logs_disabled = 0;
void *td_json_client_create(void) { live++; return calloc(1, sizeof(Fixture)); }
const char *td_json_client_execute(void *unused, const char *request) {
  (void)unused;
  if (strstr(request,"commit_hash")) return wrong_version==2
    ? "{\"@type\":\"optionValueString\",\"value\":\"unreviewed-same-version-build\"}"
    : "{\"@type\":\"optionValueString\",\"value\":\"d18edaa2992e9caf2968d44b5fb8bec52ebd1e66\"}";
  if (strstr(request,"version")) return wrong_version==1
    ? "{\"@type\":\"optionValueString\",\"value\":\"2.0.0\"}"
    : "{\"@type\":\"optionValueString\",\"value\":\"1.8.71\"}";
  if (strstr(request,"logStreamEmpty")) logs_disabled++;
  return "{\"@type\":\"ok\"}";
}
void td_json_client_send(void *client, const char *request) {
  Fixture *f=client;
  Entry *entry=calloc(1,sizeof(Entry));
  if (strstr(request,"\"@type\":\"close\""))
    entry->json=strdup("{\"@type\":\"updateAuthorizationState\",\"authorization_state\":{\"@type\":\"authorizationStateClosed\"}}");
  else if(strstr(request,"\"@type\":\"invalid-fixture\""))
    entry->json=strdup("{\"@type\":99}");
  else entry->json=strdup(request);
  if(f->last) f->last->next=entry; else f->first=entry;
  f->last=entry;
}
const char *td_json_client_receive(void *client, double timeout) {
  Fixture *f=client;
  if(timeout!=0) waits++;
  free(f->returned); f->returned=NULL;
  if(!f->first) return NULL;
  Entry *entry=f->first;
  f->first=entry->next;
  if(!f->first) f->last=NULL;
  f->returned=entry->json;
  free(entry);
  return f->returned;
}
void td_json_client_destroy(void *client) {
  Fixture *f=client;
  while(f->first){Entry *e=f->first; f->first=e->next; free(e->json);free(e);}
  free(f->returned);free(f);live--;
}
int fixture_live_clients(void) { return live; }
int fixture_nonzero_waits(void) { return waits; }
int fixture_logs_disabled(void) { return logs_disabled; }
void fixture_wrong_version(int value) { wrong_version=value; }
''';

void main() {
  Directory? directory;
  String? nativePath;
  int Function()? live, waits, logsDisabled;
  void Function(int)? wrongVersion;
  setUpAll(() async {
    if (!Platform.isLinux && !Platform.isMacOS) return;
    try {
      final compiler = await Process.run('cc', ['--version']);
      if (compiler.exitCode != 0) return;
    } on ProcessException {
      return;
    }
    directory = await Directory.systemTemp.createTemp('studio-tdlib-abi-test-');
    final source = await File(
      '${directory!.path}/fixture.c',
    ).writeAsString(_fixture);
    nativePath =
        '${directory!.path}/${Platform.isMacOS ? 'fixture.dylib' : 'fixture.so'}';
    final compiled = await Process.run('cc', [
      Platform.isMacOS ? '-dynamiclib' : '-shared',
      '-fPIC',
      '-o',
      nativePath!,
      source.path,
    ], runInShell: false);
    expect(compiled.exitCode, 0, reason: compiled.stderr.toString());
    final library = DynamicLibrary.open(nativePath!);
    live = library.lookupFunction<Int32 Function(), int Function()>(
      'fixture_live_clients',
    );
    waits = library.lookupFunction<Int32 Function(), int Function()>(
      'fixture_nonzero_waits',
    );
    logsDisabled = library.lookupFunction<Int32 Function(), int Function()>(
      'fixture_logs_disabled',
    );
    wrongVersion = library
        .lookupFunction<Void Function(Int32), void Function(int)>(
          'fixture_wrong_version',
        );
  });
  tearDownAll(() async => directory?.delete(recursive: true));
  bool needFixture() {
    if (nativePath != null) return true;
    markTestSkipped(
      'The explicit C ABI fixture needs a host C compiler on Linux/macOS.',
    );
    return false;
  }

  test(
    'missing native dependency fails clearly without leaking local paths',
    () async {
      await expectLater(
        NativeTdJsonTransport.open(
          libraryPath: '/private/user-account/not-installed-tdlib.so',
        ),
        throwsA(
          isA<TdNativeUnavailable>().having(
            (error) => error.toString(),
            'safe message',
            allOf(contains('native library'), isNot(contains('user-account'))),
          ),
        ),
      );
    },
  );

  test(
    'real FFI preserves ordered UTF8 responses and never waits in native receive',
    () async {
      if (!needFixture()) return;
      final beforeLogs = logsDisabled!();
      final transport = await NativeTdJsonTransport.open(
        libraryPath: nativePath,
      );
      try {
        expect(live!(), 1);
        expect(logsDisabled!(), beforeLogs + 1);
        final received = transport.messages
            .where((m) => m['@type'] == 'echo')
            .take(130)
            .toList();
        for (var i = 0; i < 130; i++) {
          transport.send({
            '@type': 'echo',
            'sequence': i,
            'value': 'café • $i',
          });
        }
        final values = await received.timeout(const Duration(seconds: 5));
        expect(
          values.map((v) => v['sequence']),
          orderedEquals(List.generate(130, (i) => i)),
        );
        expect(values.last['value'], 'café • 129');
        expect(waits!(), 0);
      } finally {
        await transport.close();
      }
      expect(live!(), 0);
    },
  );

  test(
    'wrong native pin is rejected before creating an account client',
    () async {
      if (!needFixture()) return;
      try {
        for (final mismatch in [1, 2]) {
          wrongVersion!(mismatch);
          await expectLater(
            NativeTdJsonTransport.open(libraryPath: nativePath),
            throwsA(isA<TdNativeUnavailable>()),
          );
          expect(live!(), 0);
        }
      } finally {
        wrongVersion!(0);
      }
    },
  );

  test(
    'graceful close uses one completion and destroys its native handle',
    () async {
      if (!needFixture()) return;
      final transport = await NativeTdJsonTransport.open(
        libraryPath: nativePath,
      );
      final closed = transport.messages.firstWhere(
        (m) => m['@type'] == 'updateAuthorizationState',
      );
      final first = transport.close(), second = transport.close();
      expect(identical(first, second), isTrue);
      await first.timeout(const Duration(seconds: 5));
      expect((await closed)['authorization_state'], {
        '@type': 'authorizationStateClosed',
      });
      expect(live!(), 0);
      expect(
        () => transport.send({'@type': 'after-close'}),
        throwsA(isA<TdTransportFailure>()),
      );
      await transport.close();
    },
  );

  test(
    'oversized requests and malformed native objects surface sanitized failures',
    () async {
      if (!needFixture()) return;
      final transport = await NativeTdJsonTransport.open(
        libraryPath: nativePath,
      );
      final responseError = Completer<Object>();
      final subscription = transport.messages.listen(
        (_) {},
        onError: (Object error) {
          if (!responseError.isCompleted) responseError.complete(error);
        },
      );
      try {
        expect(
          () => transport.send({
            '@type': 'secret',
            'password': 'x' * NativeTdJsonTransport.maximumRequestBytes,
          }),
          throwsA(
            isA<TdTransportFailure>().having(
              (error) => error.toString(),
              'safe message',
              isNot(contains('password')),
            ),
          ),
        );
        transport.send({'@type': 'invalid-fixture'});
        expect(
          await responseError.future.timeout(const Duration(seconds: 5)),
          isA<TdTransportFailure>(),
        );
      } finally {
        await subscription.cancel();
        await transport.close();
      }
      expect(live!(), 0);
    },
  );
}
