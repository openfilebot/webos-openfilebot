import 'package:flutter/widgets.dart';

import '../domain/media_kind.dart';

/// The app's colour palette.
abstract final class Palette {
  static const soot = Color(0xFF101318);
  static const panel = Color(0xFF242B35);
  static const chalk = Color(0xFFFAF9F5);
  static const dust = Color(0xFFC4CED9);

  /// "You are here", and nothing else. Never for branding, status or decoration.
  static const glow = Color(0xFFDDF56B);
  static const glowPressed = Color(0xFFC3DA58);
  static const ink = soot;
  static const inkSoft = Color(0xFF4D4440);

  // Foreground inks from the five room prints, with deeper tones for recesses.
  static const wine = (full: Color(0xFF301E32), night: Color(0xFF201521));
  static const moss = (full: Color(0xFF223834), night: Color(0xFF132622));
  static const stone = (full: Color(0xFF112C3C), night: Color(0xFF0B1D27));
  static const teal = (full: Color(0xFF222E49), night: Color(0xFF141C2D));
  static const clay = (full: Color(0xFF403034), night: Color(0xFF291F21));
}

typedef WallPaint = ({Color full, Color night});

WallPaint paintOf(MediaKind kind) => switch (kind) {
      MediaKind.video => Palette.wine,
      MediaKind.audio => Palette.moss,
      MediaKind.image => Palette.stone,
      MediaKind.document => Palette.teal,
      MediaKind.other => Palette.clay,
    };

/// Distances on the 1920×1080 canvas.
abstract final class Space {
  static const controlCorners = BorderRadius.all(Radius.circular(18));
  static const side = 96.0;
  static const edge = 54.0;
  static const unit = 12.0;
  static const width = 1920.0 - 2 * side;
  static const height = 1080.0 - 2 * edge;

  /// Height of buttons and rows. LG asks for at least 75.
  static const target = 84.0;
}

/// Five sizes, two weights, and the TV's own typeface.
abstract final class Lettering {
  static const small = TextStyle(fontSize: 28, height: 1.3, color: Palette.dust);
  static const body = TextStyle(fontSize: 36, height: 1.4, color: Palette.chalk);
  static const heading =
      TextStyle(fontSize: 48, height: 1.2, letterSpacing: -0.8, color: Palette.chalk, fontWeight: FontWeight.w700);
  static const title =
      TextStyle(fontSize: 72, height: 1.12, letterSpacing: -1.4, color: Palette.chalk, fontWeight: FontWeight.w700);
  static const display =
      TextStyle(fontSize: 104, height: 1.05, color: Palette.chalk, fontWeight: FontWeight.w700);

  /// Figures that change while being read keep their width.
  static const steady = [FontFeature.tabularFigures()];
}

abstract final class Motion {
  static const selection = Duration(milliseconds: 140);
  static const enter = Duration(milliseconds: 360);
  static const leave = Duration(milliseconds: 280);
  static const press = Duration(milliseconds: 120);

  /// Zero when the TV asks for less motion.
  static Duration of(BuildContext context, Duration normal) =>
      MediaQuery.disableAnimationsOf(context) ? Duration.zero : normal;
}

/// A fixed 1920×1080 canvas, scaled to whatever resolution the TV reports. Sizes chosen for three
/// metres stay right, and text cannot be scaled into being cut off.
class Stage extends StatelessWidget {
  const Stage({super.key, required this.child});

  static const size = Size(1920, 1080);
  final Widget child;

  @override
  Widget build(BuildContext context) => ColoredBox(
        color: Palette.soot,
        child: SizedBox.expand(
          child: FittedBox(
            child: SizedBox.fromSize(
              size: size,
              child: MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  size: size,
                  padding: EdgeInsets.zero,
                  viewPadding: EdgeInsets.zero,
                  viewInsets: EdgeInsets.zero,
                  textScaler: TextScaler.noScaling,
                ),
                child: child,
              ),
            ),
          ),
        ),
      );
}

/// Keeps text and controls inside the part every TV shows.
class SafeFrame extends StatelessWidget {
  const SafeFrame({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(horizontal: Space.side, vertical: Space.edge),
        child: child,
      );
}

/// Enters a room: it grows from its place on the plan until it is the screen, and shrinks back.
class GrowRoute<T> extends PageRouteBuilder<T> {
  GrowRoute({required Rect from, required WidgetBuilder builder})
      : super(
          transitionDuration: Motion.enter,
          reverseTransitionDuration: Motion.leave,
          pageBuilder: (context, _, _) => builder(context),
          transitionsBuilder: (context, animation, _, child) {
            if (MediaQuery.disableAnimationsOf(context)) return child;
            return AnimatedBuilder(
              animation: animation,
              builder: (context, child) => ClipRect(
                clipper: _Opening(Rect.lerp(from, Offset.zero & Stage.size,
                    Curves.easeOutCubic.transform(animation.value))!),
                child: child,
              ),
              child: child,
            );
          },
        );
}

class _Opening extends CustomClipper<Rect> {
  const _Opening(this.rect);

  final Rect rect;

  @override
  Rect getClip(Size size) => rect;

  @override
  bool shouldReclip(_Opening oldClipper) => rect != oldClipper.rect;
}

/// Every other change of screen: a short fade.
class FadeRoute<T> extends PageRouteBuilder<T> {
  FadeRoute({required WidgetBuilder builder})
      : super(
          transitionDuration: Motion.selection,
          reverseTransitionDuration: Motion.selection,
          pageBuilder: (context, _, _) => builder(context),
          transitionsBuilder: (context, animation, _, child) =>
              MediaQuery.disableAnimationsOf(context)
                  ? child
                  : FadeTransition(opacity: animation, child: child),
        );
}
