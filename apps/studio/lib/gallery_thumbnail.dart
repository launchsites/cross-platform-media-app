import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:material_ui/material_ui.dart';

/// Synchronous memory lookup only. A tile must never start a media download.
typedef GalleryFrames = List<Uint8List> Function();

/// Paint the card metadata before doing any image work. The parent keys each
/// request by its media identity, so scrolling or refresh cannot reuse a result
/// from a different recording.
class GalleryThumbnail extends StatefulWidget {
  const GalleryThumbnail({
    super.key,
    required this.fallback,
    this.motionFrames,
    this.preview,
    this.load,
  });

  final Widget fallback;
  final GalleryFrames? motionFrames;
  final Uint8List? Function()? preview;
  final Future<String?> Function()? load;

  @override
  State<GalleryThumbnail> createState() => _GalleryThumbnailState();
}

class _GalleryThumbnailState extends State<GalleryThumbnail> {
  Uint8List? _preview;
  String? _path;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      if (!mounted) return;
      final bytes = widget.preview?.call();
      if (bytes != null) setState(() => _preview = bytes);
      try {
        final path = await widget.load?.call();
        if (mounted && path != null) setState(() => _path = path);
      } on FileSystemException {
        // A local copy may disappear during cleanup. Keep its remote preview.
      }
    });
  }

  Widget _placeholder() {
    final bytes = _preview;
    if (bytes == null) return widget.fallback;
    return Image.memory(
      bytes,
      fit: BoxFit.cover,
      excludeFromSemantics: true,
      errorBuilder: (_, _, _) => widget.fallback,
    );
  }

  @override
  Widget build(BuildContext context) {
    final frames = widget.motionFrames;
    if (frames != null &&
        !MediaQuery.disableAnimationsOf(context) &&
        TickerMode.valuesOf(context).enabled &&
        ModalRoute.isCurrentOf(context) != false &&
        frames().length >= 2) {
      return _MotionCover(frames: frames, still: _still());
    }
    return _still();
  }

  Widget _still() {
    final path = _path;
    if (path == null) return _placeholder();
    return Image.file(
      File(path),
      fit: BoxFit.cover,
      excludeFromSemantics: true,
      frameBuilder: (_, image, frame, sync) =>
          sync || frame != null ? image : _placeholder(),
      errorBuilder: (_, _, _) => _placeholder(),
    );
  }
}

class _MotionCover extends StatefulWidget {
  const _MotionCover({required this.frames, required this.still});

  final GalleryFrames frames;
  final Widget still;

  @override
  State<_MotionCover> createState() => _MotionCoverState();
}

class _MotionCoverState extends State<_MotionCover> {
  late final Timer _timer;
  ScrollableState? _scrollable;
  Uint8List? _frame;
  int _index = 0;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), _advance);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _scrollable = Scrollable.maybeOf(context);
  }

  void _advance(Timer timer) {
    if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
      return;
    }
    // Slivers keep extra rows mounted just outside the viewport.
    final scrollable = _scrollable;
    if (scrollable != null) {
      if (scrollable.position.isScrollingNotifier.value) return;
      final viewport = scrollable.context.findRenderObject();
      final tile = context.findRenderObject();
      if (viewport is! RenderBox ||
          tile is! RenderBox ||
          !viewport.hasSize ||
          !tile.hasSize ||
          !viewport.paintBounds.overlaps(
            tile.localToGlobal(Offset.zero, ancestor: viewport) & tile.size,
          )) {
        return;
      }
    }
    final frames = widget.frames();
    if (frames.length < 2) {
      timer.cancel();
      if (_frame != null) setState(() => _frame = null);
      return;
    }
    final next = frames[_index++ % frames.length];
    setState(() => _frame = next);
  }

  @override
  void dispose() {
    _timer.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final frame = _frame;
    if (frame == null) return widget.still;
    return Image.memory(
      frame,
      fit: BoxFit.cover,
      gaplessPlayback: true,
      excludeFromSemantics: true,
      frameBuilder: (_, image, index, sync) =>
          sync || index != null ? image : widget.still,
      errorBuilder: (_, _, _) => widget.still,
    );
  }
}
