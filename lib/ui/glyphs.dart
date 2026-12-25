import 'dart:math';

import 'package:flutter/widgets.dart';

import '../domain/media_kind.dart';

/// Symbols drawn from straight lines and simple curves, like the plan itself.
enum Glyph {
  back,
  play,
  pause,
  stop,
  back10,
  forward10,
  again,
  previous,
  next,
  search,
  person,
  settings,
  refresh,
  zoom,
  erase,
  space,
}

class GlyphIcon extends StatelessWidget {
  const GlyphIcon(this.glyph, {super.key, required this.color, this.size = 40});

  final Glyph glyph;
  final Color color;
  final double size;

  @override
  Widget build(BuildContext context) =>
      CustomPaint(size: Size.square(size), painter: _GlyphPainter(glyph, color));
}

class _GlyphPainter extends CustomPainter {
  const _GlyphPainter(this.glyph, this.color);

  final Glyph glyph;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / 40);
    final fill = Paint()..color = color;
    final line = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 4
      ..strokeJoin = StrokeJoin.miter;
    Path shape(List<double> points, {bool close = true}) {
      final path = Path()..moveTo(points[0], points[1]);
      for (var i = 2; i < points.length; i += 2) {
        path.lineTo(points[i], points[i + 1]);
      }
      return close ? (path..close()) : path;
    }

    void arc(double from, double sweep) => canvas.drawArc(
        const Rect.fromLTWH(7, 7, 26, 26), from * pi, sweep * pi, false, line);

    switch (glyph) {
      case Glyph.back:
        canvas.drawPath(shape([25, 7, 12, 20, 25, 33], close: false), line);
      case Glyph.play:
        canvas.drawPath(shape([10, 6, 33, 20, 10, 34]), fill);
      case Glyph.pause:
        canvas
          ..drawRect(const Rect.fromLTWH(9, 7, 8, 26), fill)
          ..drawRect(const Rect.fromLTWH(23, 7, 8, 26), fill);
      case Glyph.stop:
        canvas.drawRect(const Rect.fromLTWH(8, 8, 24, 24), fill);
      case Glyph.back10:
        canvas
          ..drawPath(shape([20, 7, 4, 20, 20, 33]), fill)
          ..drawPath(shape([36, 7, 20, 20, 36, 33]), fill);
      case Glyph.forward10:
        canvas
          ..drawPath(shape([4, 7, 20, 20, 4, 33]), fill)
          ..drawPath(shape([20, 7, 36, 20, 20, 33]), fill);
      case Glyph.previous:
        canvas
          ..drawRect(const Rect.fromLTWH(6, 7, 5, 26), fill)
          ..drawPath(shape([34, 7, 13, 20, 34, 33]), fill);
      case Glyph.next:
        canvas
          ..drawPath(shape([6, 7, 27, 20, 6, 33]), fill)
          ..drawRect(const Rect.fromLTWH(29, 7, 5, 26), fill);
      case Glyph.again:
        arc(-0.35, 1.7);
        canvas.drawPath(shape([22, 1, 22, 15, 11, 8]), fill);
      case Glyph.refresh:
        arc(-0.4, 0.8);
        arc(0.6, 0.8);
        canvas
          ..drawPath(shape([24, 28, 36, 28, 29, 37]), fill)
          ..drawPath(shape([4, 12, 16, 12, 11, 3]), fill);
      case Glyph.search:
        canvas
          ..drawRect(const Rect.fromLTWH(6, 6, 20, 20), line)
          ..drawLine(const Offset(27, 27), const Offset(36, 36), line);
      case Glyph.person:
        canvas
          ..drawRect(const Rect.fromLTWH(13, 5, 14, 13), fill)
          ..drawPath(shape([5, 35, 5, 28, 12, 22, 28, 22, 35, 28, 35, 35]), fill);
      case Glyph.settings:
        for (final (y, x) in const [(10.0, 26.0), (20.0, 14.0), (30.0, 23.0)]) {
          canvas
            ..drawLine(Offset(4, y), Offset(36, y), line..strokeWidth = 3)
            ..drawRect(Rect.fromCenter(center: Offset(x, y), width: 7, height: 9), fill);
        }
      case Glyph.zoom:
        canvas
          ..drawPath(shape([5, 14, 5, 5, 14, 5], close: false), line)
          ..drawPath(shape([26, 5, 35, 5, 35, 14], close: false), line)
          ..drawPath(shape([35, 26, 35, 35, 26, 35], close: false), line)
          ..drawPath(shape([14, 35, 5, 35, 5, 26], close: false), line);
      case Glyph.erase:
        canvas
          ..drawPath(shape([3, 20, 13, 8, 37, 8, 37, 32, 13, 32]), line)
          ..drawLine(const Offset(18, 15), const Offset(29, 26), line)
          ..drawLine(const Offset(29, 15), const Offset(18, 26), line);
      case Glyph.space:
        canvas.drawPath(shape([5, 18, 5, 28, 35, 28, 35, 18], close: false), line);
    }
  }

  @override
  bool shouldRepaint(_GlyphPainter old) => glyph != old.glyph || color != old.color;
}

/// The furniture of a room on the plan: one piece for every item, solid when it opens for you.
class Furniture extends StatelessWidget {
  const Furniture({super.key, required this.kind, required this.opens, required this.color});

  final MediaKind kind;

  /// One entry per item, in the room's own order.
  final List<bool> opens;
  final Color color;

  @override
  Widget build(BuildContext context) => CustomPaint(
        size: Size.infinite,
        painter: _FurniturePainter(kind, opens, color),
      );
}

class _FurniturePainter extends CustomPainter {
  const _FurniturePainter(this.kind, this.opens, this.color);

  final MediaKind kind;
  final List<bool> opens;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final (piece, gap) = switch (kind) {
      MediaKind.video => (const Size(34, 34), 14.0), // Seats
      MediaKind.audio => (const Size(14, 72), 8.0), // Spines
      MediaKind.image => (const Size(54, 40), 14.0), // Frames
      MediaKind.document => (const Size(32, 42), 12.0), // Sheets
      MediaKind.other => (const Size(34, 34), 12.0), // Boxes
    };
    final across = ((size.width + gap) / (piece.width + gap)).floor();
    final down = ((size.height + gap) / (piece.height + gap)).floor();
    if (across < 1 || down < 1) return;
    final solid = Paint()..color = color;
    final outline = Paint()
      ..color = color.withValues(alpha: 0.5)
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2;
    final shown = min(opens.length, across * down);
    for (var i = 0; i < shown; i++) {
      final at = Offset(
          (i % across) * (piece.width + gap), (i ~/ across) * (piece.height + gap));
      _piece(canvas, at & piece, opens[i] ? solid : outline, opens[i]);
    }
  }

  void _piece(Canvas canvas, Rect box, Paint paint, bool solid) {
    final area = solid ? box : box.deflate(1);
    switch (kind) {
      case MediaKind.video: // A back and a seat, seen from the front.
        canvas
          ..drawRect(Rect.fromLTRB(area.left + 5, area.top, area.right - 5, area.top + 18), paint)
          ..drawRect(Rect.fromLTRB(area.left, area.top + 22, area.right, area.bottom), paint);
      case MediaKind.document: // A sheet with one corner folded.
        canvas.drawPath(
            Path()
              ..moveTo(area.left, area.top)
              ..lineTo(area.right - 10, area.top)
              ..lineTo(area.right, area.top + 10)
              ..lineTo(area.right, area.bottom)
              ..lineTo(area.left, area.bottom)
              ..close(),
            paint);
      case MediaKind.audio || MediaKind.image || MediaKind.other:
        canvas.drawRect(area, paint);
    }
  }

  @override
  bool shouldRepaint(_FurniturePainter old) =>
      kind != old.kind || color != old.color || !identical(opens, old.opens);
}
