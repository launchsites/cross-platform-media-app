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

/// Follow the video clock. Audio never drives a seek or stalls gameplay playback.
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
      if (_closed) return;
      windows = list;
      if (windows.isNotEmpty) refresh();
    } catch (_) {
      // A missing call index must not interfere with the main video.
    }
  }

  Future<void> toggle() async {
    if (_closed || loading) return;
    failed = false;
    if (!_resolved) {
      loading = true;
      refresh();
      try {
        final list = _parse(await load(false));
        if (_closed) return;
        if (list.isEmpty) throw const FormatException('Missing voices');
        windows = list;
        _resolved = true;
      } catch (_) {
        if (_closed) return;
        failed = true;
      } finally {
        loading = false;
      }
    }
    enabled = _resolved && !enabled;
    refresh();
    _queue();
  }

  void follow(
    VideoPlayerController? player,
    Duration position, {
    required bool playing,
    required double rate,
  }) {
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

  Future<void> _drain() async {
    try {
      while (_dirty && !_closed) {
        _dirty = false;
        final game = _game;
        final slice = enabled && _playing && game != null ? active : null;
        if (slice == null || game == null) {
          if (_audio?.value.isPlaying == true) await _audio!.pause();
          if (!enabled) await _discard();
          if (game != null &&
              identical(game, _game) &&
              game.value.volume != 1) {
            await game.setVolume(1);
          }
          continue;
        }
        if (_path != slice.path) {
          await _discard();
          if (_closed || _dirty) continue;
          final file = File(slice.path);
          final voice = factory?.call(file) ?? VideoPlayerController.file(file);
          _audio = voice;
          await voice.initialize().timeout(const Duration(seconds: 15));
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
        if (!voice.value.isPlaying ||
            (voice.value.position - target).abs() >
                const Duration(milliseconds: 200)) {
          await voice.seekTo(target);
        }
        if (_closed ||
            !_playing ||
            !enabled ||
            !identical(game, _game) ||
            active != slice) {
          continue;
        }
        if (voice.value.playbackSpeed != _rate) {
          await voice.setPlaybackSpeed(_rate);
        }
        if (_closed ||
            !_playing ||
            !enabled ||
            !identical(game, _game) ||
            active != slice) {
          continue;
        }
        if (!voice.value.isPlaying) await voice.play();
        if (!_closed && identical(game, _game) && game.value.volume != .32) {
          await game.setVolume(.32);
        }
      }
    } catch (_) {
      if (!_closed) {
        failed = true;
        enabled = false;
        _resolved = false;
        await _discard();
        try {
          await _game?.setVolume(1);
        } catch (_) {}
        if (!_closed) refresh();
      }
    } finally {
      _busy = false;
    }
  }

  Future<void> _discard() async {
    final voice = _audio;
    _audio = null;
    _path = null;
    try {
      await voice?.dispose();
    } catch (_) {}
  }

  void dispose() {
    _closed = true;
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
