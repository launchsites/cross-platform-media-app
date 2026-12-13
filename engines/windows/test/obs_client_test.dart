import 'package:studio_windows/studio_windows.dart';
import 'package:test/test.dart';
import 'support/obs_peer.dart';

void main() {
  test('authentication matches independently computed SHA256 vector', () {
    expect(
      obsAuthentication('password', 'salt', 'challenge'),
      'zTM5ki6L2vVvBQiTG9ckH1Lh64AbnCf6XZ226UmnkIA=',
    );
  });
  test('rejects network endpoints and empty credentials', () {
    for (final uri in [
      'ws://192.168.1.2:4455',
      'ws://localhost:4455',
      'wss://127.0.0.1',
    ]) {
      expect(
        () => ObsClient(endpoint: Uri.parse(uri), password: 'password'),
        throwsArgumentError,
      );
    }
    expect(
      () => ObsClient(endpoint: Uri.parse('ws://127.0.0.1:4455'), password: ''),
      throwsArgumentError,
    );
  });
  test(
    'handshake authenticates, discovers capabilities and recovers active state',
    () async {
      final peer = await Peer.start();
      peer.recording = true;
      final client = ObsClient(
        endpoint: peer.endpoint,
        password: 'password',
        autoReconnect: false,
      );
      addTearDown(peer.dispose);
      addTearDown(client.dispose);
      await client.connect();
      expect(peer.validAuth, isTrue);
      expect(client.state!.recording, isTrue);
      expect(client.state!.streamCongestion, 0.25);
      expect(client.capabilities!.requests, contains('SplitRecordFile'));
    },
  );
  test('refuses an unauthenticated server', () async {
    final peer = await Peer.start(authentication: false);
    final client = ObsClient(
      endpoint: peer.endpoint,
      password: 'password',
      autoReconnect: false,
    );
    addTearDown(peer.dispose);
    addTearDown(client.dispose);
    await expectLater(client.connect(), throwsA(isA<ObsException>()));
  });
  test('repeated start checks state and never toggles outputs', () async {
    final peer = await Peer.start();
    final client = ObsClient(
      endpoint: peer.endpoint,
      password: 'password',
      autoReconnect: false,
    );
    addTearDown(peer.dispose);
    addTearDown(client.dispose);
    await client.startRecording();
    await client.startRecording();
    await client.startStreaming();
    await client.startStreaming();
    expect(peer.requests.where((r) => r == 'StartRecord'), hasLength(1));
    expect(peer.requests.where((r) => r == 'StartStream'), hasLength(1));
    await client.stopStreaming();
    expect(peer.recording, isTrue);
    expect(await client.stopRecording(), r'C:\footage\part.mkv');
    expect(await client.stopRecording(), isNull);
  });
  test('unknown request is capability gated', () async {
    final peer = await Peer.start(splitAvailable: false);
    peer.recording = true;
    final client = ObsClient(
      endpoint: peer.endpoint,
      password: 'password',
      autoReconnect: false,
    );
    addTearDown(peer.dispose);
    addTearDown(client.dispose);
    await expectLater(client.splitRecording(), throwsA(isA<ObsException>()));
    expect(peer.requests, isNot(contains('SplitRecordFile')));
  });
  test('a timed out mutating request is not retried automatically', () async {
    final peer = await Peer.start();
    peer.ignore = 'StartRecord';
    final client = ObsClient(
      endpoint: peer.endpoint,
      password: 'password',
      autoReconnect: false,
      requestTimeout: const Duration(milliseconds: 250),
    );
    addTearDown(peer.dispose);
    addTearDown(client.dispose);
    await expectLater(client.startRecording(), throwsA(isA<ObsException>()));
    expect(peer.requests.where((r) => r == 'StartRecord'), hasLength(1));
  });
  test(
    'disposing UI connection preserves active recording and stream',
    () async {
      final peer = await Peer.start();
      peer.recording = true;
      peer.streaming = true;
      final client = ObsClient(
        endpoint: peer.endpoint,
        password: 'password',
        autoReconnect: false,
      );
      addTearDown(peer.dispose);
      await client.connect();
      await client.dispose();
      expect(peer.recording, isTrue);
      expect(peer.streaming, isTrue);
      expect(peer.requests, isNot(contains('StopRecord')));
      expect(peer.requests, isNot(contains('StopStream')));
    },
  );
  test('audio tracks and RTMP configuration reject invalid inputs', () async {
    final peer = await Peer.start();
    final client = ObsClient(
      endpoint: peer.endpoint,
      password: 'password',
      autoReconnect: false,
    );
    addTearDown(peer.dispose);
    addTearDown(client.dispose);
    await expectLater(client.setAudioTracks('mic', {7}), throwsArgumentError);
    await expectLater(
      client.configureRtmp(Uri.parse('https://host'), 'key'),
      throwsArgumentError,
    );
  });
}
