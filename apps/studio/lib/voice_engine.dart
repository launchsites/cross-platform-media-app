import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'package:ffi/ffi.dart';
import 'discord_call.dart';

abstract interface class VoiceLevels {
  int takePeak();
}

abstract interface class VoiceEngine {
  bool get supported;
  int get state;
  bool start(Map<String, dynamic> config);
  Future<int> stop({int timelineUs = 0});
}

final _voice = Platform.isWindows
    ? DynamicLibrary.open(
        File(
          Platform.resolvedExecutable,
        ).parent.uri.resolve('studio_voice.dll').toFilePath(),
      )
    : DynamicLibrary.process();

int _finishVoice(int us) =>
    _voice.lookupFunction<Int32 Function(Int64), int Function(int)>(
      'studio_voice_stop_at',
    )(us);

class NativeVoiceEngine implements VoiceEngine, VoiceLevels {
  static final _peak = _voice.providesSymbol('studio_voice_peak')
      ? _voice.lookupFunction<Int32 Function(), int Function()>(
          'studio_voice_peak',
        )
      : null;

  bool get hasMeter => _peak != null;
  @override
  int takePeak() => _peak?.call() ?? 0;

  const NativeVoiceEngine();
  @override
  bool get supported {
    try {
      return (Platform.isIOS || Platform.isWindows) &&
          [
            'studio_voice_start',
            'studio_voice_state',
            'studio_voice_stop_at',
          ].every(_voice.providesSymbol);
    } on ArgumentError {
      return false;
    }
  }

  @override
  int get state => _voice.lookupFunction<Int32 Function(), int Function()>(
    'studio_voice_state',
  )();
  @override
  bool start(Map<String, dynamic> config) {
    final invoke = _voice
        .lookupFunction<
          Int32 Function(Pointer<Utf8>),
          int Function(Pointer<Utf8>)
        >('studio_voice_start');
    final bytes = utf8.encode(jsonEncode(config));
    final ptr = calloc<Uint8>(bytes.length + 1);
    final view = ptr.asTypedList(bytes.length);
    try {
      view.setAll(0, bytes);
      final code = invoke(ptr.cast());
      if (code == -4) {
        // Never expose the host, route, voice token or session in an error.
        final raw = config['endpoint'];
        final port = raw is String
            ? RegExp(
                r'^(?:wss://)?[a-zA-Z0-9.-]+[.]discord[.]media:([0-9]{1,5})(?:/|$)',
              ).firstMatch(raw)?.group(1)
            : null;
        throw VoiceFailure(
          port == null
              ? 'Discord returned an unsupported voice address. Retry voices.'
              : 'Discord returned an unsupported voice address on port $port. Retry voices.',
        );
      }
      return code == 1;
    } finally {
      view.fillRange(0, view.length, 0);
      calloc.free(ptr);
    }
  }

  @override
  Future<int> stop({int timelineUs = 0}) =>
      Isolate.run(() => _finishVoice(timelineUs));
}
