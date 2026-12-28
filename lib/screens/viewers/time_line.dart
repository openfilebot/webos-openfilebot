import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../core/format.dart';
import '../../remote/keys.dart';
import '../../ui/glyphs.dart';
import '../../ui/look.dart';
import '../../ui/selectable.dart';
import 'playback.dart';

const skip = Duration(seconds: 10);

/// Time passed, a line, and the whole length. Left and Right seek; a click goes there.
class TimeLine extends StatefulWidget {
  const TimeLine({super.key, required this.playback, this.focusNode, this.marks = const []});

  final Playback playback;
  final FocusNode? focusNode;

  /// Where tracks begin, as parts of the whole.
  final List<double> marks;

  @override
  State<TimeLine> createState() => _TimeLineState();
}

class _TimeLineState extends State<TimeLine> {
  final _pace = HoldPace();

  KeyEventResult _onKey(KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final direction = switch (RemoteKey.of(event)) {
      RemoteKey.left => -1,
      RemoteKey.right => 1,
      _ => 0,
    };
    if (direction == 0) return KeyEventResult.ignored;
    widget.playback.seekBy(skip * (direction * _pace.stepFor(event)));
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final playback = widget.playback;
    final figures = Lettering.small
        .copyWith(color: Palette.chalk, fontFeatures: Lettering.steady);
    return Row(
      children: [
        SizedBox(
            width: 150,
            child: Text(clock(playback.position, scale: playback.length), style: figures)),
        Expanded(
          child: LayoutBuilder(
            builder: (context, constraints) => Selectable(
              label: 'Time, ${clock(playback.position)} of ${clock(playback.length)}',
              focusNode: widget.focusNode,
              onKey: _onKey,
              onPressed: playback.toggle,
              builder: (context, light) => GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTapUp: (details) => playback.seekTo(
                    playback.length * (details.localPosition.dx / constraints.maxWidth)),
                child: CustomPaint(
                  size: Size(constraints.maxWidth, Space.target),
                  painter: _LinePainter(
                    playback.progress,
                    playback.buffered,
                    widget.marks,
                    light != Light.off,
                  ),
                ),
              ),
            ),
          ),
        ),
        SizedBox(
          width: 150,
          child: Text(clock(playback.length), textAlign: TextAlign.right, style: figures),
        ),
      ],
    );
  }
}

class _LinePainter extends CustomPainter {
  const _LinePainter(this.progress, this.buffered, this.marks, this.lit);

  final double progress;
  final double buffered;
  final List<double> marks;
  final bool lit;

  @override
  void paint(Canvas canvas, Size size) {
    final thick = lit ? 20.0 : 10.0;
    final line = Rect.fromLTWH(0, (size.height - thick) / 2, size.width, thick);
    final at = size.width * progress;
    final bufferedAt = size.width * buffered.clamp(progress, 1.0);
    canvas.drawRect(line, Paint()..color = Palette.chalk.withValues(alpha: 0.20));
    if (bufferedAt > at) {
      canvas.drawRect(
        Rect.fromLTWH(at, line.top, bufferedAt - at, thick),
        Paint()..color = Palette.chalk.withValues(alpha: 0.45),
      );
    }
    canvas.drawRect(Rect.fromLTWH(0, line.top, at, thick),
        Paint()..color = lit ? Palette.glow : Palette.chalk);
    for (final mark in marks) {
      if (mark <= 0 || mark >= 1) continue;
      canvas.drawRect(
          Rect.fromLTWH(size.width * mark - 2, line.top, 4, thick), Paint()..color = Palette.soot);
    }
    if (lit) {
      canvas.drawRect(
          Rect.fromCenter(center: Offset(at.clamp(8.0, size.width - 8), size.height / 2),
              width: 16, height: 56),
          Paint()..color = Palette.glow);
    }
  }

  @override
  bool shouldRepaint(_LinePainter old) =>
      progress != old.progress ||
      buffered != old.buffered ||
      lit != old.lit ||
      marks != old.marks;
}

/// The buttons shared by video and audio. Each has a matching key on the remote, and both do
/// exactly the same (LG rule L-23).
class PlaybackButtons extends StatelessWidget {
  const PlaybackButtons({
    super.key,
    required this.playback,
    required this.playNode,
    this.autofocus = false,
    this.onPrevious,
    this.onNext,
    this.nextLabel = 'Next track',
  });

  final Playback playback;
  final FocusNode playNode;
  final bool autofocus;
  final VoidCallback? onPrevious;
  final VoidCallback? onNext;
  final String nextLabel;

  @override
  Widget build(BuildContext context) {
    Widget button(String label, Glyph glyph, VoidCallback onPressed,
            {FocusNode? node, bool autofocus = false, double width = 108}) =>
        Padding(
          padding: const EdgeInsets.only(right: 1.5 * Space.unit),
          child: TvButton(
              label: label,
              glyph: glyph,
              showsLabel: false,
              width: width,
              focusNode: node,
              autofocus: autofocus,
              onPressed: onPressed),
        );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        button('Start again', Glyph.again, () => playback.seekTo(Duration.zero)),
        if (onPrevious case final onPrevious?)
          button('Previous track', Glyph.previous, onPrevious),
        button('Back 10 seconds', Glyph.back10, () => playback.seekBy(-skip)),
        button(playback.isPlaying ? 'Pause' : 'Play',
            playback.isPlaying ? Glyph.pause : Glyph.play, playback.toggle,
            node: playNode, autofocus: autofocus, width: 180),
        button('Forward 10 seconds', Glyph.forward10, () => playback.seekBy(skip)),
        if (onNext case final onNext?) button(nextLabel, Glyph.next, onNext),
        button('Stop', Glyph.stop, () => unawaited(leaveViewer(context))),
      ],
    );
  }
}

/// Leaves for good, even where Back would only hide the controls.
Future<void> leaveViewer(BuildContext context) async => Navigator.of(context).pop();
