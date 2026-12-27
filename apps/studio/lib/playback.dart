import 'playback_scrubber.dart';
import 'playback_trace.dart';
import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'playback_voices.dart';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:material_ui/material_ui.dart';
import 'package:video_player/video_player.dart';

class PlaybackPart {
  final String path;
  final Duration duration;
  const PlaybackPart(this.path, this.duration);

  // Network playback is limited to the app's private range server.
  Uri? get loopback {
    final uri = Uri.tryParse(path);
    if (uri == null ||
        !uri.hasScheme ||
        (Platform.isWindows && uri.scheme.length == 1)) {
      return null;
    }
    if (uri.scheme != 'http' ||
        !uri.hasPort ||
        uri.port == 0 ||
        !{'127.0.0.1', '::1'}.contains(uri.host) ||
        uri.userInfo.isNotEmpty ||
        uri.hasFragment) {
      throw ArgumentError('Invalid playback address');
    }
    return uri;
  }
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
  final VoiceLoader? voices;
  final Widget? voiceProgress;
  final Future<void> Function(Uint8List png)? saveCover;
  final Duration? from, until;
  final List<PlaybackPart> parts;
  final VideoPlayerController Function(File)? controllerFactory;
  final Future<String?> Function(bool Function() isCurrent)? prepare;
  final Widget? cover;
  final bool? autoPlay;
  final Widget? Function(int index)? previewForPart;
  final void Function(int index, Duration offset)? onSeekTarget;
  final Future<String?> Function(int index, Duration offset)? scrubImage;
  final Uint8List? Function(int index, Duration offset)? cachedScrubImage;
  final void Function(int index)? prefetchScrubImages;
  final Future<void> Function(int index, Duration offset)? requestScrubImage;
  final void Function(int index, Duration offset, Uint8List bytes)?
  rememberScrubImage;
  const PlaybackPage({
    super.key,
    required this.title,
    this.voices,
    this.voiceProgress,
    this.saveCover,
    this.from,
    this.until,
    required this.parts,
    this.controllerFactory,
    this.prepare,
    this.cover,
    this.autoPlay,
    this.previewForPart,
    this.onSeekTarget,
    this.scrubImage,
    this.cachedScrubImage,
    this.requestScrubImage,
    this.prefetchScrubImages,
    this.rememberScrubImage,
  });
  @override
  State<PlaybackPage> createState() => _PlaybackPageState();
}

class _PlaybackPageState extends State<PlaybackPage>
    with WidgetsBindingObserver {
  PlaybackVoices? _voices;
  late final Duration _from, _until;
  Duration get _length => _until - _from;
  Duration _clamp(Duration t) => t < _from
      ? _from
      : t > _until
      ? _until
      : t;
  bool _pausingAtEnd = false;
  Future<void> _restart(bool play) {
    final (part, offset) = timeline.locate(_from);
    return _open(part, offset, play: play);
  }

  bool _foreground = true;
  bool _seeking = false;
  int _seekGeneration = 0;
  Duration? _waitingForMotion;
  bool? _wasBuffering;
  void _traceMotion(VideoPlayerValue value) {
    if (!PlaybackTrace.enabled) return;
    if (_wasBuffering != value.isBuffering) {
      _wasBuffering = value.isBuffering;
      PlaybackTrace.mark(value.isBuffering ? 'buffering' : 'ready');
    }
    final target = _waitingForMotion;
    if (target != null &&
        value.isPlaying &&
        !value.isBuffering &&
        value.position > target + const Duration(milliseconds: 80)) {
      PlaybackTrace.mark('moving');
      _waitingForMotion = null;
    }
  }

  void _syncVoice() {
    final p = controller;
    final value = p?.value;
    _voices?.follow(
      changing ? null : p,
      timeline.starts[index] + (value?.position ?? Duration.zero) - _from,
      playing:
          _foreground &&
          !changing &&
          !_seeking &&
          !_dragging &&
          error == null &&
          value != null &&
          (value.isPlaying || _voices?.held == true) &&
          !value.isBuffering &&
          !value.hasError &&
          !value.isCompleted,
      rate: value?.playbackSpeed ?? 1,
    );
  }

  double _speed = 1;
  VideoPlayerController? _applyingSpeed;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    _foreground = state == AppLifecycleState.resumed;
    if (!_foreground) _stopBoost();
    _syncVoice();
  }

  void _stopBoost() => _changeSpeed(1);

  void _changeSpeed(double speed) {
    if (!mounted || speed == _speed) return;
    if (speed != 1 &&
        (_dragging ||
            _toggling ||
            error != null ||
            (_speed == 1 &&
                (changing || controller?.value.isPlaying != true)))) {
      return;
    }
    setState(() => _speed = speed);
    final player = controller;
    if (player != null && !changing) unawaited(_applySpeed(player));
  }

  // Coalesce changes while a native rate request is in flight. Release must
  // always win, even when the next file takes over while the finger is down.
  Future<void> _applySpeed(VideoPlayerController player) async {
    if (identical(_applyingSpeed, player)) return;
    _applyingSpeed = player;
    try {
      while (mounted && identical(controller, player) && !changing) {
        final requested = _speed;
        try {
          await player.setPlaybackSpeed(requested);
        } catch (_) {
          if (!mounted || !identical(controller, player) || changing) return;
          if (requested == 1) {
            // Reopen at the current position if normal speed cannot be restored.
            await _open(
              index,
              player.value.position,
              play: player.value.isPlaying,
            );
            return;
          }
          setState(() => _speed = 1);
          continue;
        }
        if (_speed == requested) return;
      }
    } finally {
      if (identical(_applyingSpeed, player)) _applyingSpeed = null;
    }
  }

  Widget _videoSurface(Widget video) {
    if (defaultTargetPlatform != TargetPlatform.iOS) return video;
    final active = _speed != 1;
    return Stack(
      fit: StackFit.expand,
      children: [
        video,
        FractionallySizedBox(
          alignment: Alignment.centerRight,
          widthFactor: .45,
          child: Semantics(
            button: true,
            label: active ? 'Return to normal speed' : 'Play at double speed',
            onTap: active
                ? _stopBoost
                : controller?.value.isPlaying == true
                ? () => _changeSpeed(2)
                : null,
            child: Listener(
              onPointerCancel: (_) => _stopBoost(),
              child: GestureDetector(
                key: const ValueKey('playback-boost'),
                excludeFromSemantics: true,
                behavior: HitTestBehavior.opaque,
                supportedDevices: const {PointerDeviceKind.touch},
                onLongPressStart: (_) => _changeSpeed(2),
                onLongPressMoveUpdate: (details) {
                  if (_speed == 1) return;
                  final steps = (details.offsetFromOrigin.dx / 12)
                      .round()
                      .clamp(0, 5);
                  _changeSpeed(2 + steps / 10);
                },
                onLongPressEnd: (_) => _stopBoost(),
              ),
            ),
          ),
        ),
        if (active)
          IgnorePointer(
            child: SafeArea(
              child: Align(
                alignment: Alignment.topCenter,
                child: Container(
                  margin: const EdgeInsets.only(top: 16),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 18,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.black87,
                    borderRadius: BorderRadius.circular(28),
                  ),
                  child: Text(
                    _speed == 2 ? '2×' : '${_speed.toStringAsFixed(1)}×',
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }

  late final PlaybackTimeline timeline;
  VideoPlayerController? controller;
  int index = 0, generation = 0;
  bool changing = false, _prepared = false, _toggling = false;
  String? error;
  (int, Duration)? _failedOpen;
  Duration? _drag, _opening;
  Duration _lastGood = Duration.zero;
  bool _dragging = false;
  _WarmPlayer? _warm;
  int? _warmAttempt;
  final _frames = <(int, int), String>{};
  final _attempts = <(int, int)>{};
  Timer? _previewTimer;
  bool _previewBusy = false;
  final Stopwatch _previewClock = Stopwatch()..start();
  int _lastPreview = 0;
  bool get _autoPlay =>
      widget.autoPlay ??
      (widget.cover != null || timeline.parts.first.path.startsWith('http://'));

  VideoPlayerController _make(int i) {
    final part = timeline.parts[i];
    final uri = part.loopback;
    if (widget.controllerFactory != null) {
      return widget.controllerFactory!(File(part.path));
    }
    return uri == null
        ? VideoPlayerController.file(File(part.path))
        : VideoPlayerController.networkUrl(uri);
  }

  void _prefetch(VideoPlayerValue value) {
    if (!value.isPlaying ||
        value.isBuffering ||
        _dragging ||
        value.hasError ||
        value.isCompleted) {
      return;
    }
    if (widget.prefetchScrubImages != null &&
        value.buffered.any(
          (r) =>
              r.start <= value.position &&
              r.end - value.position >= const Duration(seconds: 3),
        )) {
      widget.prefetchScrubImages!(index);
    }
    if (index + 1 < timeline.starts.length &&
        timeline.starts[index + 1] >= _until) {
      return;
    }
    final remaining = value.duration - value.position;
    if (remaining <= const Duration(seconds: 12) &&
        index + 1 < timeline.parts.length &&
        _warmAttempt != index + 1) {
      _warmAttempt = index + 1;
      try {
        _warm = _WarmPlayer(index + 1, _make(index + 1));
      } catch (_) {
        // Reopen normally if the speculative controller is unavailable.
      }
    }
    if (widget.scrubImage == null ||
        _previewBusy ||
        remaining <= const Duration(seconds: 20) ||
        _previewClock.elapsedMilliseconds - _lastPreview < 5000 ||
        !value.buffered.any(
          (r) =>
              r.start <= value.position &&
              r.end - value.position >= const Duration(seconds: 20),
        )) {
      return;
    }
    final minutes = (timeline.parts[index].duration.inSeconds / 60).ceil();
    for (var m = 0; m < minutes; m++) {
      if (!_attempts.contains((index, m))) {
        _attempts.add((index, m));
        _lastPreview = _previewClock.elapsedMilliseconds;
        unawaited(_preview((index, m)));
        break;
      }
    }
  }

  (int, int) _frameKey(Duration at) {
    final (part, offset) = timeline.locate(at);
    return (
      part,
      offset.inMinutes.clamp(
        0,
        (timeline.parts[part].duration.inMicroseconds - 1) ~/
            Duration.microsecondsPerMinute,
      ),
    );
  }

  Future<void> _preview((int, int) key) async {
    final fetch = widget.scrubImage;
    if (fetch == null ||
        !mounted ||
        changing ||
        _previewBusy ||
        _frames.containsKey(key)) {
      return;
    }
    _previewBusy = true;
    try {
      final path = await fetch(key.$1, Duration(minutes: key.$2));
      if (mounted && path != null) {
        if (_frames.length >= 120) _frames.remove(_frames.keys.first);
        _frames[key] = path;
        if (_drag != null && _frameKey(_drag!) == key) setState(() {});
      }
    } catch (_) {
      // Scrubbing and playback work even if a thumbnail cannot be generated.
    } finally {
      _previewBusy = false;
      if (mounted && _drag != null && _frameKey(_drag!) != key) {
        _schedulePreview();
      }
    }
  }

  bool _requestingFrame = false;
  Duration? _queuedFrame;
  Duration? _seekCover;

  Future<void> _loadFrame(Duration at) async {
    final request = widget.requestScrubImage;
    if (request == null) return;
    if (_requestingFrame) {
      _queuedFrame = at;
      return;
    }
    _requestingFrame = true;
    try {
      final (part, offset) = timeline.locate(at);
      await request(part, offset);
      if (mounted && (_drag != null || _inFlight != null)) setState(() {});
    } catch (_) {
      // Optional previews must never delay seeking.
    } finally {
      _requestingFrame = false;
      final next = _queuedFrame;
      _queuedFrame = null;
      if (mounted && next != null && _drag == next) unawaited(_loadFrame(next));
    }
  }

  void _schedulePreview() {
    if (widget.prefetchScrubImages != null &&
        (_previewTimer?.isActive ?? false)) {
      return;
    }
    _previewTimer?.cancel();
    if (widget.requestScrubImage != null) {
      _previewTimer = Timer(const Duration(milliseconds: 70), () {
        if (_drag case final at?) unawaited(_loadFrame(at));
      });
    } else if (widget.scrubImage != null) {
      _previewTimer = Timer(const Duration(milliseconds: 180), () {
        if (_drag != null) unawaited(_preview(_frameKey(_drag!)));
      });
    }
  }

  Widget? _scrubView(Duration at) {
    final (part, offset) = timeline.locate(at);
    final bytes = widget.cachedScrubImage?.call(part, offset);
    if (bytes != null) {
      return Image.memory(
        bytes,
        fit: BoxFit.contain,
        gaplessPlayback: true,
        errorBuilder: (_, _, _) => const SizedBox.shrink(),
      );
    }
    final path = _frames[_frameKey(at)];
    if (path != null) {
      return Image.file(
        File(path),
        fit: BoxFit.contain,
        gaplessPlayback: true,
        errorBuilder: (_, _, _) => const SizedBox.shrink(),
      );
    }
    return null;
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    timeline = PlaybackTimeline(widget.parts);
    _from = widget.from ?? Duration.zero;
    _until = widget.until ?? timeline.duration;
    if (_from.isNegative || _until <= _from || _until > timeline.duration) {
      throw ArgumentError('Invalid playback interval');
    }
    final loader = widget.voices;
    if (loader != null) {
      _voices = PlaybackVoices(
        loader,
        timeline.duration,
        () {
          if (mounted) setState(() {});
        },
        factory: widget.controllerFactory,
        from: _from,
        until: _until,
      );
      unawaited(_voices!.preview());
    }
    _restart(_autoPlay);
  }

  Future<void> _open(int next, Duration position, {required bool play}) async {
    if (changing) return;
    PlaybackTrace.mark('opening', next);
    _seekGeneration++;
    _seeking = false;
    final currentGeneration = ++generation;
    bool current() => mounted && currentGeneration == generation;
    void fail(String message) {
      if (!current()) return;
      _speed = 1;
      error = message;
      _failedOpen = (next, position);
      changing = false;
    }

    changing = true;
    _syncVoice();
    _opening = timeline.starts[next] + position;
    final warm = _warm;
    _warm = null;
    _warmAttempt = null;
    if (warm != null && warm.index != next) warm.discard();
    _toggling = false;
    error = null;
    _failedOpen = null;
    if (mounted) setState(() {});
    final previous = controller;
    // Hold the outgoing picture when advancing automatically. A completed
    // player cannot emit audio while its replacement becomes ready.
    final holdFrame =
        previous != null &&
        previous.value.isCompleted &&
        next == index + 1 &&
        position == Duration.zero;
    if (!holdFrame) controller = null;
    previous?.removeListener(_changed);
    VideoPlayerController? pending;
    try {
      // Completion arrives inside VideoPlayerController.notifyListeners. Yield
      // before disposing the previous notifier or segment advance can fail.
      await Future<void>.value();
      if (!holdFrame) await previous?.dispose();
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
        if (timeline.parts[part].loopback == null &&
            !await File(timeline.parts[part].path).exists()) {
          fail(
            'Part ${part + 1} is missing. Return to Gallery to check for a shared copy.',
          );
          return;
        }
        if (!current()) return;
      }
      final ready = warm?.index == next ? await warm!.take() : null;
      pending = ready;
      if (!current()) return;
      final player = pending = ready ?? _make(next);
      if (ready == null) {
        await player.initialize().timeout(const Duration(seconds: 45));
      }
      if (!current()) return;
      PlaybackTrace.mark('initialized');
      if (position != Duration.zero || widget.controllerFactory != null) {
        await player
            .seekTo(
              position > player.value.duration
                  ? player.value.duration
                  : position,
            )
            .timeout(const Duration(seconds: 15));
      }
      if (!current()) return;
      PlaybackTrace.mark(play ? 'play' : 'paused');
      _waitingForMotion = play ? position : null;
      final waitForVoice = play && _voices?.enabled == true;
      if (play && !waitForVoice) await player.play();
      if (!current()) return;
      controller = player;
      pending =
          null; // Ownership transfers only after all preparation succeeds.
      index = next;
      _lastGood = position;
      error = null;
      player.addListener(_changed);
      changing = false;
      _syncVoice();
      if (waitForVoice) _voices!.playIntent();
      if (_speed != 1) unawaited(_applySpeed(player));
    } catch (_) {
      fail(
        'This recording could not be played. Your saved footage has been kept.',
      );
    } finally {
      warm?.discard();
      if (holdFrame && current()) {
        if (identical(controller, previous)) controller = null;
        unawaited(previous.dispose().catchError((Object _) {}));
      }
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

  final _picture = GlobalKey();
  bool _capturing = false;
  int _coverAttempts = 0;
  Duration? _lastCapture;

  // Capture the video texture alone, never subtitles, controls or other UI.
  void _rememberFrame(VideoPlayerController player) {
    final save = widget.saveCover;
    final remember = widget.rememberScrubImage;
    final offset = player.value.position;
    final part = index;
    final seek = _seekGeneration;
    bool valid() =>
        mounted &&
        !changing &&
        player == controller &&
        seek == _seekGeneration &&
        !_dragging &&
        _inFlight == null &&
        !player.value.isBuffering &&
        player.value.isPlaying;
    if (_capturing || !valid() || offset.inMilliseconds < 650) return;
    final cover = save != null && _coverAttempts < 2;
    if (cover) {
      if (offset.inMilliseconds < 650 + _coverAttempts * 800) return;
      _coverAttempts++;
    } else {
      if (remember == null ||
          (_lastCapture != null &&
              _previewClock.elapsed - _lastCapture! <
                  const Duration(seconds: 2))) {
        return;
      }
      _lastCapture = _previewClock.elapsed;
      if (widget.cachedScrubImage?.call(part, offset) != null) return;
    }
    _capturing = true;
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      try {
        if (!valid()) return;
        final render = _picture.currentContext?.findRenderObject();
        if (render is! RenderRepaintBoundary ||
            !render.hasSize ||
            render.size.isEmpty) {
          return;
        }
        final image = await render.toImage(
          pixelRatio: (cover ? 480 : 192) / render.size.longestSide,
        );
        try {
          final frame = await image.toByteData(format: ui.ImageByteFormat.png);
          if (!valid() ||
              frame == null ||
              frame.lengthInBytes < (cover ? 2500 : 800)) {
            return;
          }
          final bytes = Uint8List.sublistView(frame);
          if (cover) {
            await save(bytes);
            _coverAttempts = 2;
          } else {
            remember?.call(part, offset, bytes);
          }
        } finally {
          image.dispose();
        }
      } catch (_) {
        // A platform texture may not support readback. Never interrupt playback.
      } finally {
        _capturing = false;
      }
    });
  }

  void _changed() {
    final player = controller;
    if (!mounted || changing || player == null) return;
    _syncVoice();
    if (player.value.hasError) {
      _speed = 1;
      _failedOpen ??= (index, _lastGood);
      setState(
        () => error =
            'Playback was interrupted. The saved recording is unchanged.',
      );
      return;
    }
    if (error != null) return;
    if (!player.value.isBuffering) _seekCover = null;
    if (!_seeking) _traceMotion(player.value);
    _lastGood = player.value.position;
    _rememberFrame(player);
    if (widget.until != null && timeline.starts[index] + _lastGood >= _until) {
      if (player.value.isPlaying && !_pausingAtEnd) {
        _pausingAtEnd = true;
        unawaited(
          _control((p) => p.pause()).whenComplete(() => _pausingAtEnd = false),
        );
      }
      if (_speed != 1) _stopBoost();
      setState(() {});
      return;
    }
    _prefetch(player.value);
    if (!_dragging &&
        player.value.isCompleted &&
        index + 1 < timeline.parts.length) {
      _open(index + 1, Duration.zero, play: true);
      return;
    }
    if (player.value.isCompleted && _speed != 1) _stopBoost();
    setState(() {});
  }

  Timer? _skipTimer;
  Duration? _skipTarget, _skipOrigin, _inFlight;
  bool _skipReady = false;

  void _clearSkips() {
    _skipTimer?.cancel();
    _skipTarget = _skipOrigin = null;
    _skipReady = false;
  }

  void _skip(int seconds, Duration position) {
    _skipOrigin ??= _inFlight ?? position;
    _skipTimer?.cancel();
    setState(() {
      _skipReady = false;
      _skipTarget = _clamp(
        (_skipTarget ?? _skipOrigin!) + Duration(seconds: seconds),
      );
    });
    _skipTimer = Timer(const Duration(milliseconds: 320), () {
      _skipReady = true;
      _flushSkips();
    });
  }

  void _flushSkips() {
    if (!mounted || !_skipReady || _inFlight != null || changing) return;
    final target = _skipTarget;
    final origin = _skipOrigin;
    setState(_clearSkips);
    if (error == null && target != null && target != origin) {
      unawaited(_seek(target));
    }
  }

  Future<void> _seek(Duration position) async {
    if (changing || controller == null || error != null) return;
    _clearSkips();
    final target = _clamp(position);
    setState(() {
      _seekCover = null;
      _inFlight = target;
    });
    try {
      await _seekNow(target);
    } finally {
      if (mounted && identical(_inFlight, target)) {
        setState(() {
          _inFlight = null;
          // A completed seek can still be waiting for the first playable frame.
          if (error == null && controller?.value.isBuffering == true) {
            _seekCover = target;
          }
        });
        _flushSkips();
      }
    }
  }

  Future<void> _seekNow(Duration position) async {
    if (changing || controller == null || error != null) return;
    _stopBoost();
    final (next, offset) = timeline.locate(_clamp(position));
    final playing =
        controller?.value.isPlaying == true || _voices?.held == true;
    PlaybackTrace.mark(playing ? 'seek' : 'seek-paused', next);
    widget.onSeekTarget?.call(next, offset);
    if (next == index) {
      _warm?.discard();
      _warm = null;
      _warmAttempt = null;
    }
    if (next != index) {
      await _open(next, offset, play: playing);
    } else {
      final request = ++_seekGeneration;
      final player = controller!;
      setState(() => _seeking = true);
      _syncVoice();
      try {
        if (playing && _voices?.enabled == true) await player.pause();
        await player.seekTo(offset).timeout(const Duration(seconds: 15));
        if (!mounted || request != _seekGeneration) return;
        PlaybackTrace.mark('seek-ready');
        _waitingForMotion = playing ? offset : null;
      } catch (_) {
        if (!mounted || request != _seekGeneration) return;
        PlaybackTrace.mark('seek-failed');
        _failedOpen = (next, offset);
        error =
            'This spot is taking too long to load. Tap retry to continue here.';
      } finally {
        if (mounted && request == _seekGeneration) {
          setState(() => _seeking = false);
          _syncVoice();
          if (playing && error == null && _voices?.enabled == true) {
            _voices!.playIntent();
          }
        }
      }
    }
  }

  Future<void> _togglePlayback(Duration position) async {
    if (changing || _toggling || controller == null || error != null) return;
    _stopBoost();
    if (position >= _until) {
      await _restart(true);
      return;
    }
    final voice = _voices;
    if (voice != null && voice.enabled) {
      if (voice.held) {
        voice.pauseIntent();
        return;
      }
      if (!controller!.value.isPlaying) {
        voice.playIntent();
        return;
      }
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
    WidgetsBinding.instance.removeObserver(this);
    _voices?.dispose();
    generation++;
    _clearSkips();
    _previewTimer?.cancel();
    _warm?.discard();
    controller?.removeListener(_changed);
    final player = controller;
    if (player != null) unawaited(player.dispose().catchError((Object _) {}));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final player = controller;
    final position = _clamp(
      _drag ??
          _skipTarget ??
          _inFlight ??
          (player == null
              ? _opening ?? Duration.zero
              : timeline.starts[index] + player.value.position),
    );
    final waiting = _skipTarget ?? _inFlight ?? _seekCover;
    final still = waiting == null ? null : _scrubView(waiting);
    final voices = _voices;
    final canSkip =
        error == null &&
        !_dragging &&
        (_inFlight != null || (!changing && player != null));
    final delta =
        (_skipTarget ?? Duration.zero) - (_skipOrigin ?? Duration.zero);
    final timeLabel =
        _time(position - _from) +
        (_skipTarget == null
            ? ''
            : '  ${delta.isNegative ? "" : "+"}${delta.inSeconds}s');
    final available = voices != null && voices.windows.isNotEmpty;
    return Scaffold(
      appBar: AppBar(
        title: Text(widget.title, maxLines: 1, overflow: TextOverflow.ellipsis),
        actions: [
          if (available)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Semantics(
                toggled: voices.enabled,
                child: TextButton.icon(
                  onPressed: voices.toggle,
                  icon: voices.loading
                      ? const SizedBox.square(
                          dimension: 18,
                          child: CircularProgressIndicator.adaptive(
                            strokeWidth: 2,
                          ),
                        )
                      : Icon(
                          voices.enabled
                              ? Icons.record_voice_over
                              : Icons.voice_over_off,
                        ),
                  label: Text(
                    voices.loading || voices.failed
                        ? 'Turn off voices'
                        : 'Voices',
                  ),
                ),
              ),
            ),
        ],
      ),
      body: Column(
        children: [
          Expanded(
            child: _videoSurface(
              ColoredBox(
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
                      ? Stack(
                          alignment: Alignment.center,
                          children: [
                            if (still != null)
                              SizedBox.expand(child: still)
                            else if (widget.cover != null)
                              widget.cover!,
                            if (widget.cover == null &&
                                !_prepared &&
                                widget.prepare != null)
                              const Text(
                                'Checking recording parts…',
                                style: TextStyle(color: Colors.white),
                              ),
                            const _DelayedSpinner(),
                          ],
                        )
                      : Stack(
                          alignment: Alignment.center,
                          children: [
                            AspectRatio(
                              aspectRatio: player.value.aspectRatio,
                              child:
                                  widget.saveCover == null &&
                                      widget.rememberScrubImage == null
                                  ? VideoPlayer(player)
                                  : RepaintBoundary(
                                      key: _picture,
                                      child: VideoPlayer(player),
                                    ),
                            ),
                            if (still != null)
                              Positioned.fill(
                                child: ColoredBox(
                                  color: Colors.black,
                                  child: still,
                                ),
                              ),
                            if (player.value.isBuffering ||
                                changing ||
                                _seeking)
                              const _DelayedSpinner(),
                          ],
                        ),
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
                  if (available &&
                      (voices.loading || voices.failed || voices.partial)) ...[
                    if (voices.failed)
                      TextButton(
                        onPressed: voices.retry,
                        child: const Text('Retry voices'),
                      )
                    else if (voices.loading && voices.remainingSeconds != null)
                      Text(
                        'Loading voices… About ${voices.remainingSeconds}s left',
                      )
                    else if (voices.loading && widget.voiceProgress != null)
                      widget.voiceProgress!
                    else
                      Text(
                        voices.loading
                            ? 'Loading voices…'
                            : 'Voices available in marked sections',
                        style: Theme.of(context).textTheme.bodySmall,
                        textAlign: TextAlign.center,
                      ),
                    if (voices.partial && !voices.failed)
                      Padding(
                        padding: const EdgeInsets.fromLTRB(24, 6, 24, 0),
                        child: CustomPaint(
                          painter: VoiceCoverage(
                            voices.windows,
                            _length,
                            Theme.of(context).colorScheme.primary,
                          ),
                          child: const SizedBox(
                            width: double.infinity,
                            height: 4,
                          ),
                        ),
                      ),
                  ],
                  PlaybackScrubber(
                    preview: _drag == null ? null : _scrubView(_drag!),
                    onCancel: () {
                      _previewTimer?.cancel();
                      setState(() {
                        _dragging = false;
                        _drag = null;
                      });
                      _syncVoice();
                    },
                    value: position.inMicroseconds / 1000,
                    min: _from.inMicroseconds / 1000,
                    max: _until.inMicroseconds / 1000,
                    label: _time(position - _from),
                    onChangeStart: (_) {
                      _stopBoost();
                      _clearSkips();
                      _dragging = true;
                      _syncVoice();
                    },
                    onChangeEnd: (v) {
                      if (!mounted) return;
                      _previewTimer?.cancel();
                      setState(() {
                        _dragging = false;
                        _drag = null;
                      });
                      _seek(Duration(microseconds: (v * 1000).round()));
                    },
                    onChanged: changing || player == null || error != null
                        ? null
                        : (v) {
                            final at = Duration(
                              microseconds: (v * 1000).round(),
                            );
                            if (!_dragging) {
                              _seek(at);
                              return;
                            }
                            setState(() => _drag = at);
                            _schedulePreview();
                          },
                  ),
                  LayoutBuilder(
                    builder: (context, constraints) {
                      final times = <Widget>[
                        Flexible(child: Text(timeLabel)),
                        const Spacer(),
                        Flexible(
                          child: Text(_time(_length), textAlign: TextAlign.end),
                        ),
                      ];
                      final controls = <Widget>[
                        IconButton(
                          tooltip: 'Back 10 seconds',
                          onPressed: canSkip
                              ? () => _skip(-10, position)
                              : null,
                          icon: const Icon(Icons.replay_10),
                        ),
                        IconButton(
                          tooltip: error != null
                              ? 'Try playback again'
                              : (player?.value.isPlaying == true ||
                                    voices?.held == true)
                              ? 'Pause'
                              : 'Play',
                          onPressed: changing || _toggling
                              ? null
                              : error != null
                              ? () {
                                  final (part, offset) =
                                      _failedOpen ?? (index, Duration.zero);
                                  _open(part, offset, play: _autoPlay);
                                }
                              : player == null
                              ? null
                              : () => _togglePlayback(position),
                          icon: Icon(
                            error != null
                                ? Icons.refresh
                                : (player?.value.isPlaying == true ||
                                      voices?.held == true)
                                ? Icons.pause
                                : Icons.play_arrow,
                          ),
                        ),
                        IconButton(
                          tooltip: 'Forward 10 seconds',
                          onPressed: canSkip ? () => _skip(10, position) : null,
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
                          Expanded(child: Text(timeLabel)),
                          ...controls,
                          Expanded(
                            child: Text(
                              _time(_length),
                              textAlign: TextAlign.end,
                            ),
                          ),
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

/// A single silent standby controller. Ownership transfers to the page exactly
/// once. Only the active controller can receive play commands.
class _WarmPlayer {
  _WarmPlayer(this.index, this.player) {
    ready = _initialize();
  }
  final int index;
  final VideoPlayerController player;
  late final Future<bool> ready;
  bool _owned = true;
  Future<bool> _initialize() async {
    try {
      await player.initialize();
      return true;
    } catch (_) {
      discard();
      return false;
    }
  }

  Future<VideoPlayerController?> take() async {
    final initialized = await ready.timeout(
      const Duration(seconds: 2),
      onTimeout: () => false,
    );
    if (!initialized || !_owned || player.value.hasError) {
      discard();
      return null;
    }
    _owned = false;
    return player;
  }

  void discard() {
    if (!_owned) return;
    _owned = false;
    unawaited(player.dispose().catchError((Object _) {}));
  }
}

class _DelayedSpinner extends StatefulWidget {
  const _DelayedSpinner();
  @override
  State<_DelayedSpinner> createState() => _DelayedSpinnerState();
}

class _DelayedSpinnerState extends State<_DelayedSpinner> {
  Timer? timer;
  bool visible = false;
  @override
  void initState() {
    super.initState();
    timer = Timer(
      const Duration(seconds: 2),
      () => setState(() => visible = true),
    );
  }

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) =>
      visible ? const CircularProgressIndicator() : const SizedBox.shrink();
}
