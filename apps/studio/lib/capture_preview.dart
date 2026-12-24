import 'dart:io';
import 'package:material_ui/material_ui.dart';
import 'package:studio_platform_bridge/studio_platform_bridge.dart';
import 'workspace_controller.dart';
import 'windows_source_picker.dart';

/// A display surface only. Capture and source selection stay in the engine.
class CapturePreview extends StatelessWidget {
  const CapturePreview({super.key, required this.model});
  final WorkspaceController model;
  @override
  Widget build(BuildContext context) {
    if (Platform.isIOS && model.recorder?.source != null) {
      return const UiKitView(viewType: appleCapturePreviewViewType);
    }
    final bytes = model.previewBytes;
    if (bytes != null) {
      return Center(
        child: Image.memory(
          bytes,
          fit: BoxFit.contain,
          gaplessPlayback: true,
          filterQuality: FilterQuality.low,
          errorBuilder: (context, error, stack) => const Padding(
            padding: EdgeInsets.all(24),
            child: Text(
              'Preview unavailable. Check your selected source.',
              textAlign: TextAlign.center,
              style: TextStyle(color: Colors.white70),
            ),
          ),
        ),
      );
    }
    return DecoratedBox(
      decoration: const BoxDecoration(
        gradient: RadialGradient(
          center: Alignment(0, -.3),
          radius: .95,
          colors: [Color(0xff293f60), Color(0xff101725)],
        ),
      ),
      child: Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                model.recorder?.source == null
                    ? Icons.videocam_off_outlined
                    : Icons.videocam_outlined,
                size: 56,
                color: const Color(0xffacd7ff),
              ),
              const SizedBox(height: 16),
              Text(
                switch (model.recorder?.source) {
                  null => 'Choose what you want to record',
                  final source =>
                    Platform.isWindows
                        ? windowsSourceLabel(source)
                        : source.name,
                },
                textAlign: TextAlign.center,
                style: const TextStyle(color: Colors.white, fontSize: 18),
              ),
              const SizedBox(height: 8),
              const Text(
                'Only your selected source will be captured',
                textAlign: TextAlign.center,
                style: TextStyle(color: Colors.white60, fontSize: 13),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
