import 'dart:math';

import 'package:flutter/widgets.dart';

import 'look.dart';

/// Something is happening: a light passes along a line. Never drawn in glow, which only marks the
/// selection.
class PassingLight extends StatefulWidget {
  const PassingLight({super.key, this.width = 480});

  final double width;

  @override
  State<PassingLight> createState() => _PassingLightState();
}

class _PassingLightState extends State<PassingLight> with SingleTickerProviderStateMixin {
  late final _controller =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 1500))..repeat();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Semantics(
        label: 'Working',
        liveRegion: true,
        child: CustomPaint(
          size: Size(widget.width, 6),
          painter: _PassingPainter(_controller, still: MediaQuery.disableAnimationsOf(context)),
        ),
      );
}

class _PassingPainter extends CustomPainter {
  _PassingPainter(this.progress, {required this.still}) : super(repaint: progress);

  final Animation<double> progress;
  final bool still;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = Palette.chalk.withValues(alpha: 0.18));
    final wave = 0.5 - 0.5 * cos(progress.value * 2 * pi);
    if (still) {
      canvas.drawRect(Offset.zero & size,
          Paint()..color = Palette.chalk.withValues(alpha: 0.2 + 0.5 * wave));
      return;
    }
    final length = size.width * 0.28;
    canvas.drawRect(
        Rect.fromLTWH(wave * (size.width - length), 0, length, size.height),
        Paint()..color = Palette.chalk);
  }

  @override
  bool shouldRepaint(_PassingPainter old) => still != old.still;
}

/// Where one is in a long list.
class PositionBar extends StatelessWidget {
  const PositionBar({
    super.key,
    required this.first,
    required this.shown,
    required this.total,
    this.axis = Axis.vertical,
  });

  final double first;
  final double shown;
  final double total;
  final Axis axis;

  @override
  Widget build(BuildContext context) {
    if (total <= shown || total <= 0) return const SizedBox.shrink();
    return ExcludeSemantics(
      child: CustomPaint(
        size: axis == Axis.vertical ? const Size(8, double.infinity) : const Size(double.infinity, 8),
        painter: _PositionPainter(first / total, shown / total, axis),
      ),
    );
  }
}

class _PositionPainter extends CustomPainter {
  const _PositionPainter(this.start, this.part, this.axis);

  final double start;
  final double part;
  final Axis axis;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = Palette.chalk.withValues(alpha: 0.16));
    final whole = axis == Axis.vertical ? size.height : size.width;
    // Long enough to see from the sofa, however long the list.
    final length = max(48.0, whole * part.clamp(0, 1));
    final at = (whole * start).clamp(0.0, max(0.0, whole - length)).toDouble();
    canvas.drawRect(
        axis == Axis.vertical
            ? Rect.fromLTWH(0, at, size.width, length)
            : Rect.fromLTWH(at, 0, length, size.height),
        Paint()..color = Palette.dust);
  }

  @override
  bool shouldRepaint(_PositionPainter old) =>
      start != old.start || part != old.part || axis != old.axis;
}
