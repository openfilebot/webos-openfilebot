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
    final figures = Lettering.small.copyWith(color: Palette.chalk, fontFeatures: Lettering.steady);
    return Row(
      children: [
        SizedBox(
          width: 150,
          child: Padding(
            padding: const EdgeInsets.only(top: 32, right: Space.unit),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerLeft,
              child: Text(clock(playback.position, scale: playback.length), style: figures),
            ),
          ),
        ),
        Expanded(
          child: SeekShortcuts(
            length: playback.length,
            onSeek: playback.seekTo,
            child: Selectable(
              label: 'Time, ${clock(playback.position)} of ${clock(playback.length)}',
              focusNode: widget.focusNode,
              onKey: _onKey,
              onPressed: playback.toggle,
              builder: (context, light) => SeekBar(
                length: playback.length,
                target: playback.seekTarget,
                showHint: light != Light.off,
                onSeek: playback.seekTo,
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
        SizedBox(
          width: 150,
          child: Padding(
            padding: const EdgeInsets.only(top: 32, left: Space.unit),
            child: FittedBox(
              fit: BoxFit.scaleDown,
              alignment: Alignment.centerRight,
              child: Text(clock(playback.length), style: figures),
            ),
          ),
        ),
      ],
    );
  }
}

/// Only the focused timeline owns these keys, not the whole viewer.
class SeekShortcuts extends StatelessWidget {
  const SeekShortcuts({super.key, required this.length, required this.onSeek, required this.child});

  final Duration length;
  final ValueChanged<Duration> onSeek;
  final Widget child;

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent || length <= Duration.zero) return KeyEventResult.ignored;
    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isControlPressed || keyboard.isAltPressed || keyboard.isMetaPressed) {
      return KeyEventResult.ignored;
    }
    final tenth = switch (event.logicalKey) {
      LogicalKeyboardKey.home => 0,
      LogicalKeyboardKey.end => 10,
      _ => digitOf(event),
    };
    if (tenth == null) return KeyEventResult.ignored;
    if (event is KeyDownEvent) {
      onSeek(Playback.destinationFor(length * (tenth / 10), length));
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) => Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: _onKey,
        child: child,
      );
}

/// Preview locally. Moving the Magic Remote must not request ranges from storage.
class SeekBar extends StatefulWidget {
  const SeekBar({
    super.key,
    required this.length,
    required this.target,
    required this.onSeek,
    required this.painter,
    this.showHint = false,
  });

  final Duration length;
  final Duration? target;
  final ValueChanged<Duration> onSeek;
  final CustomPainter painter;
  final bool showHint;

  @override
  State<SeekBar> createState() => _SeekBarState();
}

class _SeekBarState extends State<SeekBar> {
  Duration? _pointer;
  bool _dragging = false;

  void _preview(Duration? at) {
    if (_pointer != at) setState(() => _pointer = at);
  }

  void _finish(Duration? at) {
    _dragging = false;
    _preview(null);
    if (at != null && widget.length > Duration.zero) widget.onSeek(at);
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final width = constraints.maxWidth;
      if (width <= 0) return const SizedBox.shrink();
      Duration at(Offset point) => Playback.destinationFor(
        widget.length * (point.dx / width).clamp(0.0, 1.0),
        widget.length,
      );
      final preview = widget.length > Duration.zero ? widget.target ?? _pointer : null;
      final x = preview == null
          ? 0.0
          : width * preview.inMicroseconds / widget.length.inMicroseconds;
      final labelWidth = width.clamp(0.0, 160.0);
      return MouseRegion(
        onHover: (event) => _preview(at(event.localPosition)),
        onExit: (_) {
          if (!_dragging) _preview(null);
        },
        child: Listener(
          // Flutter can report drag end for a cancelled, already accepted drag.
          onPointerCancel: (_) => _finish(null),
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTapUp: (event) => _finish(at(event.localPosition)),
            onHorizontalDragStart: (event) {
              _dragging = true;
              _preview(at(event.localPosition));
            },
            onHorizontalDragUpdate: (event) => _preview(at(event.localPosition)),
            onHorizontalDragEnd: (_) {
              if (_dragging) _finish(_pointer);
            },
            onHorizontalDragCancel: () => _finish(null),
            child: SizedBox(
              height: Space.target,
              child: Stack(
                fit: StackFit.expand,
                children: [
                  CustomPaint(painter: widget.painter),
                  if (preview == null && widget.showHint && widget.length > Duration.zero)
                    Positioned(
                      top: 0,
                      left: 0,
                      right: 0,
                      height: 32,
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        child: Text('Left / Right: 10 seconds     0–9: jump to 0–90%',
                            style: Lettering.small.copyWith(color: Palette.chalk)),
                      ),
                    ),
                  if (preview != null) ...[
                    Positioned(
                      left: (x - labelWidth / 2).clamp(0.0, width - labelWidth),
                      top: 0,
                      width: labelWidth,
                      height: 36,
                      child: DecoratedBox(
                        decoration: BoxDecoration(
                          color: Palette.glow,
                          borderRadius: BorderRadius.circular(9),
                        ),
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: Text(
                            clock(preview, scale: widget.length),
                            style: Lettering.small.copyWith(
                              color: Palette.ink,
                              fontFeatures: Lettering.steady,
                            ),
                          ),
                        ),
                      ),
                    ),
                    Positioned(
                      left: x - 2,
                      top: 36,
                      bottom: 6,
                      width: 4,
                      child: const ColoredBox(color: Palette.glow),
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      );
    },
  );
}

class _LinePainter extends CustomPainter {
  const _LinePainter(this.progress, this.buffered, this.marks, this.lit);

  final double progress;
  final double buffered;
  final List<double> marks;
  final bool lit;

  @override
  void paint(Canvas canvas, Size size) {
    final thick = lit ? 16.0 : 10.0;
    final line = Rect.fromLTWH(0, 58 - thick / 2, size.width, thick);
    final at = size.width * progress;
    final bufferedAt = size.width * buffered.clamp(progress, 1.0);
    final rail = RRect.fromRectAndRadius(line, Radius.circular(thick / 2));
    canvas.save();
    canvas.clipRRect(rail);
    canvas.drawRect(line, Paint()..color = Palette.chalk.withValues(alpha: 0.28));
    if (bufferedAt > at) {
      canvas.drawRect(
        Rect.fromLTWH(at, line.top, bufferedAt - at, thick),
        Paint()..color = Palette.chalk.withValues(alpha: 0.45),
      );
    }
    canvas.drawRect(
      Rect.fromLTWH(0, line.top, at, thick),
      Paint()..color = lit ? Palette.glow : Palette.chalk,
    );
    for (final mark in marks) {
      if (mark <= 0 || mark >= 1) continue;
      canvas.drawRect(
        Rect.fromLTWH(size.width * mark - 2, line.top, 4, thick),
        Paint()..color = Palette.soot,
      );
    }
    canvas.restore();
    // A disc marks playback; the vertical pointer preview is only a destination.
    if (size.width >= 36) {
      final radius = lit ? 17.0 : 9.0;
      final centre = Offset(at.clamp(radius, size.width - radius), line.center.dy);
      canvas.drawCircle(centre, radius + 3, Paint()..color = Palette.soot);
      canvas.drawCircle(centre, radius, Paint()..color = lit ? Palette.glow : Palette.chalk);
    }
  }

  @override
  bool shouldRepaint(_LinePainter old) =>
      progress != old.progress || buffered != old.buffered || lit != old.lit || marks != old.marks;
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
    this.showLabels = false,
  });

  final Playback playback;
  final FocusNode playNode;
  final bool autofocus;
  final VoidCallback? onPrevious;
  final VoidCallback? onNext;
  final String nextLabel;
  final bool showLabels;

  @override
  Widget build(BuildContext context) {
    Widget button(
      String label,
      Glyph glyph,
      VoidCallback onPressed, {
      FocusNode? node,
      bool autofocus = false,
      double width = 108,
      double? labelledWidth,
      String? shortLabel,
    }) => Padding(
      // Chapters can arrive after autofocus. Keep focus with its action as
      // Previous and Next appear, including when Play changes to Pause.
      key: ValueKey(node == playNode ? Glyph.play : glyph),
      padding: const EdgeInsets.only(right: 1.5 * Space.unit),
      child: TvButton(
        label: showLabels ? shortLabel ?? label : label,
        semanticLabel: label,
        glyph: glyph,
        showsLabel: showLabels || node == playNode,
        width: showLabels ? labelledWidth ?? width : width,
        focusNode: node,
        autofocus: autofocus,
        onPressed: onPressed,
      ),
    );
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        button('Start again', Glyph.again,
            () => playback.seekTo(Duration.zero), labelledWidth: 260, shortLabel: 'Restart'),
        if (onPrevious case final onPrevious?) button('Previous track', Glyph.previous, onPrevious),
        button('Back 10 seconds', Glyph.back10,
            () => playback.seekBy(-skip), labelledWidth: 264, shortLabel: 'Back 10s'),
        button(
          playback.isPlaying ? 'Pause' : 'Play',
          playback.isPlaying ? Glyph.pause : Glyph.play,
          playback.toggle,
          node: playNode,
          autofocus: autofocus,
          width: 232,
        ),
        button('Forward 10 seconds', Glyph.forward10,
            () => playback.seekBy(skip), labelledWidth: 280, shortLabel: 'Ahead 10s'),
        if (onNext case final onNext?) button(nextLabel, Glyph.next, onNext, labelledWidth: 274),
        button('Stop', Glyph.stop, () => unawaited(leaveViewer(context)), labelledWidth: 190),
      ],
    );
  }
}

/// Leaves for good, even where Back would only hide the controls.
Future<void> leaveViewer(BuildContext context) async => Navigator.of(context).pop();
