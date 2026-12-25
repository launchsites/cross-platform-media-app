import 'dart:async';
import 'dart:io';

/// Short local QA trace. No URLs, media names, user IDs or error text.
class PlaybackTrace {
  static const enabled = bool.fromEnvironment('STUDIO_PLAYBACK_TIMING');
  static final _clock = Stopwatch()..start();
  static int _events = 0;
  static File? _destination;
  static Future<void> _pending = Future.value();

  static void start(Directory support) {
    if (!enabled || _destination != null) return;
    _destination = File('${support.path}/player-timing.log');
    mark('session');
  }

  static void mark(String event, [int value = 0]) {
    if (!enabled ||
        _destination == null ||
        _events >= 800 ||
        _clock.elapsed.inMinutes >= 15) {
      return;
    }
    final file = _destination!;
    final mode = _events++ == 0 ? FileMode.write : FileMode.append;
    final line = '${_clock.elapsedMilliseconds} $event $value\n';
    _pending = _pending.then((_) async {
      try {
        final type = await FileSystemEntity.type(file.path, followLinks: false);
        if (type == FileSystemEntityType.file ||
            type == FileSystemEntityType.notFound) {
          await file.writeAsString(line, mode: mode);
        }
      } on FileSystemException {
        // Playback must never wait on diagnostics.
      }
    });
  }
}
