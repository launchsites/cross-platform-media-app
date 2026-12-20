/// Private local outbox metadata, produced only after probing the exact source.
/// It is never accepted from a received companion index or published remotely.
const telegramVideoPresentationKey = 'localTelegramVideoPresentation';

final class TelegramVideoPresentation {
  TelegramVideoPresentation({
    required this.sourceBytes,
    required this.sourceSha256,
    required this.width,
    required this.height,
    required this.durationSeconds,
    this.supportsStreaming = false,
  }) {
    if (sourceBytes <= 0 ||
        !RegExp(r'^[a-f0-9]{64}$').hasMatch(sourceSha256) ||
        width <= 0 ||
        height <= 0 ||
        width > 16384 ||
        height > 16384 ||
        durationSeconds <= 0 ||
        durationSeconds > 2147483647) {
      throw const FormatException('Invalid local video presentation.');
    }
  }

  final int sourceBytes, width, height, durationSeconds;
  final String sourceSha256;
  final bool supportsStreaming;

  factory TelegramVideoPresentation.fromJson(Object? value) {
    if (value is! Map ||
        !((value['schemaVersion'] == 1 &&
                value['supportsStreaming'] == false) ||
            (value['schemaVersion'] == 2 &&
                value['supportsStreaming'] == true &&
                value['layout'] == 'progressiveFastStart')) ||
        value['validation'] != 'localMpeg4H264AacProbe' ||
        value['sourceBytes'] is! int ||
        value['sourceSha256'] is! String ||
        value['width'] is! int ||
        value['height'] is! int ||
        value['durationSeconds'] is! int) {
      throw const FormatException('Invalid local video presentation.');
    }
    return TelegramVideoPresentation(
      sourceBytes: value['sourceBytes'] as int,
      sourceSha256: value['sourceSha256'] as String,
      width: value['width'] as int,
      height: value['height'] as int,
      durationSeconds: value['durationSeconds'] as int,
      supportsStreaming: value['supportsStreaming'] as bool,
    );
  }

  Map<String, Object> toJson() => {
    'schemaVersion': supportsStreaming ? 2 : 1,
    if (supportsStreaming) 'layout': 'progressiveFastStart',
    'validation': 'localMpeg4H264AacProbe',
    'sourceBytes': sourceBytes,
    'sourceSha256': sourceSha256,
    'width': width,
    'height': height,
    'durationSeconds': durationSeconds,
    'supportsStreaming': supportsStreaming,
  };
}
