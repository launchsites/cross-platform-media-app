import 'dart:async';
import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:video_player/video_player.dart';

typedef VoiceLoader = Future<List<Map<String, Object?>>> Function(bool preview);

class VoiceWindow {
  const VoiceWindow(this.start, this.end, this.path, this.offset);
  final int start, end, offset;
  final String path;

  static List<VoiceWindow> parse(
    List<Map<String, Object?>> rows,
    Duration length,
  ) {
    final result = <VoiceWindow>[];
    var cursor = 0;
    for (final row in rows) {
      final path = row['path'],
          duration = row['durationUs'],
          offset = row['offsetUs'];
      if (duration is! int ||
          duration <= 0 ||
          duration > length.inMicroseconds - cursor ||
          offset is! int ||
          offset < 0 ||
          (path != null && path is! String)) {
        throw const FormatException('Invalid voice timeline');
      }
      if (path is String) {
        result.add(VoiceWindow(cursor, cursor + duration, path, offset));
      }
      cursor += duration;
    }
    return result;
  }
}

/// Pause only for voice-covered sections, preserving the user’s play intent.
class PlaybackVoices {
  PlaybackVoices(
    this.load,
    this.duration,
    this.refresh, {
    this.factory,
    this.from = Duration.zero,
    Duration? until,
  }) : until = until ?? duration;
  final Duration from, until;
  final VoiceLoader load;
  final Duration duration;
  final VoidCallback refresh;
  final VideoPlayerController Function(File)? factory;
  List<VoiceWindow> windows = [];
  bool enabled = false, loading = false, failed = false;
  bool _resolved = false, _closed = false, _busy = false, _dirty = false;
  VideoPlayerController? _game, _audio;
  String? _path;
  int _position = 0;
  bool _playing = false;
  double _rate = 1;

  List<VoiceWindow> _parse(List<Map<String, Object?>> rows) {
    final start = from.inMicroseconds, end = until.inMicroseconds;
    return [
      for (final w in VoiceWindow.parse(rows, duration))
        if (w.start < end && w.end > start)
          VoiceWindow(
            w.start.clamp(start, end) - start,
            w.end.clamp(start, end) - start,
            w.path,
            w.offset + w.start.clamp(start, end) - w.start,
          ),
    ];
  }

  Future<void> preview() async {
    try {
      final list = _parse(await load(true));
      if (_closed || _resolved) return;
      windows = list;
      if (windows.isNotEmpty) refresh();
    } catch (_) {
      // A missing call index must not interfere with the main video.
    }
  }

  // A voice hold differs from Pause. Only a hold resumes automatically.
  bool held = false;
  Duration? _priming;

  int _request = 0;
  Timer? _ticker;
  final _clock = Stopwatch();
  static int? _lastLoadMs;
  int? get remainingSeconds {
    final estimate = _lastLoadMs;
    if (!loading ||
        estimate == null ||
        estimate <= _clock.elapsedMilliseconds) {
      return null;
    }
    return ((estimate - _clock.elapsedMilliseconds) / 1000).ceil();
  }

  void _loading(bool value, {bool completed = false}) {
    if (loading == value) return;
    loading = value;
    _ticker?.cancel();
    if (value) {
      _clock
        ..reset()
        ..start();
      _ticker = Timer.periodic(const Duration(seconds: 1), (_) {
        if (_clock.elapsed >= const Duration(seconds: 25)) {
          ++_request;
          failed = true;
          _resolved = false;
          _loading(false);
          unawaited(_discard());
        } else {
          refresh();
        }
      });
    } else {
      _clock.stop();
      if (completed && _clock.elapsedMilliseconds >= 300) {
        _lastLoadMs = _clock.elapsedMilliseconds;
      }
    }
    refresh();
  }

  void _hold() {
    final game = _game;
    if (!_playing || game == null) return;
    held = true;
    if (game.value.isPlaying) unawaited(game.pause().catchError((Object _) {}));
  }

  void pauseIntent() {
    held = false;
    _playing = false;
    _queue();
    refresh();
  }

  void playIntent() {
    held = true;
    _playing = true;
    _queue();
    refresh();
  }

  Future<void> toggle() async {
    if (_closed) return;
    if (enabled) {
      ++_request;
      enabled = false;
      failed = false;
      _loading(false);
      unawaited(_discard());
      final game = _game;
      final resume = held && _playing;
      held = false;
      refresh();
      if (game != null) {
        await game.setVolume(1);
        if (resume && !_closed && !enabled && identical(game, _game)) {
          await game.play();
        }
      }
      return;
    }
    enabled = true;
    await retry();
  }

  Future<void> retry() async {
    if (_closed || !enabled) return;
    final request = ++_request;
    failed = false;
    if (active != null) _hold();
    if (!_resolved) {
      _loading(true);
      try {
        final list = _parse(await load(false));
        if (_closed || request != _request) return;
        if (list.isEmpty) throw const FormatException('Missing voices');
        windows = list;
        _resolved = true;
      } catch (_) {
        if (_closed || request != _request) return;
        failed = true;
        _loading(false);
        refresh();
        return;
      }
    }
    refresh();
    _queue();
  }

  void follow(
    VideoPlayerController? player,
    Duration position, {
    required bool playing,
    required double rate,
  }) {
    if (!identical(player, _game)) held = false;
    _game = player;
    _position = position.inMicroseconds;
    _playing = playing;
    _rate = rate;
    if (enabled || _audio != null) _queue();
  }

  VoiceWindow? get active {
    for (final slice in windows) {
      if (slice.start > _position) break;
      if (_position < slice.end) return slice;
    }
    return null;
  }

  bool get partial =>
      windows.fold<int>(0, (sum, w) => sum + w.end - w.start) <
      (until - from).inMicroseconds;

  void _queue() {
    if (_closed) return;
    _dirty = true;
    if (!_busy) {
      _busy = true;
      scheduleMicrotask(_drain);
    }
  }

  void _voiceChanged() {
    final v = _audio?.value;
    if (_closed || !enabled || v == null) return;
    if (v.hasError || v.isBuffering || held) _queue();
  }

  Future<void> _drain() async {
    try {
      while (_dirty && !_closed) {
        _dirty = false;
        final game = _game;
        if (!enabled) continue;
        final slice = active;
        if (game == null || !_playing || slice == null) {
          _priming = null;
          if (_audio?.value.isPlaying == true) await _audio!.pause();
          if (game != null && game == _game && game.value.volume != 1) {
            await game.setVolume(1);
          }
          if (_resolved) _loading(false);
          if (game != null &&
              game == _game &&
              held &&
              _playing &&
              slice == null &&
              active == null) {
            held = false;
            await game.play();
          }
          continue;
        }
        if (!_resolved || failed) {
          _hold();
          continue;
        }
        final request = _request;
        bool current() =>
            !_closed &&
            enabled &&
            request == _request &&
            _playing &&
            identical(game, _game) &&
            active == slice;
        try {
          if (_path != slice.path) {
            _hold();
            _loading(true);
            await _discard();
            if (!current()) continue;
            final uri = Uri.tryParse(slice.path);
            final streaming =
                uri != null &&
                uri.scheme == 'http' &&
                uri.host == '127.0.0.1' &&
                uri.hasPort &&
                uri.path.endsWith('.wav');
            final voice = streaming
                ? VideoPlayerController.networkUrl(uri)
                : factory?.call(File(slice.path)) ??
                      VideoPlayerController.file(File(slice.path));
            _audio = voice;
            await voice.initialize().timeout(const Duration(seconds: 15));
            if (_closed || request != _request) continue;
            voice.addListener(_voiceChanged);
            _path = slice.path;
            _dirty = true;
            continue;
          }
          final voice = _audio!;
          if (voice.value.hasError) {
            throw StateError('Voice playback unavailable');
          }
          final target = Duration(
            microseconds: slice.offset + _position - slice.start,
          );
          // play() can be acknowledged before the native decoder receives
          // audio. Require a moving clock at the requested position.
          if (_priming != null &&
              _priming == target &&
              voice.value.isPlaying &&
              voice.value.position <= target &&
              !voice.value.isCompleted) {
            continue;
          }
          if (!voice.value.isPlaying ||
              (voice.value.position - target).abs() >
                  const Duration(milliseconds: 200)) {
            _hold();
            _loading(true);
            if (factory == null) _priming = target;
            await voice.seekTo(target).timeout(const Duration(seconds: 15));
          }
          if (!current()) continue;
          if (voice.value.playbackSpeed != _rate) {
            await voice.setPlaybackSpeed(_rate);
          }
          if (!current()) continue;
          if (!voice.value.isPlaying) {
            await voice.play().timeout(const Duration(seconds: 15));
          }
          if (!current()) continue;
          if (voice.value.isBuffering ||
              !voice.value.isPlaying ||
              (_priming != null &&
                  voice.value.position <= target &&
                  !voice.value.isCompleted)) {
            _hold();
            _loading(true);
            continue;
          }
          _priming = null;
          if (game.value.volume != .15) await game.setVolume(.15);
          if (!current()) continue;
          if (held) {
            held = false;
            await game.play();
          }
          if (current()) _loading(false, completed: true);
        } catch (_) {
          if (_closed || request != _request) continue;
          await _discard();
          if (_closed || request != _request) continue;
          if (active != slice) continue;
          _hold();
          failed = true;
          _resolved = false;
          _loading(false);
          refresh();
        }
      }
    } finally {
      _busy = false;
    }
  }

  Future<void> _discard() async {
    final voice = _audio;
    voice?.removeListener(_voiceChanged);
    _audio = null;
    _priming = null;
    _path = null;
    try {
      await voice?.dispose();
    } catch (_) {}
  }

  void dispose() {
    _closed = true;
    _ticker?.cancel();
    unawaited(_discard());
  }
}

class VoiceCoverage extends CustomPainter {
  VoiceCoverage(this.windows, this.duration, this.color);
  final List<VoiceWindow> windows;
  final Duration duration;
  final Color color;
  @override
  void paint(Canvas canvas, Size size) {
    final px = size.width / duration.inMicroseconds;
    final paint = Paint()..color = color;
    for (final w in windows) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(
          Rect.fromLTRB(w.start * px, 0, w.end * px, size.height),
          const Radius.circular(2),
        ),
        paint,
      );
    }
  }

  @override
  bool shouldRepaint(VoiceCoverage old) =>
      old.windows != windows || old.duration != duration || old.color != color;
}
