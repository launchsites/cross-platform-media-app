import 'obs_client.dart';

enum ObsQuality { standard, high, best }

class ObsAppliedQuality {
  final ObsQuality quality;
  final String encoderId;
  final int width, height, fpsNumerator, fpsDenominator;
  const ObsAppliedQuality({
    required this.quality,
    required this.encoderId,
    required this.width,
    required this.height,
    required this.fpsNumerator,
    required this.fpsDenominator,
  });
  bool get hardware => encoderId != 'obs_x264';
  Map<String, dynamic> toJson() => {
    'quality': quality.name,
    'encoderId': encoderId,
    'hardware': hardware,
    'width': width,
    'height': height,
    'fpsNumerator': fpsNumerator,
    'fpsDenominator': fpsDenominator,
    'performanceVerified': false,
  };
}

/// Provisioned profiles use encoders discovered by the isolated native OBS probe.
/// Switching a complete supported OBS profile reconstructs outputs safely. Merely
/// setting RecEncoder while an existing output exists would not reconstruct it.
class ObsQualityController {
  final ObsClient client;
  ObsQualityController(this.client);
  Future<List<ObsQuality>> available() async {
    final names = ((await client.request('GetProfileList'))['profiles'] as List)
        .cast<String>();
    return [
      for (final quality in ObsQuality.values)
        if (names.contains('capture-${quality.name}')) quality,
    ];
  }

  Future<ObsAppliedQuality> apply(ObsQuality quality) async {
    await client.connect();
    final state = await client.refreshState();
    if (state.recording || state.streaming)
      throw const ObsException(
        'Stop recording and streaming before changing quality.',
      );
    if (!(await available()).contains(quality))
      throw const ObsException(
        'This quality profile is unavailable. Prepare the recording engine again.',
      );
    await client.request('SetCurrentProfile', {
      'profileName': 'capture-${quality.name}',
    });
    final video = await client.request('GetVideoSettings');
    final encoder = await client.request('GetProfileParameter', {
      'parameterCategory': 'AdvOut',
      'parameterName': 'RecEncoder',
    });
    return ObsAppliedQuality(
      quality: quality,
      encoderId: encoder['parameterValue'] as String,
      width: (video['outputWidth'] as num).toInt(),
      height: (video['outputHeight'] as num).toInt(),
      fpsNumerator: (video['fpsNumerator'] as num).toInt(),
      fpsDenominator: (video['fpsDenominator'] as num).toInt(),
    );
  }
}
