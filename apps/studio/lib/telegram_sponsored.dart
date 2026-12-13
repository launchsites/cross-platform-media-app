import 'dart:async';
import 'dart:io';

import 'package:flutter/rendering.dart';
import 'package:material_ui/material_ui.dart';
import 'package:studio_telegram/studio_telegram.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:video_player/video_player.dart';

/// Telegram service content for the channel the user is actually viewing.
/// Empty service responses render nothing; no app-owned advertisements or
/// independent counters are added. Off-screen construction starts no request.
class TelegramSponsoredSection extends StatefulWidget {
  const TelegramSponsoredSection({
    super.key,
    required this.account,
    required this.chatId,
  });
  final TelegramAccount account;
  final int chatId;
  @override
  State<TelegramSponsoredSection> createState() =>
      _TelegramSponsoredSectionState();
}

class _TelegramSponsoredSectionState extends State<TelegramSponsoredSection>
    with WidgetsBindingObserver {
  final _positionKey = GlobalKey();
  ScrollPosition? _position;
  Animation<double>? _routeAnimation;
  List<TelegramSponsoredMessage> _messages = const [];
  bool _requested = false, _loading = false, _checkScheduled = false;
  bool _foreground = true;
  String? _error;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _foreground = _isForeground;
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextPosition = Scrollable.maybeOf(context)?.position;
    if (nextPosition != _position) {
      _position?.removeListener(_scheduleVisibility);
      _position = nextPosition;
      _position?.addListener(_scheduleVisibility);
    }
    final nextAnimation = ModalRoute.of(context)?.animation;
    if (nextAnimation != _routeAnimation) {
      _routeAnimation?.removeListener(_scheduleVisibility);
      _routeAnimation = nextAnimation;
      _routeAnimation?.addListener(_scheduleVisibility);
    }
    _scheduleVisibility();
  }

  @override
  void didUpdateWidget(TelegramSponsoredSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.account != widget.account ||
        oldWidget.chatId != widget.chatId) {
      _generation++;
      _messages = const [];
      _requested = _loading = false;
      _error = null;
      _scheduleVisibility();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!mounted) return;
    setState(() => _foreground = state == AppLifecycleState.resumed);
    _scheduleVisibility();
  }

  void _scheduleVisibility() {
    if (_checkScheduled || !mounted) return;
    _checkScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkScheduled = false;
      if (!mounted || !_foreground || _requested || _loading) return;
      if (_visible(context, _positionKey, entirely: false)) unawaited(_load());
    });
  }

  Future<void> _load() async {
    final generation = ++_generation;
    setState(() {
      _requested = _loading = true;
      _error = null;
    });
    try {
      final messages = await widget.account.loadSponsoredMessages(
        widget.chatId,
      );
      if (mounted && generation == _generation) {
        setState(() => _messages = messages);
      }
    } catch (_) {
      if (mounted && generation == _generation) {
        setState(
          () => _error = 'Telegram channel messages could not be loaded.',
        );
      }
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _loading = false);
      }
    }
  }

  @override
  void dispose() {
    _generation++;
    WidgetsBinding.instance.removeObserver(this);
    _position?.removeListener(_scheduleVisibility);
    _routeAnimation?.removeListener(_scheduleVisibility);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!_requested) {
      return SizedBox(key: _positionKey, width: double.infinity, height: 1);
    }
    return Column(
      key: _positionKey,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_loading) ...[
          const LinearProgressIndicator(),
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: Text('Loading Telegram channel messages…'),
          ),
        ],
        if (_error != null)
          Row(
            children: [
              Expanded(child: Text(_error!)),
              TextButton(
                onPressed: _loading ? null : _load,
                child: const Text('Retry'),
              ),
            ],
          ),
        for (final message in _messages)
          _TelegramSponsoredMessageView(
            key: ValueKey('${widget.chatId}:${message.messageId}'),
            account: widget.account,
            chatId: widget.chatId,
            message: message,
            foreground: _foreground,
          ),
      ],
    );
  }
}

class _TelegramSponsoredMessageView extends StatefulWidget {
  const _TelegramSponsoredMessageView({
    super.key,
    required this.account,
    required this.chatId,
    required this.message,
    required this.foreground,
  });
  final TelegramAccount account;
  final int chatId;
  final TelegramSponsoredMessage message;
  final bool foreground;
  @override
  State<_TelegramSponsoredMessageView> createState() =>
      _TelegramSponsoredMessageViewState();
}

class _TelegramSponsoredMessageViewState
    extends State<_TelegramSponsoredMessageView> {
  final _contentKey = GlobalKey();
  ScrollPosition? _position;
  Animation<double>? _routeAnimation;
  VideoPlayerController? _video;
  bool _photo = false, _preparing = false, _mediaReady = false;
  bool _checkScheduled = false, _viewAttempted = false, _viewed = false;
  bool _opening = false, _muted = true;
  String? _mediaError, _viewError, _linkError;
  int _mediaGeneration = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_prepareMedia());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final nextPosition = Scrollable.maybeOf(context)?.position;
    if (_position != nextPosition) {
      _position?.removeListener(_scheduleVisibility);
      _position = nextPosition;
      _position?.addListener(_scheduleVisibility);
    }
    final nextAnimation = ModalRoute.of(context)?.animation;
    if (_routeAnimation != nextAnimation) {
      _routeAnimation?.removeListener(_scheduleVisibility);
      _routeAnimation = nextAnimation;
      _routeAnimation?.addListener(_scheduleVisibility);
    }
    _scheduleVisibility();
  }

  @override
  void didUpdateWidget(_TelegramSponsoredMessageView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.foreground) unawaited(_video?.pause());
    _scheduleVisibility();
  }

  Future<void> _prepareMedia() async {
    final generation = ++_mediaGeneration;
    final previous = _video;
    _video = null;
    previous?.removeListener(_videoChanged);
    try {
      await previous?.dispose();
    } catch (_) {
      // An old player's failure does not prevent retrying the actual file.
    }
    _mediaError = null;
    _muted = true;
    _mediaReady = widget.message.mediaPath == null;
    _photo = false;
    if (_mediaReady) {
      _scheduleVisibility();
      return;
    }
    if (mounted) setState(() => _preparing = true);
    VideoPlayerController? created;
    try {
      final path = widget.message.mediaPath!;
      if (FileSystemEntity.typeSync(path, followLinks: false) !=
          FileSystemEntityType.file) {
        throw const FileSystemException('Media unavailable');
      }
      var photo = widget.message.mediaType == 'photo';
      if (widget.message.mediaType == 'animation') {
        final handle = await File(path).open();
        try {
          final bytes = await handle.read(6);
          photo =
              bytes.length == 6 &&
              String.fromCharCodes(bytes).startsWith('GIF8');
        } finally {
          await handle.close();
        }
      }
      if (!photo) {
        created = VideoPlayerController.file(
          File(path),
          videoPlayerOptions: VideoPlayerOptions(mixWithOthers: true),
        );
        await created.initialize();
        await created.setVolume(0); // No automatic sponsored audio.
        await created.setLooping(widget.message.mediaType == 'animation');
      }
      if (!mounted || generation != _mediaGeneration) {
        await created?.dispose();
        return;
      }
      setState(() {
        _photo = photo;
        _video = created;
        _preparing = false;
      });
      created?.addListener(_videoChanged);
      _scheduleVisibility();
    } catch (_) {
      await created?.dispose();
      if (mounted && generation == _mediaGeneration) {
        setState(() {
          _preparing = false;
          _mediaError = 'Telegram’s media could not be displayed.';
        });
      }
    }
  }

  void _videoChanged() {
    final video = _video;
    if (!mounted || video == null) return;
    if (video.value.hasError) {
      setState(() {
        _mediaReady = false;
        _mediaError = 'Telegram’s media playback was interrupted.';
      });
    } else {
      // Initialization alone is not a shown video. Native presentation must
      // advance after the user's explicit Play action before reporting a view.
      if (video.value.isInitialized && video.value.position > Duration.zero) {
        _mediaReady = true;
      }
      setState(() {});
    }
    _scheduleVisibility();
  }

  void _imagePainted(int? frame) {
    if (frame == null || _mediaReady) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _mediaReady) return;
      setState(() => _mediaReady = true);
      _scheduleVisibility();
    });
  }

  void _imageFailed() {
    if (_mediaError != null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _mediaError != null) return;
      setState(() {
        _mediaReady = false;
        _mediaError = 'Telegram’s image could not be displayed.';
      });
    });
  }

  Future<void> _retryMedia() async {
    final path = widget.message.mediaPath;
    if (path != null) await FileImage(File(path)).evict();
    await _prepareMedia();
  }

  Future<void> _toggleVideo() async {
    final video = _video;
    if (video == null) return;
    try {
      if (video.value.isPlaying) {
        await video.pause();
      } else {
        await video.play();
      }
    } catch (_) {
      if (mounted) {
        setState(() => _mediaError = 'Telegram’s media could not be played.');
      }
    }
  }

  Future<void> _toggleMute() async {
    final video = _video;
    if (video == null) return;
    try {
      final muted = !_muted;
      await video.setVolume(muted ? 0 : 1);
      if (mounted) setState(() => _muted = muted);
    } catch (_) {
      if (mounted) {
        setState(() => _mediaError = 'The media sound could not be changed.');
      }
    }
  }

  void _scheduleVisibility() {
    if (!mounted || _checkScheduled) return;
    _checkScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _checkScheduled = false;
      if (!mounted) return;
      final visible = widget.foreground && _visible(context, _contentKey);
      if (!visible && _video?.value.isPlaying == true) {
        unawaited(_video!.pause());
      }
      if (visible && _mediaReady && !_viewAttempted && !_viewed) {
        unawaited(_markViewed());
      }
    });
  }

  Future<void> _markViewed() async {
    _viewAttempted = true;
    try {
      await widget.account.markSponsoredMessageVisible(
        widget.chatId,
        widget.message.messageId,
      );
      _viewed = true;
    } catch (_) {
      if (mounted) {
        setState(
          () => _viewError = 'Telegram could not confirm this message view.',
        );
      }
    }
  }

  Future<void> _open({bool media = false}) async {
    if (_opening) return;
    final url = widget.message.url;
    if (!{'https', 'http', 'tg'}.contains(url.scheme) ||
        (url.scheme != 'tg' && url.host.isEmpty)) {
      setState(
        () => _linkError = 'This Telegram link cannot be opened safely.',
      );
      return;
    }
    setState(() {
      _opening = true;
      _linkError = null;
    });
    try {
      await widget.account.clickSponsoredMessage(
        widget.chatId,
        widget.message.messageId,
        media: media,
      );
      if (!await launchUrl(url, mode: LaunchMode.externalApplication)) {
        throw StateError('Unavailable');
      }
    } catch (_) {
      if (mounted) {
        setState(
          () =>
              _linkError = 'This Telegram link could not be opened. Try again.',
        );
      }
    } finally {
      if (mounted) setState(() => _opening = false);
    }
  }

  @override
  void dispose() {
    _mediaGeneration++;
    _position?.removeListener(_scheduleVisibility);
    _routeAnimation?.removeListener(_scheduleVisibility);
    _video?.removeListener(_videoChanged);
    unawaited(_video?.dispose().catchError((Object _) {}));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final message = widget.message;
    final video = _video;
    final text = Theme.of(context).textTheme;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Column(
            key: _contentKey,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                message.isRecommended
                    ? 'Recommended · Telegram'
                    : 'Sponsored · Telegram',
                style: text.labelMedium,
              ),
              const SizedBox(height: 6),
              if (message.title.isNotEmpty)
                Text(message.title, style: text.titleMedium),
              if (message.text.isNotEmpty) Text(message.text),
              if (_preparing)
                const Padding(
                  padding: EdgeInsets.all(16),
                  child: LinearProgressIndicator(),
                ),
              if (_mediaError != null) Text(_mediaError!),
              if (_photo && message.mediaPath != null)
                GestureDetector(
                  onTap: _opening ? null : () => _open(media: true),
                  child: Image.file(
                    File(message.mediaPath!),
                    key: ValueKey(_mediaGeneration),
                    height: 240,
                    fit: BoxFit.contain,
                    cacheWidth: 1600,
                    frameBuilder: (context, child, frame, synchronous) {
                      _imagePainted(frame);
                      return child;
                    },
                    errorBuilder: (_, _, _) {
                      _imageFailed();
                      return const Text(
                        'Telegram’s image could not be displayed.',
                      );
                    },
                  ),
                ),
              if (video != null && video.value.isInitialized)
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 280),
                  child: AspectRatio(
                    aspectRatio: video.value.aspectRatio > 0
                        ? video.value.aspectRatio
                        : 16 / 9,
                    child: VideoPlayer(video),
                  ),
                ),
              if (message.sponsorInfo.isNotEmpty)
                Text(message.sponsorInfo, style: text.bodySmall),
              if (message.additionalInfo.isNotEmpty)
                Text(message.additionalInfo, style: text.bodySmall),
            ],
          ),
          if (video != null)
            Wrap(
              spacing: 8,
              children: [
                TextButton.icon(
                  onPressed: _toggleVideo,
                  icon: Icon(
                    video.value.isPlaying ? Icons.pause : Icons.play_arrow,
                  ),
                  label: Text(video.value.isPlaying ? 'Pause' : 'Play'),
                ),
                TextButton.icon(
                  onPressed: _toggleMute,
                  icon: Icon(_muted ? Icons.volume_off : Icons.volume_up),
                  label: Text(_muted ? 'Unmute' : 'Mute'),
                ),
              ],
            ),
          if (_mediaError != null)
            TextButton(
              onPressed: _retryMedia,
              child: const Text('Retry media'),
            ),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              onPressed: _opening ? null : _open,
              child: Text(
                message.buttonText.isEmpty ? 'Open' : message.buttonText,
              ),
            ),
          ),
          if (_linkError != null) Text(_linkError!),
          if (_viewError != null)
            Row(
              children: [
                Expanded(child: Text(_viewError!)),
                TextButton(
                  onPressed: () {
                    setState(() {
                      _viewError = null;
                      _viewAttempted = false;
                    });
                    _scheduleVisibility();
                  },
                  child: const Text('Retry'),
                ),
              ],
            ),
        ],
      ),
    );
  }
}

bool get _isForeground {
  final state = WidgetsBinding.instance.lifecycleState;
  return state == null || state == AppLifecycleState.resumed;
}

/// Painted bounds clipped by the real viewport/ancestor clips. In particular,
/// a mounted Offstage/IndexedStack child is not a visible service impression.
bool _visible(BuildContext context, GlobalKey key, {bool entirely = true}) {
  if (!_isForeground || ModalRoute.of(context)?.isCurrent == false) {
    return false;
  }
  final object = key.currentContext?.findRenderObject();
  if (object is! RenderBox ||
      !object.attached ||
      !object.hasSize ||
      object.size.isEmpty) {
    return false;
  }
  final view = View.of(context);
  final ratio = view.devicePixelRatio;
  var visible = Rect.fromLTWH(
    0,
    0,
    view.physicalSize.width / ratio,
    (view.physicalSize.height - view.viewInsets.bottom) / ratio,
  );
  final bounds = MatrixUtils.transformRect(
    object.getTransformTo(null),
    Offset.zero & object.size,
  );
  RenderObject child = object;
  var ancestor = child.parent;
  while (ancestor != null) {
    if (ancestor is RenderOffstage && ancestor.offstage) return false;
    if (ancestor is RenderOpacity && ancestor.opacity < .99) return false;
    if (ancestor is RenderAnimatedOpacity && ancestor.opacity.value < .99) {
      return false;
    }
    if (ancestor is RenderIndexedStack) {
      RenderBox? selected = ancestor.firstChild;
      if (ancestor.index == null) return false;
      for (var i = 0; i < ancestor.index! && selected != null; i++) {
        selected = ancestor.childAfter(selected);
      }
      if (!identical(child, selected)) return false;
    }
    final clip = ancestor.describeApproximatePaintClip(child);
    if (clip != null) {
      visible = visible.intersect(
        MatrixUtils.transformRect(ancestor.getTransformTo(null), clip),
      );
    }
    child = ancestor;
    ancestor = ancestor.parent;
  }
  final intersection = visible.intersect(bounds);
  if (intersection.isEmpty) return false;
  return !entirely ||
      (intersection.width + .5 >= bounds.width &&
          intersection.height + .5 >= bounds.height);
}
