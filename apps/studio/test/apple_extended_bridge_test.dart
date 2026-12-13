import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';

/// Message-codec contract checks only; these do not execute native media APIs.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final calls = <MethodCall>[];
  const operation = '1279a508-7c84-4e26-a13b-bde203e93563';
  const path = '/app/Documents/Imports/Finished gameplay.mp4';
  setUp(() {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AppleRecordingEngine.channel, (call) async {
          calls.add(call);
          if (call.method == 'splitFinishedMedia') {
            return {
              'directory': '/app/Documents/SharedMedia/$operation',
              'preservedOriginal': false,
              'manifest': {'schemaVersion': 1},
              'parts': [
                {
                  'index': 0,
                  'path': '/app/Documents/SharedMedia/$operation/Part001.mp4',
                  'bytes': 1024,
                  'sha256': 'a' * 64,
                  'videoDurationSeconds': 30.5,
                },
              ],
            };
          }
          return null;
        });
  });
  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(AppleRecordingEngine.channel, null);
  });

  test(
    'Multilayer configuration preserves order and explicit source arguments',
    () async {
      final layers = <Map<String, Object?>>[
        {
          'id': 'game-label',
          'kind': 'text',
          'text': 'Team gameplay',
          'x': .03,
          'y': .03,
          'width': .35,
          'height': .18,
        },
        {
          'id': 'clip',
          'kind': 'video',
          'videoPath': '/app/Documents/Overlay.mp4',
          'loop': true,
          'x': .7,
          'y': .7,
          'width': .25,
          'height': .25,
        },
      ];
      await AppleRecordingEngine().setStreamOverlayLayers(layers);
      expect(calls.single.method, 'configureStreamOverlays');
      expect(calls.single.arguments, {'layers': layers});
    },
  );

  test(
    'Service-provided overlay text updates do not start capture or streaming',
    () async {
      await AppleRecordingEngine().updateStreamOverlayText(
        'followers',
        '43 followers',
      );
      expect(calls.single.method, 'updateStreamOverlay');
      expect(calls.single.arguments, {
        'id': 'followers',
        'text': '43 followers',
      });
    },
  );

  test(
    'Split request carries stable IDs, provider bound and original hash',
    () async {
      final result = await AppleRecordingEngine.splitFinishedMedia(
        operationId: operation,
        path: path,
        maximumBytes: 1800000000,
        expectedSha256: 'b' * 64,
      );
      expect(calls.single.method, 'splitFinishedMedia');
      expect(calls.single.arguments, {
        'operationId': operation,
        'exportId': operation,
        'path': path,
        'maxBytes': 1800000000,
        'segmentSeconds': 300,
        'expectedSha256': 'b' * 64,
      });
      expect(result['preservedOriginal'], false);
      expect((result['parts'] as List).single['videoDurationSeconds'], 30.5);
    },
  );

  test('Null native split output is a visible failure', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          AppleRecordingEngine.channel,
          (_) async => null,
        );
    await expectLater(
      AppleRecordingEngine.splitFinishedMedia(
        operationId: operation,
        path: path,
        maximumBytes: 1800000000,
      ),
      throwsStateError,
    );
  });

  test('Pausing a split targets only its stable operation', () async {
    await AppleRecordingEngine.cancelFinishedMediaSplit(operation);
    expect(calls.single.method, 'cancelFinishedMediaSplit');
    expect(calls.single.arguments, {'operationId': operation});
  });
}
