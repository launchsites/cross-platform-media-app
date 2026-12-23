import 'dart:async';
import 'dart:io';
import 'package:material_ui/material_ui.dart';
import 'package:video_player/video_player.dart';

class PlaybackPart {
  final String path;
  final Duration duration;
  const PlaybackPart(this.path, this.duration);
}

/// A logical recording timeline. File boundaries stay out of the player UI.
class PlaybackTimeline {
  final List<PlaybackPart> parts;
  late final List<Duration> starts;
  late final Duration duration;
  PlaybackTimeline(List<PlaybackPart> parts)
    : parts = List.unmodifiable(parts) {
    if (parts.isEmpty || parts.any((p) => p.duration <= Duration.zero)) {
      throw ArgumentError(
        'Playable footage with positive durations is required.',
      );
    }
    var offset = Duration.zero;
    starts = [];
    for (final part in parts) {
      starts.add(offset);
      offset += part.duration;
    }
    duration = offset;
  }
  (int, Duration) locate(Duration position) {
    final clamped = Duration(
      microseconds: position.inMicroseconds.clamp(0, duration.inMicroseconds),
    );
    for (var i = parts.length - 1; i >= 0; i--) {
      if (clamped >= starts[i]) return (i, clamped - starts[i]);
    }
    return (0, Duration.zero);
  }
}

class PlaybackPage extends StatefulWidget {
  final String title;
  final List<PlaybackPart> parts;
  final VideoPlayerController Function(File)? controllerFactory;
  final Future<String?> Function(bool Function() isCurrent)? prepare;
  const PlaybackPage({
    super.key,
    required this.title,
    required this.parts,
    this.controllerFactory,
    this.prepare,
  });
  @override
  State<PlaybackPage> createState() => _PlaybackPageState();
}

class _PlaybackPageState extends State<PlaybackPage> {
  late final PlaybackTimeline timeline;
  VideoPlayerController? controller;
  int index = 0, generation = 0;
  bool changing = false, _prepared = false, _toggling = false;
  String? error;
  (int, Duration)? _failedOpen;
  @override
  void initState() {
    super.initState();
    timeline = PlaybackTimeline(widget.parts);
    _open(0, Duration.zero, play: false);
  }

  Future<void> _open(int next, Duration position, {required bool play}) async {
    if (changing) return;
    final currentGeneration = ++generation;
    bool current() => mounted && currentGeneration == generation;
    void fail(String message) {
      if (!current()) return;
      error = message;
      _failedOpen = (next, position);
      changing = false;
    }

    changing = true;
    _toggling = false;
    error = null;
    _failedOpen = null;
    if (mounted) setState(() {});
    final previous = controller;
    controller = null;
    previous?.removeListener(_changed);
    VideoPlayerController? pending;
    try {
      // Completion arrives inside VideoPlayerController.notifyListeners. Yield
      // before disposing the previous notifier or segment advance can fail.
      await Future<void>.value();
      await previous?.dispose();
      if (!current()) return;
      final prepare = widget.prepare;
      if (!_prepared && prepare != null) {
        final problem = await prepare(current);
        if (!current()) return;
        if (problem != null) {
          fail(problem);
          return;
        }
      }
      _prepared = true;
      // Seeking across a boundary must not jump over a part that disappeared
      // after the recording was checked.
      final first = index < next ? index : next;
      final last = index > next ? index : next;
      for (var part = first; part <= last; part++) {
        if (!await File(timeline.parts[part].path).exists()) {
          fail(
            'Part ${part + 1} is missing. Return to Gallery to check for a shared copy.',
          );
          return;
        }
        if (!current()) return;
      }
      final file = File(timeline.parts[next].path);
      final player = pending =
          widget.controllerFactory?.call(file) ??
          VideoPlayerController.file(file);
      await player.initialize();
      if (!current()) return;
      await player.seekTo(
        position > player.value.duration ? player.value.duration : position,
      );
      if (!current()) return;
      if (play) await player.play();
      if (!current()) return;
      controller = player;
      pending =
          null; // Ownership transfers only after all preparation succeeds.
      index = next;
      error = null;
      player.addListener(_changed);
      changing = false;
    } catch (_) {
      fail(
        'This recording could not be played. Your saved footage has been kept.',
      );
    } finally {
      final abandoned = pending;
      if (abandoned != null) {
        abandoned.removeListener(_changed);
        try {
          await abandoned.dispose();
        } catch (_) {
          /* The visible failure already reports unusable playback. */
        }
      }
      if (current()) setState(() {});
    }
  }

  void _changed() {
    final player = controller;
    if (!mounted || changing || player == null) return;
    if (player.value.hasError) {
      setState(
        () => error =
            'Playback was interrupted. The saved recording is unchanged.',
      );
      return;
    }
    if (player.value.isCompleted && index + 1 < timeline.parts.length) {
      _open(index + 1, Duration.zero, play: true);
      return;
    }
    setState(() {});
  }

  Future<void> _seek(Duration position) async {
    if (changing || controller == null || error != null) return;
    final (next, offset) = timeline.locate(position);
    final playing = controller?.value.isPlaying ?? false;
    if (next != index) {
      await _open(next, offset, play: playing);
    } else {
      await _control((player) => player.seekTo(offset));
    }
  }

  Future<void> _togglePlayback(Duration position) async {
    if (changing || _toggling || controller == null || error != null) return;
    if (position >= timeline.duration) {
      await _open(0, Duration.zero, play: true);
      return;
    }
    final currentGeneration = generation;
    setState(() => _toggling = true);
    try {
      await _control(
        (current) => current.value.isPlaying ? current.pause() : current.play(),
      );
    } finally {
      if (mounted && currentGeneration == generation) {
        setState(() => _toggling = false);
      }
    }
  }

  Future<void> _control(
    Future<void> Function(VideoPlayerController) operation,
  ) async {
    final player = controller, currentGeneration = generation;
    if (player == null || changing) return;
    try {
      await operation(player);
    } catch (_) {
      if (mounted &&
          generation == currentGeneration &&
          identical(controller, player)) {
        setState(
          () => error =
              'Playback was interrupted. The saved recording is unchanged.',
        );
      }
    }
  }

  @override
  void dispose() {
    generation++;
    controller?.removeListener(_changed);
    final player = controller;
    if (player != null) unawaited(player.dispose().catchError((Object _) {}));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final player = controller;
    final position = player == null
        ? Duration.zero
        : timeline.starts[index] + player.value.position;
    return Scaffold(
      appBar: AppBar(title: Text(widget.title)),
      body: Column(
        children: [
          Expanded(
            child: ColoredBox(
              color: Colors.black,
              child: Center(
                child: error != null
                    ? Padding(
                        padding: const EdgeInsets.all(32),
                        child: Text(
                          error!,
                          style: const TextStyle(color: Colors.white),
                        ),
                      )
                    : player == null
                    ? Semantics(
                        liveRegion: true,
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const CircularProgressIndicator(),
                            const SizedBox(height: 16),
                            Text(
                              !_prepared && widget.prepare != null
                                  ? 'Checking recording parts…'
                                  : 'Opening recording…',
                              style: const TextStyle(color: Colors.white),
                            ),
                          ],
                        ),
                      )
                    : AspectRatio(
                        aspectRatio: player.value.aspectRatio,
                        child: VideoPlayer(player),
                      ),
              ),
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                children: [
                  Slider(
                    value: position.inMilliseconds.toDouble().clamp(
                      0,
                      timeline.duration.inMilliseconds.toDouble(),
                    ),
                    max: timeline.duration.inMilliseconds.toDouble(),
                    label: _time(position),
                    onChanged: changing || player == null || error != null
                        ? null
                        : (v) => _seek(Duration(milliseconds: v.round())),
                  ),
                  LayoutBuilder(
                    builder: (context, constraints) {
                      final times = <Widget>[
                        Flexible(child: Text(_time(position))),
                        const Spacer(),
                        Flexible(
                          child: Text(
                            _time(timeline.duration),
                            textAlign: TextAlign.end,
                          ),
                        ),
                      ];
                      final controls = <Widget>[
                        IconButton(
                          tooltip: 'Back 10 seconds',
                          onPressed: changing || player == null || error != null
                              ? null
                              : () => _seek(
                                  position - const Duration(seconds: 10),
                                ),
                          icon: const Icon(Icons.replay_10),
                        ),
                        IconButton(
                          tooltip: error != null
                              ? 'Try playback again'
                              : player?.value.isPlaying == true
                              ? 'Pause'
                              : 'Play',
                          onPressed: changing || _toggling
                              ? null
                              : error != null
                              ? () {
                                  final (part, offset) =
                                      _failedOpen ?? (index, Duration.zero);
                                  _open(part, offset, play: false);
                                }
                              : player == null
                              ? null
                              : () => _togglePlayback(position),
                          icon: Icon(
                            error != null
                                ? Icons.refresh
                                : player?.value.isPlaying == true
                                ? Icons.pause
                                : Icons.play_arrow,
                          ),
                        ),
                        IconButton(
                          tooltip: 'Forward 10 seconds',
                          onPressed: changing || player == null || error != null
                              ? null
                              : () => _seek(
                                  position + const Duration(seconds: 10),
                                ),
                          icon: const Icon(Icons.forward_10),
                        ),
                      ];
                      if (constraints.maxWidth < 520 ||
                          MediaQuery.textScalerOf(context).scale(14) > 20) {
                        return Column(
                          children: [
                            Row(children: times),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.center,
                              children: controls,
                            ),
                          ],
                        );
                      }
                      return Row(
                        children: [
                          Text(_time(position)),
                          const Spacer(),
                          ...controls,
                          const Spacer(),
                          Text(_time(timeline.duration)),
                        ],
                      );
                    },
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  String _time(Duration value) =>
      '${value.inHours > 0 ? '${value.inHours}:' : ''}${(value.inMinutes % 60).toString().padLeft(2, '0')}:${(value.inSeconds % 60).toString().padLeft(2, '0')}';
}
