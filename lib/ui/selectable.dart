import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../remote/keys.dart';
import 'glyphs.dart';
import 'look.dart';

/// How much light something has.
enum Light { off, lit, pressed }

/// Anything that can be chosen and pressed on its own: buttons, rooms, letters.
///
/// Arrows and pointer both bring the light, and OK, or a click, presses. Lists of items use
/// `CursorPane` instead.
class Selectable extends StatefulWidget {
  const Selectable({
    super.key,
    required this.label,
    required this.onPressed,
    required this.builder,
    this.focusNode,
    this.autofocus = false,
    this.onLit,
    this.onKey,
    this.isOn,
  });

  /// What a screen reader says.
  final String label;

  /// Null makes it plain text that cannot be chosen.
  final VoidCallback? onPressed;
  final Widget Function(BuildContext context, Light light) builder;
  final FocusNode? focusNode;
  final bool autofocus;
  final VoidCallback? onLit;

  /// Sees keys first. Used by the time line, where Left and Right mean something else.
  final KeyEventResult Function(KeyEvent event)? onKey;

  /// For switches.
  final bool? isOn;

  @override
  State<Selectable> createState() => _SelectableState();
}

class _SelectableState extends State<Selectable> {
  FocusNode? _ownNode;
  Timer? _release;
  bool _lit = false;
  bool _pressed = false;

  FocusNode get _node => widget.focusNode ?? (_ownNode ??= FocusNode(debugLabel: widget.label));

  @override
  void dispose() {
    _release?.cancel();
    _ownNode?.dispose();
    super.dispose();
  }

  void _press() {
    final onPressed = widget.onPressed;
    if (onPressed == null) return;
    _release?.cancel();
    setState(() => _pressed = true);
    _release = Timer(Motion.press, () => setState(() => _pressed = false));
    onPressed();
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    final first = widget.onKey?.call(event) ?? KeyEventResult.ignored;
    if (first != KeyEventResult.ignored) return first;
    if (RemoteKey.of(event) != RemoteKey.ok) return KeyEventResult.ignored;
    if (event is KeyDownEvent) _press();
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final enabled = widget.onPressed != null;
    return Semantics(
      container: true,
      button: enabled,
      label: widget.label,
      toggled: widget.isOn,
      onTap: enabled ? _press : null,
      child: Focus(
        focusNode: _node,
        autofocus: widget.autofocus && enabled,
        canRequestFocus: enabled,
        onFocusChange: (focused) {
          setState(() => _lit = focused);
          if (focused) widget.onLit?.call();
        },
        onKeyEvent: _onKey,
        child: MouseRegion(
          // Only when the pointer really moves: a screen that opens under a resting pointer keeps
          // its own first choice.
          onHover: enabled && !_lit ? (_) => _node.requestFocus() : null,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            excludeFromSemantics: true,
            onTap: enabled ? _press : null,
            child: ExcludeSemantics(
              child: widget.builder(
                  context,
                  _pressed
                      ? Light.pressed
                      : _lit
                          ? Light.lit
                          : Light.off),
            ),
          ),
        ),
      ),
    );
  }
}

/// A small thing, so it is filled with light when chosen.
class TvButton extends StatelessWidget {
  const TvButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.glyph,
    this.showsLabel = true,
    this.semanticLabel,
    this.quiet = false,
    this.focusNode,
    this.autofocus = false,
    this.isOn,
    this.width,
  });

  final String label;
  final VoidCallback? onPressed;
  final Glyph? glyph;

  /// False for a button whose symbol is enough. The label is still read aloud.
  final bool showsLabel;
  /// Full spoken action when the visible label uses an abbreviation.
  final String? semanticLabel;
  /// For the home toolbar: keep the full target, reveal the fill on focus.
  final bool quiet;
  final FocusNode? focusNode;
  final bool autofocus;

  /// For a switch: whether it is on. Shown as a dot, never as light.
  final bool? isOn;
  final double? width;

  @override
  Widget build(BuildContext context) => Selectable(
        label: semanticLabel ?? label,
        onPressed: onPressed,
        focusNode: focusNode,
        autofocus: autofocus,
        isOn: isOn,
        builder: (context, light) {
          final lit = light != Light.off;
          final color = onPressed == null
              ? Palette.dust
              : lit
                  ? Palette.ink
                  : Palette.chalk;
          return AnimatedContainer(
            duration: Motion.of(context, Motion.selection),
            width: width,
            height: Space.target,
            constraints: const BoxConstraints(minWidth: Space.target),
            padding: EdgeInsets.symmetric(horizontal: showsLabel ? 30 : 20),
            decoration: BoxDecoration(
              borderRadius: quiet ? BorderRadius.circular(42) : Space.controlCorners,
              color: switch (light) {
                Light.off => quiet ? Palette.glow.withValues(alpha: 0) : Palette.panel,
                Light.lit => Palette.glow,
                Light.pressed => Palette.glowPressed,
              },
              border: Border.all(
                width: 2,
                color: lit ? Palette.glow : Palette.dust.withValues(alpha: quiet ? 0 : 0.24),
              ),
            ),
            child: Row(
              mainAxisSize: width == null ? MainAxisSize.min : MainAxisSize.max,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                if (glyph case final glyph?) GlyphIcon(glyph, color: color, size: 34),
                if (glyph != null && showsLabel) const SizedBox(width: 18),
                if (showsLabel)
                  Flexible(
                    child: Text(label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Lettering.small.copyWith(color: color, fontWeight: FontWeight.w700)),
                  ),
                if (isOn case final isOn?) ...[
                  const SizedBox(width: 20),
                  _Dot(isOn: isOn, color: color),
                ],
              ],
            ),
          );
        },
      );
}

class _Dot extends StatelessWidget {
  const _Dot({required this.isOn, required this.color});

  final bool isOn;
  final Color color;

  @override
  Widget build(BuildContext context) => Container(
        width: 20,
        height: 20,
        decoration: BoxDecoration(
          color: isOn ? color : null,
          border: Border.all(color: color, width: 3),
        ),
      );
}

/// Does exactly what the remote's Back key does (LG rule L-21).
class BackButtonLine extends StatelessWidget {
  const BackButtonLine({super.key, this.autofocus = false});

  final bool autofocus;

  @override
  Widget build(BuildContext context) => TvButton(
        label: 'Back',
        glyph: Glyph.back,
        autofocus: autofocus,
        onPressed: () => unawaited(Navigator.of(context).maybePop()),
      );
}
