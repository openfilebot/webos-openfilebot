import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import '../domain/media_kind.dart';

/// Keep the remote's spatial map unchanged, including the opening transition.
const roomPlaces = {
  MediaKind.video: Rect.fromLTWH(96, 54, 1056, 500),
  MediaKind.image: Rect.fromLTWH(1176, 54, 648, 500),
  MediaKind.audio: Rect.fromLTWH(96, 714, 696, 312),
  MediaKind.document: Rect.fromLTWH(816, 714, 600, 312),
  MediaKind.other: Rect.fromLTWH(1440, 714, 384, 312),
};

/// Five screen prints. These identify rooms, not individual files. No artwork
/// provider, thumbnails, image cache or animation controller.
class RoomPrint extends StatelessWidget {
  const RoomPrint({super.key, required this.kind});
  final MediaKind kind;
  static const corners = BorderRadius.all(Radius.circular(26));

  @override
  Widget build(BuildContext context) => ClipRRect(
    borderRadius: corners,
    child: CustomPaint(painter: _Print(kind)),
  );
}

class _Print extends CustomPainter {
  const _Print(this.kind);
  final MediaKind kind;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint();
    void paper(int ink) => canvas.drawRect(Offset.zero & size, paint..color = Color(ink));
    void box(int ink, double x, double y, double w, double h) =>
        canvas.drawRect(Rect.fromLTWH(x, y, w, h), paint..color = Color(ink));
    void disc(int ink, double x, double y, double r) =>
        canvas.drawCircle(Offset(x, y), r, paint..color = Color(ink));
    void cut(int ink, List<double> xy) {
      final path = Path()..moveTo(xy[0], xy[1]);
      for (var i = 2; i < xy.length; i += 2) {
        path.lineTo(xy[i], xy[i + 1]);
      }
      canvas.drawPath(path..close(), paint..color = Color(ink));
    }

    switch (kind) {
      case MediaKind.video:
        // A lighthouse in the last reel of daylight.
        paper(0xffdb6552);
        disc(0xffffcc80, 709, 152, 126);
        cut(0xffb64647, [0, 92, 132, 125, 214, 114, 398, 188, 472, 175, 660, 239, 0, 250]);
        cut(0xff893244, [0, 138, 98, 157, 212, 195, 344, 198, 458, 245, 0, 258]);
        box(0xffb54a4b, 0, 237, 1056, 263);
        for (var i = 0; i < 12; i++) {
          final w = 94.0 - i * 5;
          box(0xffffab6e, 709 - w + math.sin(i * 4) * 24, 240 + i * 9.0, w * 2, 5);
        }
        const dark = 0xff301e32;
        cut(0xff63273c, [0, 199, 106, 209, 208, 251, 296, 268, 392, 306, 0, 325]);
        cut(dark, [
          0,
          250,
          144,
          270,
          215,
          289,
          369,
          297,
          525,
          349,
          697,
          351,
          798,
          308,
          817,
          283,
          871,
          266,
          892,
          238,
          956,
          216,
          1056,
          224,
          1056,
          500,
          0,
          500,
        ]);
        cut(dark, [866, 263, 881, 136, 907, 136, 923, 263]);
        cut(0xffffd499, [874, 235, 883, 143, 891, 143, 888, 236]);
        box(dark, 874, 130, 40, 9);
        box(dark, 880, 108, 28, 23);
        box(0xffffde98, 884, 112, 16, 15);
        cut(dark, [874, 109, 894, 91, 914, 109]);
        box(dark, 893, 80, 2, 18);
        cut(0x66ffebb9, [884, 113, 467, 80, 467, 149, 884, 126]);
        for (final p in const [Offset(367, 85), Offset(322, 62), Offset(398, 56)]) {
          final x = p.dx, y = p.dy;
          cut(dark, [x - 16, y - 6, x, y, x + 14, y - 7, x, y + 5]);
        }
      case MediaKind.image:
        // A cool alpine print, with snow cut against the moon.
        paper(0xff73b8bd);
        disc(0xffffebbd, 212, 119, 75);
        cut(0xff478e9e, [0, 202, 100, 122, 194, 210, 316, 138, 402, 233, 0, 364]);
        cut(0xff2a6479, [0, 238, 208, 176, 279, 202, 447, 43, 648, 238, 648, 500, 0, 500]);
        cut(0xffe1eee4, [
          311,
          173,
          447,
          43,
          569,
          161,
          475,
          111,
          495,
          157,
          433,
          108,
          378,
          181,
          392,
          139,
        ]);
        cut(0xff17445a, [
          0,
          208,
          120,
          244,
          261,
          251,
          364,
          287,
          501,
          226,
          648,
          150,
          648,
          500,
          0,
          500,
        ]);
        const pine = 0xff112c3c;
        for (var i = 0; i < 35; i++) {
          final x = i * 20.0;
          final y = 248 + math.sin(i * 0.12) * 57;
          final h = 34.0 + (i * 37) % 83;
          for (var j = 0; j < 3; j++) {
            final a = 9.0 + j * 5;
            final b = y - h + j * h * .24;
            cut(pine, [x, b, x - a, b + h * .58, x + a, b + h * .58]);
          }
        }
        cut(pine, [0, 238, 154, 292, 282, 291, 420, 273, 568, 221, 648, 192, 648, 500, 0, 500]);
      case MediaKind.audio:
        paper(0xff223834);
        cut(0xff518578, [323, 0, 696, 0, 696, 312, 520, 312]);
        disc(0xff101c21, 588, 140, 216);
        final groove = Paint()
          ..color = const Color(0xff34484a)
          ..style = PaintingStyle.stroke
          ..strokeWidth = 3;
        for (var r = 102.0; r < 212; r += 12) {
          canvas.drawCircle(const Offset(588, 140), r, groove);
        }
        disc(0xffe99b62, 588, 140, 88);
        disc(0xfff7cd8e, 588, 140, 61);
        disc(0xff101c21, 588, 140, 10);
      case MediaKind.document:
        paper(0xff222e49);
        canvas.save();
        canvas.translate(338, 6);
        canvas.rotate(-.26);
        box(0xff526795, 0, 0, 177, 214);
        canvas.restore();
        canvas.save();
        canvas.translate(416, -22);
        canvas.rotate(.24);
        box(0xffb4c5ea, 0, 0, 174, 207);
        box(0xff364a70, 19, 36, 64, 15);
        for (var i = 0; i < 6; i++) {
          box(0xff687fa9, 19, 71.0 + i * 18, i == 5 ? 74 : 134, 6);
        }
        canvas.restore();
      case MediaKind.other:
        paper(0xff403034);
        canvas.save();
        canvas.translate(169, 29);
        canvas.rotate(-.15);
        cut(0xffb97445, [0, 0, 76, 0, 93, 19, 232, 19, 232, 151, 0, 151]);
        box(0xffffdda1, 12, 32, 207, 88);
        cut(0xffe7a14f, [0, 151, 24, 55, 259, 55, 232, 151]);
        canvas.restore();
    }
  }

  @override
  bool shouldRepaint(_Print oldDelegate) => oldDelegate.kind != kind;
}
