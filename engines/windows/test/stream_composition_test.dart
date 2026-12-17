import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:studio_windows/studio_windows.dart';
import 'package:test/test.dart';

import 'support/configuration_peer.dart';

void main() {
  late ConfigurationPeer peer;
  late ObsClient client;
  late Directory root;
  late File policy;
  late ObsOverlayManager manager;
  Timer? nativeTimer;
  Future<void>? nativeWrite;
  var nativeBusy = false, nativeAvailable = true, bindingWorks = true;
  var sequence = 0;
  var firstPolicyReadDenials = 0;
  setUp(() async {
    peer = await ConfigurationPeer.start();
    client = ObsClient(
      endpoint: peer.endpoint,
      password: 'test',
      autoReconnect: false,
    );
    await client.connect();
    root = await Directory.systemTemp.createTemp('obs-stream-composition-');
    policy = File('${root.path}/policy.json');
    // A recoverable Windows sharing violation can outlast a short fixture-only
    // deadline. Exercise the same bounded readiness wait as the engine.
    manager = ObsOverlayManager(client, nativePolicyFile: policy);
    sequence = 0;
    firstPolicyReadDenials = 0;
    nativeBusy = false;
    nativeAvailable = true;
    bindingWorks = true;
    // Test-only native status producer, never a production compositor. Real Lua
    // binding order, distinct video pointers and cleanup have a separate fixture.
    nativeTimer = Timer.periodic(const Duration(milliseconds: 20), (_) {
      if (nativeBusy || !nativeAvailable) return;
      nativeBusy = true;
      nativeWrite = () async {
        if (!await policy.exists()) return;
        final denials = firstPolicyReadDenials;
        firstPolicyReadDenials = 0;
        final reader = denials == 0
            ? policy
            : _PolicyReader(policy, code: 32, failures: denials);
        final settings =
            jsonDecode(
                  await _readPolicy(
                    reader,
                    windows: Platform.isWindows || denials > 0,
                  ),
                )
                as Map;
        if (settings['streamViewEnabled'] != true) return;
        final next = File('${policy.path}.stream-view.next');
        await next.writeAsString(
          jsonEncode({
            'schemaVersion': 1,
            'supportVersion': 1,
            'sequence': ++sequence,
            'sceneName': ObsOverlayManager.streamScene,
            'enabled': true,
            'ready': true,
            'generation': settings['streamViewGeneration'],
            'bound': peer.streaming && bindingWorks,
            'boundGeneration': peer.streaming && bindingWorks
                ? settings['streamViewGeneration']
                : '',
            'error': peer.streaming && !bindingWorks ? 'bindingRefused' : '',
            'obsSessionNonce': 'test-session',
          }),
          flush: true,
        );
        await _replaceCheckpoint(
          next,
          '${policy.path}.stream-view.json',
          windows: Platform.isWindows,
        );
      }().whenComplete(() => nativeBusy = false);
    });
  });
  tearDown(() async {
    nativeTimer?.cancel();
    await nativeWrite;
    manager.dispose();
    await client.dispose();
    for (final socket in peer.sockets) {
      await socket.close();
    }
    await peer.server.close(force: true);
    await root.delete(recursive: true);
  });

  test(
    'stream-only overlay nests clean scene without modifying program while recording',
    () async {
      peer.recording = true;
      await manager.apply(
        const ObsOverlay(
          id: 'label',
          kind: ObsOverlayKind.text,
          content: 'Live',
        ),
      );
      expect(manager.supportsIndependentCleanRecording, isTrue);
      expect(
        peer.inputs['recording-overlay-label']!['scene'],
        ObsOverlayManager.streamScene,
      );
      expect(
        peer
            .sceneReferences[ObsOverlayManager.streamScene]!
            .single['sourceName'],
        'recording-workspace',
      );
      expect(
        peer.calls.any((c) => c['type'] == 'SetCurrentProgramScene'),
        isFalse,
      );
      expect(peer.calls.any((c) => c['type'] == 'StopRecord'), isFalse);
      expect(peer.recording, isTrue);
      final saved = jsonDecode(await policy.readAsString()) as Map;
      expect(saved['streamViewEnabled'], isTrue);
      expect(saved['streamViewGeneration'], matches(RegExp(r'^[a-f0-9]{32}$')));
    },
  );

  test(
    'stream view waits through transient Windows policy read denials',
    () async {
      // Seven recoverable errors take at least 700 ms before the first ACK.
      firstPolicyReadDenials = 7;
      await manager.prepareIndependentStream();
      expect(manager.supportsIndependentCleanRecording, isTrue);
    },
  );

  test(
    'changing recording scope creates destination reference before removing old scope',
    () async {
      const text = ObsOverlay(
        id: 'label',
        kind: ObsOverlayKind.text,
        content: 'Label',
      );
      await manager.apply(text, includeInRecording: true);
      peer.calls.clear();
      await manager.apply(text);
      final create = peer.calls.indexWhere(
        (c) =>
            c['type'] == 'CreateSceneItem' &&
            c['data']['sourceName'] == 'recording-overlay-label',
      );
      final remove = peer.calls.indexWhere(
        (c) =>
            c['type'] == 'RemoveSceneItem' &&
            c['data']['sceneName'] == 'recording-workspace',
      );
      expect(create, greaterThanOrEqualTo(0));
      expect(remove, greaterThan(create));
      expect(
        peer.calls.indexWhere((c) => c['type'] == 'SetInputSettings'),
        greaterThan(remove),
      );
      final clean = await client.request('GetSceneItemList', {
        'sceneName': 'recording-workspace',
      });
      expect(
        (clean['sceneItems'] as List).where(
          (i) => i['sourceName'] == 'recording-overlay-label',
        ),
        isEmpty,
      );
    },
  );

  test(
    'multilayer composition supports every native media kind and bounded visibility/order',
    () async {
      final image = File('${root.path}/overlay.png')..writeAsBytesSync([1]);
      final video = File('${root.path}/overlay.mp4')..writeAsBytesSync([1]);
      await manager.setLayers([
        const ObsOverlayLayer(
          ObsOverlay(
            id: 'title',
            kind: ObsOverlayKind.text,
            content: 'Clean label',
          ),
          includeInRecording: true,
          order: 0,
        ),
        ObsOverlayLayer(
          ObsOverlay(
            id: 'logo',
            kind: ObsOverlayKind.image,
            content: image.path,
          ),
          order: 1,
        ),
        ObsOverlayLayer(
          ObsOverlay(
            id: 'clip',
            kind: ObsOverlayKind.video,
            content: video.path,
          ),
          order: 2,
          visible: false,
        ),
        const ObsOverlayLayer(
          ObsOverlay(
            id: 'browser',
            kind: ObsOverlayKind.browser,
            content: 'https://example.org/overlay',
          ),
          order: 3,
        ),
      ]);
      expect(peer.inputs, hasLength(4));
      expect(
        peer.inputs['recording-overlay-title']!['scene'],
        'recording-workspace',
      );
      expect(
        peer.inputs['recording-overlay-browser']!['scene'],
        ObsOverlayManager.streamScene,
      );
      for (final id in ['clip', 'browser']) {
        expect(
          peer.calls.any(
            (c) =>
                c['type'] == 'SetInputMute' &&
                c['data']['inputName'] == 'recording-overlay-$id' &&
                c['data']['inputMuted'] == true,
          ),
          isTrue,
        );
        final name = 'recording-overlay-$id';
        final create = peer.calls.indexWhere(
          (c) => c['type'] == 'CreateInput' && c['data']['inputName'] == name,
        );
        final mute = peer.calls.indexWhere(
          (c) => c['type'] == 'SetInputMute' && c['data']['inputName'] == name,
        );
        expect(peer.calls[create]['data']['sceneItemEnabled'], isFalse);
        final item = peer.inputs[name]!['item'];
        final enables = peer.calls.indexWhere(
          (c) =>
              c['type'] == 'SetSceneItemEnabled' &&
              c['data']['sceneItemId'] == item &&
              c['data']['sceneItemEnabled'] == true,
        );
        if (id == 'browser') {
          expect(enables, greaterThan(mute));
        }
        if (id == 'clip') {
          expect(
            enables,
            -1,
            reason: 'A hidden layer must never flash visible.',
          );
        }
      }
      expect(
        peer.calls.where((c) => c['type'] == 'SetSceneItemIndex').length,
        greaterThanOrEqualTo(4),
      );
      expect(peer.inputs['recording-overlay-clip']!['enabled'], isFalse);
      await manager.setLayers([]);
      expect(peer.inputs, isEmpty);
      expect(
        (jsonDecode(await policy.readAsString()) as Map)['streamViewEnabled'],
        isFalse,
      );
    },
  );

  test(
    'typed counter and chat updates mutate native text rather than evaluate remote content',
    () async {
      await manager.apply(
        const ObsOverlay(
          id: 'counter',
          kind: ObsOverlayKind.text,
          content: '0',
        ),
      );
      await manager.apply(
        const ObsOverlay(
          id: 'chat',
          kind: ObsOverlayKind.text,
          content: 'Chat',
        ),
      );
      await manager.updateCounter('counter', 42, label: 'Subscribers');
      expect(
        peer.inputs['recording-overlay-counter']!['settings']['text'],
        'Subscribers 42',
      );
      await manager.replaceChatMessages('chat', [
        const ObsChatLine(author: 'Earlier', message: 'Hidden'),
        const ObsChatLine(
          author: 'Player\nInjected',
          message: '<script>literal text</script>\u0000',
        ),
      ], maximumLines: 1);
      expect(
        peer.inputs['recording-overlay-chat']!['settings']['text'],
        'Player Injected: <script>literal text</script>',
      );
      expect(
        peer.inputs['recording-overlay-chat']!['kind'],
        startsWith('text_gdiplus'),
      );
    },
  );

  test(
    'chat bursts coalesce to a bounded number of acknowledged text updates',
    () async {
      await manager.apply(
        const ObsOverlay(
          id: 'chat',
          kind: ObsOverlayKind.text,
          content: 'Chat',
        ),
      );
      peer.calls.clear();
      final updates = [
        for (var i = 0; i < 100; i++) manager.updateText('chat', 'Message $i'),
      ];
      await Future.wait(updates);
      expect(
        peer.inputs['recording-overlay-chat']!['settings']['text'],
        'Message 99',
      );
      expect(
        peer.calls.where((c) => c['type'] == 'SetInputSettings').length,
        lessThanOrEqualTo(2),
      );
    },
  );

  test(
    'unrecognised stream inputs are refused before recording or scene selection changes',
    () async {
      peer.scenes.add(ObsOverlayManager.streamScene);
      peer.sceneReferences[ObsOverlayManager.streamScene] = [
        {'sceneItemId': 99, 'sourceName': 'Private camera'},
      ];
      await expectLater(
        manager.prepareIndependentStream(),
        throwsA(isA<ObsException>()),
      );
      expect(
        peer.calls.any(
          (c) =>
              c['type'] == 'SetCurrentProgramScene' ||
              c['type'] == 'StopRecord',
        ),
        isFalse,
      );
      expect(await policy.exists(), isFalse);
    },
  );

  test(
    'native capability absence fails without adding overlays into the clean recording',
    () async {
      nativeAvailable = false;
      peer.recording = true;
      await expectLater(
        manager.apply(
          const ObsOverlay(
            id: 'title',
            kind: ObsOverlayKind.text,
            content: 'Live',
          ),
        ),
        throwsA(isA<ObsException>()),
      );
      expect(peer.inputs, isEmpty);
      expect(peer.recording, isTrue);
      expect(
        (jsonDecode(await policy.readAsString()) as Map)['streamViewEnabled'],
        isFalse,
      );
      // A rejected optional overlay setup cannot poison basic RTMP startup.
      await manager.beforeStreamStart();
      await manager.afterStreamStart();
    },
  );

  test(
    'stream controller verifies distinct-view binding and stops only failed streaming',
    () async {
      peer.recording = true;
      bindingWorks = false;
      await manager.prepareIndependentStream();
      final errors = <Object>[];
      final controller = ObsStreamingController(
        client,
        secrets: _Secrets(),
        onError: errors.add,
        composition: manager,
      );
      addTearDown(controller.dispose);
      await controller.configure(
        destination: ObsStreamDestination(
          id: 'custom',
          displayName: 'Local service',
          platform: ObsStreamPlatform.custom,
          endpoint: Uri.parse('rtmps://example.org/live'),
        ),
        streamKey: 'test-only',
      );
      await expectLater(controller.start(), throwsA(isA<ObsException>()));
      expect(peer.streaming, isFalse);
      expect(peer.recording, isTrue);
      expect(peer.calls.any((c) => c['type'] == 'StopStream'), isTrue);
      expect(peer.calls.any((c) => c['type'] == 'StopRecord'), isFalse);
    },
  );

  test(
    'a stale bound checkpoint cannot substitute for a new start acknowledgement',
    () async {
      await manager.prepareIndependentStream();
      // Freeze and drain before taking the baseline. Otherwise an in-flight
      // idle heartbeat can advance the sequence after that baseline and this
      // fixture would manufacture a fresh bound acknowledgement, not a stale one.
      nativeAvailable = false;
      await nativeWrite;
      await manager.beforeStreamStart();
      final file = File('${policy.path}.stream-view.json');
      final stale =
          jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      stale['bound'] = true;
      stale['boundGeneration'] = stale['generation'];
      await file.writeAsString(jsonEncode(stale));
      await expectLater(
        manager.afterStreamStart(),
        throwsA(isA<ObsException>()),
      );
    },
  );
  for (final invalidProof in [
    'olderSequence',
    'missingSequence',
    'newSession',
  ]) {
    test(
      'a $invalidProof checkpoint cannot acknowledge stream binding',
      () async {
        await manager.prepareIndependentStream();
        nativeAvailable = false;
        await nativeWrite;
        final file = File('${policy.path}.stream-view.json');
        final checkpoint =
            jsonDecode(await file.readAsString()) as Map<String, dynamic>;
        checkpoint['sequence'] = 100;
        await file.writeAsString(jsonEncode(checkpoint));
        await manager.beforeStreamStart();
        checkpoint['bound'] = true;
        checkpoint['boundGeneration'] = checkpoint['generation'];
        switch (invalidProof) {
          case 'olderSequence':
            checkpoint['sequence'] = 99;
          case 'missingSequence':
            checkpoint.remove('sequence');
          case 'newSession':
            checkpoint['sequence'] = 101;
            checkpoint['obsSessionNonce'] = 'different-native-session';
        }
        await file.writeAsString(jsonEncode(checkpoint));
        await expectLater(
          manager.afterStreamStart(),
          throwsA(isA<ObsException>()),
        );
      },
    );
  }
  test(
    'ordinary RTMP without requested overlays needs no native view service',
    () async {
      nativeAvailable = false;
      final controller = ObsStreamingController(
        client,
        secrets: _Secrets(),
        onError: (e) => fail('$e'),
        composition: manager,
      );
      addTearDown(controller.dispose);
      await controller.configure(
        destination: ObsStreamDestination(
          id: 'plain',
          displayName: 'Plain stream',
          platform: ObsStreamPlatform.custom,
          endpoint: Uri.parse('rtmps://example.org/live'),
        ),
        streamKey: 'test-only',
      );
      await controller.start();
      expect(peer.streaming, isTrue);
      expect(await policy.exists(), isFalse);
      expect(peer.calls.any((c) => c['type'] == 'CreateScene'), isFalse);
    },
  );
  test(
    'checkpoint fixture retries transient Windows denials with identical prepared bytes',
    () async {
      for (final code in [5, 32, 33]) {
        final destination = File('${root.path}/checkpoint-$code.json');
        final prepared = File('${destination.path}.next');
        await destination.writeAsString('{"sequence":1}', flush: true);
        await prepared.writeAsString('{"sequence":2}', flush: true);
        final stage = _CheckpointStage(prepared, code: code, failures: 2);
        await _replaceCheckpoint(stage, destination.path, windows: true);
        expect(stage.attempts, 3);
        expect(stage.prepared.toSet(), {'{"sequence":2}'});
        expect(await destination.readAsString(), '{"sequence":2}');
        expect(await prepared.exists(), false);
      }
    },
  );

  test(
    'checkpoint fixture persistent denial preserves old checkpoint and full stage',
    () async {
      final destination = File('${root.path}/checkpoint-denied.json');
      final prepared = File('${destination.path}.next');
      await destination.writeAsString('{"sequence":1}', flush: true);
      await prepared.writeAsString('{"sequence":2}', flush: true);
      final stage = _CheckpointStage(prepared, code: 5, failures: 99);
      await expectLater(
        _replaceCheckpoint(stage, destination.path, windows: true),
        throwsA(isA<FileSystemException>()),
      );
      expect(stage.attempts, 8);
      expect(stage.prepared.toSet(), {'{"sequence":2}'});
      expect(await destination.readAsString(), '{"sequence":1}');
      expect(await prepared.readAsString(), '{"sequence":2}');
    },
  );

  test(
    'checkpoint fixture does not retry other errors or non-Windows access denial',
    () async {
      for (final spec in [(2, true), (5, false)]) {
        final prepared = File(
          '${root.path}/checkpoint-unrelated-${spec.$1}-${spec.$2}.next',
        );
        await prepared.writeAsString('{"sequence":2}', flush: true);
        final stage = _CheckpointStage(prepared, code: spec.$1, failures: 99);
        await expectLater(
          _replaceCheckpoint(stage, '${prepared.path}.json', windows: spec.$2),
          throwsA(isA<FileSystemException>()),
        );
        expect(stage.attempts, 1);
        expect(await prepared.exists(), true);
      }
    },
  );

  test(
    'policy fixture retries transient Windows read denial before decoding current bytes',
    () async {
      const current =
          '{"streamViewEnabled":true,"streamViewGeneration":"current-generation"}';
      for (final code in [5, 32, 33]) {
        final file = File('${root.path}/read-policy-$code.json');
        await file.writeAsString(current, flush: true);
        final reader = _PolicyReader(file, code: code, failures: 2);
        final settings =
            jsonDecode(await _readPolicy(reader, windows: true)) as Map;
        expect(reader.attempts, 3);
        expect(settings['streamViewGeneration'], 'current-generation');
        expect(await file.readAsString(), current);
      }
    },
  );

  test(
    'policy fixture persistent read denial fails without synthesizing readiness',
    () async {
      final file = File('${root.path}/read-policy-denied.json');
      const current = '{"streamViewEnabled":false}';
      await file.writeAsString(current, flush: true);
      final reader = _PolicyReader(file, code: 32, failures: 99);
      await expectLater(
        _readPolicy(reader, windows: true),
        throwsA(isA<FileSystemException>()),
      );
      expect(reader.attempts, 8);
      expect(await file.readAsString(), current);
      expect(await File('${file.path}.stream-view.json').exists(), isFalse);
    },
  );

  test(
    'policy fixture does not retry unrelated or non-Windows read errors or malformed JSON',
    () async {
      final file = File('${root.path}/read-policy-invalid.json');
      await file.writeAsString('{invalid', flush: true);
      for (final spec in [(2, true), (13, true), (5, false), (32, false)]) {
        final reader = _PolicyReader(file, code: spec.$1, failures: 99);
        await expectLater(
          _readPolicy(reader, windows: spec.$2),
          throwsA(isA<FileSystemException>()),
        );
        expect(reader.attempts, 1);
      }
      final reader = _PolicyReader(file, code: 32, failures: 0);
      final bytes = await _readPolicy(reader, windows: true);
      expect(() => jsonDecode(bytes), throwsFormatException);
      expect(reader.attempts, 1);
      expect(await file.readAsString(), '{invalid');
    },
  );
}

class _Secrets implements EngineSecretStore {
  final values = <String, Map<String, dynamic>>{};
  @override
  Future<void> write(String id, Map<String, dynamic> value) async {
    values[id] = value;
  }

  @override
  Future<Map<String, dynamic>?> read(String id) async => values[id];
  @override
  Future<void> remove(String id) async {
    values.remove(id);
  }
}

Future<String> _readPolicy(File policy, {required bool windows}) async {
  // The synthetic producer can race an atomic policy replacement on Windows.
  // Retry only opening this generated policy; parsing still fails normally and
  // no native readiness checkpoint is emitted before a complete valid read.
  for (var attempt = 0; ; attempt++) {
    try {
      return await policy.readAsString();
    } on FileSystemException catch (error) {
      if (!windows ||
          !{5, 32, 33}.contains(error.osError?.errorCode) ||
          attempt >= 7) {
        rethrow;
      }
      await Future<void>.delayed(Duration(milliseconds: 25 * (attempt + 1)));
    }
  }
}

Future<void> _replaceCheckpoint(
  File prepared,
  String destination, {
  required bool windows,
}) async {
  // A synthetic native writer must survive the same short Windows reader lock
  // as the real safe-JSON writer. Keep the old checkpoint and this exact stage;
  // persistent denial is a visible test failure, never an invented ACK.
  for (var attempt = 0; ; attempt++) {
    try {
      await prepared.rename(destination);
      return;
    } on FileSystemException catch (error) {
      if (!windows ||
          !{5, 32, 33}.contains(error.osError?.errorCode) ||
          attempt >= 7)
        rethrow;
      await Future<void>.delayed(Duration(milliseconds: 25 * (attempt + 1)));
    }
  }
}

final class _PolicyReader implements File {
  _PolicyReader(this.delegate, {required this.code, required this.failures});
  final File delegate;
  final int code;
  int failures, attempts = 0;
  @override
  Future<String> readAsString({Encoding encoding = utf8}) async {
    attempts++;
    if (failures-- > 0) {
      throw FileSystemException(
        'Synthetic policy read denial',
        delegate.path,
        OSError('Access denied', code),
      );
    }
    return delegate.readAsString(encoding: encoding);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _CheckpointStage implements File {
  _CheckpointStage(this.delegate, {required this.code, required this.failures});
  final File delegate;
  final int code;
  int failures, attempts = 0;
  final prepared = <String>[];
  @override
  Future<File> rename(String destination) async {
    attempts++;
    prepared.add(await delegate.readAsString());
    if (failures-- > 0)
      throw FileSystemException(
        'Synthetic checkpoint replacement denial',
        delegate.path,
        OSError('Access denied', code),
      );
    return delegate.rename(destination);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
