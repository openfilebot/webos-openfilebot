import 'package:flutter/widgets.dart';
import 'package:qr/qr.dart';

import 'look.dart';

/// A QR code on chalk, with the four-module margin that scanners expect. The only file that uses
/// the `qr` package.
class QrPicture extends StatefulWidget {
  const QrPicture({super.key, required this.data, this.size = 640});

  final String data;
  final double size;

  @override
  State<QrPicture> createState() => _QrPictureState();
}

class _QrPictureState extends State<QrPicture> {
  // Kept, because the screen around it is redrawn every second.
  late QrImage _code = _encode();

  QrImage _encode() => QrImage(
      QrCode.fromData(data: widget.data, errorCorrectLevel: QrErrorCorrectLevel.M));

  @override
  void didUpdateWidget(QrPicture oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.data != widget.data) _code = _encode();
  }

  @override
  Widget build(BuildContext context) => Semantics(
        image: true,
        label: 'Code to scan with your phone',
        child: CustomPaint(
          size: Size.square(widget.size),
          painter: _QrPainter(_code),
        ),
      );
}

class _QrPainter extends CustomPainter {
  const _QrPainter(this.code);

  final QrImage code;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = Palette.chalk);
    final count = code.moduleCount;
    // Whole pixels only: fractions would leave hairlines between modules.
    final module = (size.width / (count + 8)).floorToDouble();
    final start = ((size.width - module * count) / 2).floorToDouble();
    final dark = Paint()
      ..color = Palette.ink
      ..isAntiAlias = false;
    for (var row = 0; row < count; row++) {
      for (var column = 0; column < count; column++) {
        if (code.isDark(row, column)) {
          canvas.drawRect(
              Rect.fromLTWH(start + column * module, start + row * module, module, module), dark);
        }
      }
    }
  }

  @override
  bool shouldRepaint(_QrPainter old) => code != old.code;
}
