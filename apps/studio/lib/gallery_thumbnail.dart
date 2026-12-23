import 'dart:io';
import 'dart:typed_data';
import 'package:material_ui/material_ui.dart';

/// Paint the card metadata before doing any image work. The parent keys each
/// request by its media identity, so scrolling or refresh cannot reuse a result
/// from a different recording.
class GalleryThumbnail extends StatefulWidget {
  const GalleryThumbnail({
    super.key,
    required this.fallback,
    this.preview,
    this.load,
  });

  final Widget fallback;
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
