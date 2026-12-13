/// Portable media facts. Unknown measurements stay null; elapsed UI time never
/// substitutes for capture timestamps or an independently measured clock bound.
library;

Map<String, Object?> metadataObject(Object? value) {
  if (value is! Map) throw const FormatException('Expected metadata object.');
  return Map<String, Object?>.from(value);
}

int? _optionalInt(Object? value) => value == null
    ? null
    : value is int
    ? value
    : throw const FormatException('Expected integer.');
String? _optionalString(Object? value) => value == null
    ? null
    : value is String
    ? value
    : throw const FormatException('Expected text.');

final class MediaTimestamp {
  MediaTimestamp({required this.value, required this.timescale}) {
    if (value.abs() > 0x7fffffffffffffff ||
        timescale < 1 ||
        timescale > 1000000000)
      throw const FormatException('Invalid media timestamp.');
  }
  final int value, timescale;
  double get seconds => value / timescale;
  Map<String, Object?> toJson() => {'value': value, 'timescale': timescale};
  factory MediaTimestamp.fromJson(Object? value) {
    final map = metadataObject(value);
    if (map['value'] is! int || map['timescale'] is! int)
      throw const FormatException('Invalid media timestamp.');
    return MediaTimestamp(
      value: map['value'] as int,
      timescale: map['timescale'] as int,
    );
  }
}

final class CaptureTiming {
  CaptureTiming({
    this.sourceStart,
    this.hostStart,
    this.confidence = 'unknown',
    this.uncertaintyUs,
    this.clockDriftPpm,
  }) {
    if (!{
          'unknown',
          'deviceClockOnly',
          'networkClock',
          'audioAligned',
          'manual',
        }.contains(confidence) ||
        (uncertaintyUs != null &&
            (uncertaintyUs! < 0 || uncertaintyUs! > 86400000000)) ||
        (clockDriftPpm != null &&
            (!clockDriftPpm!.isFinite || clockDriftPpm!.abs() > 100000))) {
      throw const FormatException('Invalid capture timing measurement.');
    }
    if (confidence == 'unknown' && uncertaintyUs == 0)
      throw const FormatException(
        'Unknown timing cannot claim zero uncertainty.',
      );
  }
  final MediaTimestamp? sourceStart, hostStart;
  final String confidence;
  final int? uncertaintyUs;
  final double? clockDriftPpm;
  Map<String, Object?> toJson() => {
    'sourceStart': sourceStart?.toJson(),
    'hostStart': hostStart?.toJson(),
    'confidence': confidence,
    'uncertaintyUs': uncertaintyUs,
    'clockDriftPpm': clockDriftPpm,
  };
  factory CaptureTiming.fromJson(Object? value) {
    final map = metadataObject(value);
    return CaptureTiming(
      sourceStart: map['sourceStart'] == null
          ? null
          : MediaTimestamp.fromJson(map['sourceStart']),
      hostStart: map['hostStart'] == null
          ? null
          : MediaTimestamp.fromJson(map['hostStart']),
      confidence: _optionalString(map['confidence']) ?? 'unknown',
      uncertaintyUs: _optionalInt(map['uncertaintyUs']),
      clockDriftPpm: map['clockDriftPpm'] == null
          ? null
          : (map['clockDriftPpm'] as num).toDouble(),
    );
  }
}

final class AudioTrackDescription {
  AudioTrackDescription({
    required this.index,
    required this.name,
    required this.role,
    this.codec = 'unknown',
    this.sampleRate,
    this.channels,
  }) {
    if (index < 0 ||
        index > 31 ||
        name.trim().isEmpty ||
        name.length > 128 ||
        name.codeUnits.any((c) => c < 32) ||
        !{
          'mix',
          'gameplay',
          'microphone',
          'voiceChat',
          'additional',
          'unknown',
          'hdmi',
        }.contains(role) ||
        !RegExp(r'^[A-Za-z0-9_.-]{1,32}$').hasMatch(codec) ||
        (sampleRate != null && (sampleRate! < 8000 || sampleRate! > 384000)) ||
        (channels != null && (channels! < 1 || channels! > 32)))
      throw const FormatException('Invalid audio track description.');
  }
  final int index;
  final String name, role, codec;
  final int? sampleRate, channels;
  Map<String, Object?> toJson() => {
    'index': index,
    'name': name,
    'role': role,
    'codec': codec,
    'sampleRate': sampleRate,
    'channels': channels,
  };
  factory AudioTrackDescription.fromJson(Object? value) {
    final map = metadataObject(value);
    if (map['index'] is! int ||
        map['name'] is! String ||
        map['role'] is! String)
      throw const FormatException('Invalid audio track description.');
    return AudioTrackDescription(
      index: map['index'] as int,
      name: map['name'] as String,
      role: map['role'] as String,
      codec: _optionalString(map['codec']) ?? 'unknown',
      sampleRate: _optionalInt(map['sampleRate']),
      channels: _optionalInt(map['channels']),
    );
  }
}

final class RemoteMediaReference {
  RemoteMediaReference({
    required this.providerId,
    required this.key,
    this.providerConfirmed = false,
    this.integrityVerified = false,
  }) {
    if (!RegExp(r'^[A-Za-z0-9][A-Za-z0-9_.-]{0,127}$').hasMatch(providerId) ||
        key.isEmpty ||
        key.length > 2048 ||
        key.codeUnits.any((c) => c < 32 || c == 127) ||
        key.startsWith('/') ||
        key.startsWith('\\') ||
        key.split(RegExp(r'[/\\]')).any((v) => v == '.' || v == '..'))
      throw const FormatException('Invalid remote media reference.');
    if (integrityVerified && !providerConfirmed)
      throw const FormatException(
        'Integrity evidence requires confirmed delivery.',
      );
  }
  final String providerId, key;
  final bool providerConfirmed, integrityVerified;
  Map<String, Object?> toJson() => {
    'providerId': providerId,
    'key': key,
    'providerConfirmed': providerConfirmed,
    'integrityVerified': integrityVerified,
  };
  factory RemoteMediaReference.fromJson(Object? value) {
    final map = metadataObject(value);
    if (map['providerId'] is! String ||
        map['key'] is! String ||
        (map['providerConfirmed'] != null &&
            map['providerConfirmed'] is! bool) ||
        (map['integrityVerified'] != null && map['integrityVerified'] is! bool))
      throw const FormatException('Invalid remote reference.');
    return RemoteMediaReference(
      providerId: map['providerId'] as String,
      key: map['key'] as String,
      providerConfirmed: map['providerConfirmed'] as bool? ?? false,
      integrityVerified: map['integrityVerified'] as bool? ?? false,
    );
  }
}
