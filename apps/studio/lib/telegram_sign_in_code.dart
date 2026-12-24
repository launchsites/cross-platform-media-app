import 'package:material_ui/material_ui.dart';
import 'package:qr/qr.dart';

/// Renders a TDLib confirmation link locally without exposing it as text.
class TelegramSignInCode extends StatelessWidget {
  const TelegramSignInCode({super.key, required this.link});

  final String link;

  @override
  Widget build(BuildContext context) {
    final image = QrImage(
      QrCode(
        payload: QrPayload.fromString(link),
        errorCorrectLevel: QrErrorCorrectLevel.medium,
      ),
    );
    return Semantics(
      container: true,
      image: true,
      label: 'Telegram sign-in QR code',
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 240),
        child: AspectRatio(
          aspectRatio: 1,
          child: CustomPaint(
            painter: _QrPainter(image, MediaQuery.devicePixelRatioOf(context)),
          ),
        ),
      ),
    );
  }
}

class _QrPainter extends CustomPainter {
  const _QrPainter(this.image, this.devicePixelRatio);

  final QrImage image;
  final double devicePixelRatio;

  @override
  void paint(Canvas canvas, Size size) {
    const quietZone = 4;
    final gridWidth = image.moduleCount + quietZone * 2;
    final modulePixels = size.shortestSide * devicePixelRatio ~/ gridWidth;
    final module = modulePixels / devicePixelRatio;
    final gridPixels = gridWidth * modulePixels;
    final left =
        ((size.width * devicePixelRatio - gridPixels) / 2).floor() /
            devicePixelRatio +
        quietZone * module;
    final top =
        ((size.height * devicePixelRatio - gridPixels) / 2).floor() /
            devicePixelRatio +
        quietZone * module;
    final paint = Paint()
      ..isAntiAlias = false
      ..color = Colors.white;
    canvas.drawRect(Offset.zero & size, paint);
    paint.color = Colors.black;
    for (var row = 0; row < image.moduleCount; row++) {
      for (var column = 0; column < image.moduleCount; column++) {
        if (image.isDark(row, column)) {
          canvas.drawRect(
            Rect.fromLTWH(
              left + column * module,
              top + row * module,
              module,
              module,
            ),
            paint,
          );
        }
      }
    }
  }

  @override
  bool shouldRepaint(covariant _QrPainter oldDelegate) =>
      oldDelegate.image != image ||
      oldDelegate.devicePixelRatio != devicePixelRatio;
}
