import 'dart:io';
import 'dart:async';
import 'dart:convert';
import 'package:studio_windows/studio_windows.dart';
import 'package:test/test.dart';
import 'support/configuration_peer.dart';

class MemorySecrets implements EngineSecretStore {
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

class TestDisk implements RecordingDiskProbe {
  int bytes = 10 * 1024 * 1024 * 1024;
  @override
  Future<DiskCapacity> capacity(Directory directory) async =>
      DiskCapacity(bytes, 100 * 1024 * 1024 * 1024);
}

void main() {
  late ConfigurationPeer peer;
  late ObsClient client;
  setUp(() async {
    peer = await ConfigurationPeer.start();
    client = ObsClient(
      endpoint: peer.endpoint,
      password: 'password',
      autoReconnect: false,
    );
    await client.connect();
  });
  tearDown(() async {
    await client.dispose();
    await peer.dispose();
  });
  test(
    'record commands wait for actual output transitions after accepted dispatch',
    () async {
      peer.startRecordActivates = false;
      final start = Timer(
        const Duration(milliseconds: 150),
        () => peer.recording = true,
      );
      addTearDown(start.cancel);
      await client.startRecording();
      expect(client.state!.recording, isTrue);
      peer.stopRecordDeactivates = false;
      final stop = Timer(
        const Duration(milliseconds: 150),
        () => peer.recording = false,
      );
      addTearDown(stop.cancel);
      await client.stopRecording();
      expect(client.state!.recording, isFalse);
      expect(
        peer.calls.where((call) => call['type'] == 'StartRecord'),
        hasLength(1),
      );
      expect(
        peer.calls.where((call) => call['type'] == 'StopRecord'),
        hasLength(1),
      );
    },
  );
  test(
    'managed reconnect preflight recovers actual state without replaying starts',
    () async {
      var invocations = 0;
      client.reconnectFactory = () async {
        invocations++;
        return ObsClient(
          endpoint: peer.endpoint,
          password: 'password',
          autoReconnect: false,
        );
      };
      // This test client disables timers; explicit reconnection still uses the
      // exact same preflight and preserves running engine outputs.
      peer.recording = true;
      await peer.sockets.last.close();
      for (var attempt = 0; attempt < 30 && client.connected; attempt++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await client.connect();
      expect(invocations, 1);
      expect(client.state!.recording, isTrue);
      expect(
        peer.calls.where((call) => call['type'] == 'StartRecord'),
        isEmpty,
      );
      expect(peer.calls.where((call) => call['type'] == 'StopRecord'), isEmpty);
    },
  );
  test(
    'intentional idle shutdown can suspend automatic engine respawn',
    () async {
      final other = ObsClient(endpoint: peer.endpoint, password: 'password');
      addTearDown(other.dispose);
      var invocations = 0;
      other.reconnectFactory = () async {
        invocations++;
        return ObsClient(
          endpoint: peer.endpoint,
          password: 'password',
          autoReconnect: false,
        );
      };
      await other.connect();
      other.suspendAutomaticReconnect();
      await peer.sockets.last.close();
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      expect(invocations, 0);
      expect(other.connected, isFalse);
    },
  );

  test(
    'named audio slots route mix and isolated sources without duplicate process audio',
    () async {
      final mixer = ObsAudioMixer(client, onError: (e) => fail('$e'));
      addTearDown(mixer.dispose);
      final game = (await mixer.choices(ObsAudioSlot.game)).first;
      final voice = (await mixer.choices(ObsAudioSlot.voiceChat))[1];
      final microphones = await mixer.choices(ObsAudioSlot.microphone);
      expect(microphones.map((v) => v.value), isNot(contains('default')));
      await mixer.select(game);
      await mixer.select(microphones.single);
      await mixer.select(voice);
      expect(
        peer.inputs[ObsAudioMixer.sourceName(ObsAudioSlot.game)]!['tracks'],
        {'1': true, '2': true, '3': false, '4': false, '5': false, '6': false},
      );
      expect(
        peer.inputs[ObsAudioMixer.sourceName(
          ObsAudioSlot.microphone,
        )]!['tracks']['3'],
        isTrue,
      );
      expect(
        peer.inputs[ObsAudioMixer.sourceName(
          ObsAudioSlot.voiceChat,
        )]!['tracks']['4'],
        isTrue,
      );
      final duplicate = (await mixer.choices(ObsAudioSlot.additional1)).first;
      await expectLater(mixer.select(duplicate), throwsA(isA<ObsException>()));
      expect(
        peer.calls
            .where(
              (c) =>
                  c['type'] == 'SetInputMute' &&
                  c['data']['inputName'] == 'Default desktop',
            )
            .last['data']['inputMuted'],
        isTrue,
      );
    },
  );
  test(
    'speech filters, optional sidechains and extra track are real documented protocol settings',
    () async {
      final mixer = ObsAudioMixer(client, onError: (e) => fail('$e'));
      addTearDown(mixer.dispose);
      await mixer.select((await mixer.choices(ObsAudioSlot.game)).first);
      await mixer.select((await mixer.choices(ObsAudioSlot.microphone)).single);
      await mixer.select((await mixer.choices(ObsAudioSlot.additional1))[2]);
      await mixer.applyProcessing(
        const ObsAudioProcessing(noiseSuppression: true, duckGame: true),
      );
      final gameFilters =
          peer.filters[ObsAudioMixer.sourceName(ObsAudioSlot.game)]!;
      expect(
        gameFilters['recording-processing-duck-microphone']!['settings']['sidechain_source'],
        ObsAudioMixer.sourceName(ObsAudioSlot.microphone),
      );
      expect(
        gameFilters['recording-processing-duck-microphone']!['enabled'],
        isTrue,
      );
      expect(
        peer.filters[ObsAudioMixer.sourceName(
          ObsAudioSlot.microphone,
        )]!['recording-processing-noise']!['settings']['method'],
        'rnnoise',
      );
      expect(peer.profileParameters['RecTracks'], '23');
    },
  );
  test(
    'only selected audio tracks are encoded and HDMI/process game audio do not double',
    () async {
      final mixer = ObsAudioMixer(client, onError: (error) => fail('$error'));
      addTearDown(mixer.dispose);
      await mixer.syncTrackMask();
      expect(peer.profileParameters['RecTracks'], '1');
      await mixer.select((await mixer.choices(ObsAudioSlot.microphone)).single);
      expect(peer.profileParameters['RecTracks'], '5');
      peer.inputs['recording-workspace-captureCard'] = {
        'kind': 'dshow_input',
        'settings': <String, dynamic>{},
        'item': 42,
      };
      await mixer.setExternalGameplayAudio(true);
      expect(peer.profileParameters['RecTracks'], '7');
      expect(peer.inputs['recording-workspace-captureCard']!['muted'], isFalse);
      await mixer.select((await mixer.choices(ObsAudioSlot.game)).first);
      expect(peer.inputs['recording-workspace-captureCard']!['muted'], isTrue);
      expect(peer.profileParameters['RecTracks'], '7');
    },
  );

  test('reconnecting a muted mic never asks OBS to unmute it', () async {
    final mixer = ObsAudioMixer(client, onError: (error) => fail('$error'));
    addTearDown(mixer.dispose);
    const slot = ObsAudioSlot.microphone;
    await mixer.select((await mixer.choices(slot)).single, muted: true);
    expect(
      peer.calls
          .where(
            (c) =>
                c['type'] == 'SetInputMute' &&
                c['data']['inputName'] == ObsAudioMixer.sourceName(slot),
          )
          .map((c) => c['data']['inputMuted']),
      [true],
    );
    expect(peer.profileParameters['RecTracks'], '1');
    await mixer.enabled(slot, true);
    expect(peer.profileParameters['RecTracks'], '5');
  });

  test(
    'disabled microphones leave no isolated track when the next recording starts',
    () async {
      final mixer = ObsAudioMixer(client, onError: (error) => fail('$error'));
      addTearDown(mixer.dispose);
      await mixer.select((await mixer.choices(ObsAudioSlot.microphone)).single);
      expect(peer.profileParameters['RecTracks'], '5');
      await mixer.enabled(ObsAudioSlot.microphone, false);
      expect(peer.profileParameters['RecTracks'], '1');
      await mixer.enabled(ObsAudioSlot.microphone, true);
      peer.recording = true;
      await mixer.enabled(ObsAudioSlot.microphone, false);
      expect(
        peer.profileParameters['RecTracks'],
        '5',
      ); // Current container stays valid.
      peer.recording = false;
      await mixer.syncTrackMask();
      expect(peer.profileParameters['RecTracks'], '1');
    },
  );
  test(
    'confirmed external game input gets game gain/limiting/ducking and can be disabled',
    () async {
      final mixer = ObsAudioMixer(client, onError: (error) => fail('$error'));
      addTearDown(mixer.dispose);
      await mixer.select((await mixer.choices(ObsAudioSlot.microphone)).single);
      peer.inputs['recording-workspace-captureCard'] = {
        'kind': 'dshow_input',
        'settings': <String, dynamic>{},
        'item': 42,
      };
      await mixer.setExternalGameplayAudio(true);
      await mixer.applyProcessing(const ObsAudioProcessing(duckGame: true));
      final filters = peer.filters['recording-workspace-captureCard']!;
      expect(
        filters['recording-processing-limit']!['settings']['threshold'],
        -18.0,
      );
      expect(
        filters['recording-processing-duck-microphone']!['enabled'],
        isTrue,
      );
      await mixer.enabled(ObsAudioSlot.game, false);
      expect(peer.inputs['recording-workspace-captureCard']!['muted'], isTrue);
      expect(peer.profileParameters['RecTracks'], '5');
    },
  );
  test(
    'DirectShow modes come from dependent driver properties; probes keep hardware inactive',
    () async {
      final sources = ObsSourceManager(client);
      final card = (await sources.discover(
        WindowsSourceKind.captureCard,
      )).single;
      final modes = await sources.cardFormats(card);
      expect(modes, hasLength(3));
      expect(modes.first.width, 1920);
      expect(modes.first.fps, closeTo(30, .01));
      expect(modes.any((mode) => mode.width == 1920 && mode.fps > 50), isFalse);
      expect(modes.any((mode) => mode.width > 1920), isFalse);
      expect(
        peer.inputs['recording-workspace-captureCard']!['settings']['active'],
        isFalse,
      );
      expect(
        peer.calls.where(
          (call) => call['type'] == 'PressInputPropertiesButton',
        ),
        isEmpty,
      );
      await sources.selectCardFormat(card, modes.first);
      final settings =
          peer.inputs['recording-workspace-captureCard']!['settings'];
      expect(settings['resolution'], '1920x1080');
      expect(settings['frame_interval'], 333333);
      expect(settings['video_format'], 11);
      expect(settings['active'], isTrue);
      expect(settings['use_custom_audio_device'], isFalse);
      expect(modes.first.toJson()['hardwareVerified'], isFalse);
    },
  );
  test(
    'capture audio is unknown until recent matching native state; custom input is explicit',
    () async {
      final sources = ObsSourceManager(client);
      final card = (await sources.discover(
        WindowsSourceKind.captureCard,
      )).single;
      await sources.selectCardFormat(
        card,
        (await sources.cardFormats(card)).first,
      );
      final temp = await Directory.systemTemp.createTemp('capture-state-test');
      addTearDown(() => temp.delete(recursive: true));
      final stateFile = File('${temp.path}/state.json');
      expect(
        (await sources.cardAudioState(
          card,
          nativeStateFile: stateFile,
        )).configured,
        isFalse,
      );
      await stateFile.writeAsString(
        jsonEncode({
          'schemaVersion': 1,
          'videoDeviceId': 'other-card',
          'customAudio': false,
          'audioConfigured': true,
          'sourceShowing': true,
        }),
      );
      expect(
        (await sources.cardAudioState(
          card,
          nativeStateFile: stateFile,
        )).checked,
        isFalse,
      );
      await stateFile.writeAsString(
        jsonEncode({
          'schemaVersion': 1,
          'videoDeviceId': card.value,
          'customAudio': false,
          'audioConfigured': true,
          'sourceShowing': true,
        }),
      );
      expect(
        (await sources.cardAudioState(
          card,
          nativeStateFile: stateFile,
        )).configured,
        isTrue,
      );
      final choices = await sources.cardAudioChoices(
        card,
        nativeStateFile: stateFile,
      );
      expect(choices.any((choice) => choice.value == 'default'), isFalse);
      expect(choices.first.embedded, isTrue);
      await sources.selectCardAudio(
        card,
        choices.firstWhere((choice) => !choice.embedded),
      );
      expect(
        peer.inputs['recording-workspace-captureCard']!['settings']['audio_device_id'],
        'capture-audio-1',
      );
      expect(
        peer.inputs['recording-workspace-captureCard']!['settings']['use_custom_audio_device'],
        isTrue,
      );
      expect(
        (await sources.cardAudioState(
          card,
          nativeStateFile: stateFile,
        )).configured,
        isFalse,
      ); // Stale route rejected.
    },
  );
  test(
    'segment policy persists native duration and safe size profile settings while idle',
    () async {
      final temp = await Directory.systemTemp.createTemp('segment-policy-test');
      addTearDown(() => temp.delete(recursive: true));
      final policy = File('${temp.path}/segment-policy.json');
      final segments = ObsSegmentController(
        client,
        onError: (error) => fail('$error'),
      );
      addTearDown(segments.stop);
      await segments.configure(
        duration: const Duration(seconds: 120),
        nativePolicyFile: policy,
      );
      expect(jsonDecode(await policy.readAsString())['durationSeconds'], 120);
      expect(peer.profileParameters['RecSplitFileType'], 'Size');
      expect(
        int.parse(peer.profileParameters['RecSplitFileSize']!) * 1048576,
        lessThan(1700000000 - 64000000),
      );
      peer.recording = true;
      await expectLater(
        segments.configure(duration: const Duration(seconds: 60)),
        throwsA(isA<ObsException>()),
      );
    },
  );

  test(
    'actual meter tuple parser preserves RMS, peaks and clipping without fake loudness',
    () {
      final values = ObsAudioLevels.fromEvent(
        ObsEvent('InputVolumeMeters', {
          'inputs': [
            {
              'inputName': ObsAudioMixer.sourceName(ObsAudioSlot.microphone),
              'inputLevelsMul': [
                [0.2, 1.2, 1.3],
                [0.1, 0.8, 0.9],
              ],
            },
            {
              'inputName': 'unrelated',
              'inputLevelsMul': [
                [0.9, 0.9, 0.9],
              ],
            },
          ],
        }),
      );
      expect(values, hasLength(1));
      expect(values.single.rms, 0.2);
      expect(values.single.peak, 1.2);
      expect(values.single.inputPeak, 1.3);
      expect(values.single.clipping, isTrue);
    },
  );
  test(
    'low disk safely stops only recording; refuses another unsafe start',
    () async {
      final disk = TestDisk(), warnings = <Object>[];
      final safety = ObsRecordingSafety(
        client,
        directory: Directory('unused-test-path'),
        disk: disk,
        onError: warnings.add,
      );
      addTearDown(safety.dispose);
      peer.recording = true;
      peer.streaming = true;
      disk.bytes = 128 * 1024 * 1024;
      await safety.sample();
      expect(peer.recording, isFalse);
      expect(peer.streaming, isTrue);
      expect(warnings, isNotEmpty);
      await expectLater(safety.ensureCapacity(), throwsA(isA<ObsException>()));
    },
  );
  test(
    'quality changes use provisioned profiles and reject changes during capture',
    () async {
      final quality = ObsQualityController(client);
      final applied = await quality.apply(ObsQuality.high);
      expect(peer.profile, 'capture-high');
      expect(applied.hardware, isTrue);
      expect(applied.width, 1920);
      peer.recording = true;
      await expectLater(
        quality.apply(ObsQuality.best),
        throwsA(isA<ObsException>()),
      );
    },
  );
  test(
    'RTMPS configuration persists to secret store; stop never stops recording',
    () async {
      final secrets = MemorySecrets();
      final streaming = ObsStreamingController(
        client,
        secrets: secrets,
        onError: (e) => fail('$e'),
      );
      addTearDown(streaming.dispose);
      await streaming.configure(
        destination: ObsStreamDestination(
          id: 'private-stream',
          displayName: 'My stream',
          platform: ObsStreamPlatform.custom,
          endpoint: Uri.parse('rtmps://ingest.example.test/live'),
        ),
        streamKey: 'test-only-key',
      );
      expect(secrets.values['stream-private-stream']!['key'], 'test-only-key');
      expect(
        peer.streamSettings['streamServiceSettings']['server'],
        'rtmps://ingest.example.test/live',
      );
      peer.recording = true;
      await streaming.start();
      expect(streaming.health!.phase, ObsStreamPhase.live);
      expect(streaming.health!.congestion, 0.3);
      await streaming.stop();
      expect(peer.recording, isTrue);
      expect(peer.streaming, isFalse);
      expect(
        streaming.health!.toJson().toString(),
        isNot(contains('test-only-key')),
      );
    },
  );
  test(
    'stopped stream recovery is bounded and never stops local recording',
    () async {
      peer.startStreamActivates = false;
      peer.recording = true;
      final warnings = <Object>[];
      final streaming = ObsStreamingController(
        client,
        secrets: MemorySecrets(),
        onError: warnings.add,
        maxRestartAttempts: 2,
        startupGrace: const Duration(milliseconds: 500),
        pollInterval: const Duration(milliseconds: 500),
      );
      addTearDown(streaming.dispose);
      await streaming.configure(
        destination: ObsStreamDestination(
          id: 'retry',
          displayName: 'Retry test',
          platform: ObsStreamPlatform.custom,
          endpoint: Uri.parse('rtmps://ingest.example.test/live'),
        ),
        streamKey: 'test-only-key',
      );
      final failed = streaming.states.firstWhere(
        (state) => state.phase == ObsStreamPhase.failed,
      );
      await streaming.start();
      await failed.timeout(const Duration(seconds: 5));
      expect(
        peer.calls.where((call) => call['type'] == 'StartStream'),
        hasLength(3),
      );
      expect(peer.calls.where((call) => call['type'] == 'StopRecord'), isEmpty);
      expect(peer.recording, isTrue);
      expect(warnings, hasLength(1));
    },
  );
  test(
    'stop intent cancels an output that becomes active after async start acknowledgement',
    () async {
      peer.startStreamActivates = false;
      final streaming = ObsStreamingController(
        client,
        secrets: MemorySecrets(),
        onError: (error) => fail('$error'),
        pollInterval: const Duration(milliseconds: 500),
      );
      addTearDown(streaming.dispose);
      await streaming.configure(
        destination: ObsStreamDestination(
          id: 'cancel',
          displayName: 'Cancel test',
          platform: ObsStreamPlatform.custom,
          endpoint: Uri.parse('rtmps://ingest.example.test/live'),
        ),
        streamKey: 'test-only-key',
      );
      await streaming.start();
      await streaming.stop();
      peer.streaming = true;
      for (var attempt = 0; attempt < 30 && peer.streaming; attempt++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
      expect(peer.streaming, isFalse);
      expect(
        peer.calls.where((call) => call['type'] == 'StartStream'),
        hasLength(1),
      );
    },
  );

  test(
    'preview is rate limited rather than overlapping GPU readbacks',
    () async {
      final preview = ObsSourcePreview(client, onError: (e) => fail('$e'));
      addTearDown(preview.dispose);
      expect(await preview.capture(), [1, 2, 3]);
      peer.recording = true;
      final before = peer.calls
          .where((c) => c['type'] == 'GetSourceScreenshot')
          .length;
      expect(await preview.capture(), isNull);
      expect(
        peer.calls.where((c) => c['type'] == 'GetSourceScreenshot').length,
        before,
      );
    },
  );
  test(
    'preview avoids screenshots during either output and resumes after both stop',
    () async {
      final preview = ObsSourcePreview(client, onError: (e) => fail('$e'));
      addTearDown(preview.dispose);
      peer.calls.clear();
      for (final (record, stream) in [
        (true, false),
        (true, true),
        (false, true),
      ]) {
        peer.recording = record;
        peer.streaming = stream;
        expect(await preview.capture(), isNull);
        expect(peer.recording, record);
        expect(peer.streaming, stream);
      }
      expect(
        peer.calls.where((c) => c['type'] == 'GetSourceScreenshot'),
        isEmpty,
      );
      peer.streaming = false;
      expect(await preview.capture(), [1, 2, 3]);
    },
  );
  test(
    'overlays preserve clean default and require explicit recording inclusion',
    () async {
      final overlays = ObsOverlayManager(client);
      const text = ObsOverlay(
        id: 'label',
        kind: ObsOverlayKind.text,
        content: 'Test overlay',
      );
      expect(overlays.supportsIndependentCleanRecording, isFalse);
      await expectLater(overlays.apply(text), throwsUnsupportedError);
      expect(peer.inputs, isEmpty);
      await overlays.apply(text, includeInRecording: true);
      expect(
        peer.inputs['recording-overlay-label']!['settings']['text'],
        'Test overlay',
      );
    },
  );
  test(
    'DPAPI production store refuses Linux rather than saving plaintext',
    () async {
      if (Platform.isWindows) return;
      final temp = await Directory.systemTemp.createTemp('dpapi-test');
      addTearDown(() => temp.delete(recursive: true));
      await expectLater(
        WindowsDpapiSecretStore(temp).write('test', {'key': 'test-only'}),
        throwsUnsupportedError,
      );
      expect(await temp.list().toList(), isEmpty);
    },
  );
}
