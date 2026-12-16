import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:studio_core/studio_core.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final calls = <MethodCall>[];
  const usb = CaptureAudioInput(
    id: 'usb-1',
    name: 'HDMI audio',
    external: true,
  );
  const format = CaptureFormat(
    index: 3,
    width: 1920,
    height: 1080,
    frameRates: [30],
  );
  const card = CaptureSource(
    id: 'card-1',
    name: 'HDMI capture',
    kind: SourceKind.captureCard,
    formats: [format],
  );

  setUp(() {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AppleRecordingEngine.channel, (call) async {
          calls.add(call);
          switch (call.method) {
            case 'audioRoutes':
              return [
                {'id': usb.id, 'name': usb.name, 'external': true},
              ];
            case 'listSources':
              return [
                {
                  'id': card.id,
                  'name': card.name,
                  'kind': 'captureCard',
                  'formats': [
                    {
                      'index': 3,
                      'width': 1920,
                      'height': 1080,
                      'frameRates': [30.0],
                    },
                  ],
                },
              ];
            case 'validateFile':
              return {
                'playable': true,
                'durationSeconds': 30.25,
                'width': 1920,
                'height': 1080,
                'frameRate': 60.0,
                'audioTrackCount': 2,
                'validation': 'structuralNative',
                'fullDecodeVerified': false,
              };
            case 'state':
              return {'recording': true, 'durationSeconds': 12.345};
            default:
              return null;
          }
        });
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AppleRecordingEngine.channel, null);
  });

  test('Native capture-card kind remains a capture card', () async {
    final source = (await AppleRecordingEngine().sources()).single;
    expect(source.kind, SourceKind.captureCard);
    expect(source.formats.single.index, 3);
  });

  test(
    'Capture card requires an explicitly selected USB audio route',
    () async {
      final engine = AppleRecordingEngine();
      await expectLater(
        engine.selectSource(card, format: format, fps: 30),
        throwsStateError,
      );
      expect(calls.where((call) => call.method == 'configure'), isEmpty);
    },
  );

  test(
    'Selected USB input is passed unchanged to native configuration',
    () async {
      final engine = AppleRecordingEngine();
      await engine.selectAudioInput(usb);
      await engine.selectSource(card, format: format, fps: 30);
      final configuration =
          calls.singleWhere((call) => call.method == 'configure').arguments
              as Map;
      expect(configuration['audioInputId'], usb.id);
      expect(configuration['formatIndex'], 3);
      expect(calls.last.method, 'startPreview');
    },
  );

  test('Disconnected remembered audio route is never replaced', () async {
    final engine = AppleRecordingEngine();
    await expectLater(
      engine.selectAudioInput(
        const CaptureAudioInput(
          id: 'missing',
          name: 'Disconnected microphone',
          external: false,
        ),
      ),
      throwsStateError,
    );
    expect(calls.where((call) => call.method == 'configure'), isEmpty);
  });

  test(
    'Native capture duration is preserved with microsecond precision',
    () async {
      final snapshot = await AppleRecordingEngine().snapshot();
      expect(snapshot.recording, isTrue);
      expect(snapshot.duration.inMicroseconds, 12345000);
    },
  );
  test(
    'Shared files use native structural validation with the exact path',
    () async {
      const path = '/app/Library/Application Support/downloads/Part001.mp4';
      final metadata = await AppleRecordingEngine.validateFile(path);
      expect(calls.single.method, 'validateFile');
      expect(calls.single.arguments, {'path': path});
      expect(metadata['playable'], isTrue);
      expect(metadata['audioTrackCount'], 2);
      expect(metadata['validation'], 'structuralNative');
      expect(metadata['fullDecodeVerified'], isFalse);
    },
  );

  test(
    'Optional video validation cancellation targets one explicit operation',
    () async {
      const path = '/app/Library/Application Support/imports/Generated.mp4';
      const operation = 'cd8cad12-d726-40a0-a2d8-20e3fec06a97';
      await AppleRecordingEngine.validateFile(path, operationId: operation);
      await AppleRecordingEngine.cancelFileValidation(operation);
      expect(calls.map((call) => call.method), [
        'validateFile',
        'cancelFileValidation',
      ]);
      expect(calls.first.arguments, {'path': path, 'operationId': operation});
      expect(calls.last.arguments, {'operationId': operation});
    },
  );

  test(
    'A failed native structural validation is never treated as playable',
    () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            AppleRecordingEngine.channel,
            (call) async => {'playable': false},
          );
      await expectLater(
        AppleRecordingEngine.validateFile('/app/invalid.mp4'),
        throwsStateError,
      );
    },
  );
  test(
    'Stream overlay configuration is explicit and starts no capture or connection',
    () async {
      final engine = AppleRecordingEngine();
      await engine.configureStreamOverlay(kind: 'text', text: 'Fixture label');
      expect(calls.length, 1);
      expect(calls.single.method, 'configureStreamOverlay');
      expect(calls.single.arguments, {
        'kind': 'text',
        'text': 'Fixture label',
        'x': 0.03,
        'y': 0.03,
        'width': 0.35,
        'height': 0.18,
        'opacity': 1.0,
      });
      await engine.removeStreamOverlay();
      expect(calls.last.method, 'removeStreamOverlay');
      expect(
        calls.where(
          (call) => {
            'startRecording',
            'startStream',
            'requestPermissions',
          }.contains(call.method),
        ),
        isEmpty,
      );
    },
  );
  test(
    'Audio-session preparation errors surface before equipment recovery',
    () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(AppleRecordingEngine.channel, (call) async {
            calls.add(call);
            if (call.method == 'requestPermissions') {
              throw PlatformException(
                code: 'audioSetup',
                message: 'Audio inputs could not be prepared.',
              );
            }
            return null;
          });
      await expectLater(
        AppleRecordingEngine().connect(),
        throwsA(
          isA<PlatformException>().having(
            (error) => error.code,
            'code',
            'audioSetup',
          ),
        ),
      );
      expect(calls.map((call) => call.method), ['requestPermissions']);
    },
  );

  test(
    'Failed native route setup is not reported as an empty hardware list',
    () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(AppleRecordingEngine.channel, (_) async {
            throw PlatformException(
              code: 'audioSetup',
              message: 'Reconnect the selected audio input.',
            );
          });
      await expectLater(
        AppleRecordingEngine().audioInputs(),
        throwsA(isA<PlatformException>()),
      );
    },
  );
}
