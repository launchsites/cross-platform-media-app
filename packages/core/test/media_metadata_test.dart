import 'dart:convert';
import 'package:studio_core/studio_core.dart';
import 'package:test/test.dart';

void main() {
  test('unidentified received audio tracks keep an explicit unknown role', () {
    final track = AudioTrackDescription(
      index: 1,
      name: 'Audio track 2',
      role: 'unknown',
      codec: 'aac',
    );
    expect(AudioTrackDescription.fromJson(track.toJson()).role, 'unknown');
  });

  test('rational capture timestamps survive JSON without decimal rounding', () {
    final timing = CaptureTiming(
      sourceStart: MediaTimestamp(value: 123456789012345, timescale: 60000),
      hostStart: MediaTimestamp(value: 987654321000, timescale: 1000000),
      confidence: 'deviceClockOnly',
      uncertaintyUs: null,
      clockDriftPpm: 12.5,
    );
    final restored = CaptureTiming.fromJson(
      jsonDecode(jsonEncode(timing.toJson())),
    );
    expect(restored.sourceStart!.value, timing.sourceStart!.value);
    expect(restored.sourceStart!.timescale, 60000);
    expect(restored.clockDriftPpm, 12.5);
    expect(restored.uncertaintyUs, isNull);
  });
  test('actual audio tracks keep codec channel count and role', () {
    final track = AudioTrackDescription(
      index: 3,
      name: 'Voice chat',
      role: 'voiceChat',
      codec: 'aac',
      sampleRate: 48000,
      channels: 2,
    );
    final restored = AudioTrackDescription.fromJson(
      jsonDecode(jsonEncode(track.toJson())),
    );
    expect(restored.toJson(), track.toJson());
    expect(
      () =>
          AudioTrackDescription(index: 32, name: 'Invalid', role: 'microphone'),
      throwsFormatException,
    );
  });
  test('provider confirmation and independent integrity remain distinct', () {
    final confirmed = RemoteMediaReference(
      providerId: 'folder',
      key: 'recording/Part000.mp4',
      providerConfirmed: true,
    );
    final restored = RemoteMediaReference.fromJson(confirmed.toJson());
    expect(restored.providerConfirmed, isTrue);
    expect(restored.integrityVerified, isFalse);
    expect(
      () => RemoteMediaReference(
        providerId: 'folder',
        key: 'recording/Part000.mp4',
        integrityVerified: true,
      ),
      throwsFormatException,
    );
  });
  test(
    'untrusted timing cannot claim unknown zero uncertainty or nonfinite drift',
    () {
      expect(
        () => CaptureTiming(confidence: 'unknown', uncertaintyUs: 0),
        throwsFormatException,
      );
      expect(
        () => CaptureTiming(confidence: 'networkClock', uncertaintyUs: -1),
        throwsFormatException,
      );
      expect(
        () => CaptureTiming(clockDriftPpm: double.nan),
        throwsFormatException,
      );
      expect(
        () => MediaTimestamp.fromJson({'value': 1, 'timescale': 1.0}),
        throwsFormatException,
      );
    },
  );
}
