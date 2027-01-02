import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../app/services.dart';
import '../core/format.dart';
import '../remote/keys.dart';
import '../state/settings.dart';
import '../ui/look.dart';
import '../ui/selectable.dart';

/// Four digits, on the pad or on the remote's number keys.
class PinScreen extends StatefulWidget {
  /// Asks for the PIN. Back leaves the app, because there is nothing to go back to.
  const PinScreen.unlock({super.key})
      : isChoosing = false,
        isConfirming = false;

  /// Asks for the PIN before showing or doing something sensitive. Back cancels and returns false.
  const PinScreen.confirm({super.key})
      : isChoosing = false,
        isConfirming = true;

  /// Asks for a new PIN twice, and returns it.
  const PinScreen.choose({super.key})
      : isChoosing = true,
        isConfirming = false;

  final bool isChoosing;
  final bool isConfirming;

  static const length = 4;

  @override
  State<PinScreen> createState() => _PinScreenState();
}

class _PinScreenState extends State<PinScreen> {
  late final _settings = ServicesScope.of(context).settings;
  Timer? _tick;
  String _digits = '';
  String? _firstEntry;
  String? _problem;
  bool _checking = false;

  @override
  void initState() {
    super.initState();
    if (!widget.isChoosing) _watchTheWait();
  }

  @override
  void dispose() {
    _tick?.cancel();
    super.dispose();
  }

  bool get _waiting => !widget.isChoosing && _settings.waitLeft > Duration.zero;

  /// Counts down on screen until another try is allowed.
  void _watchTheWait() {
    _tick?.cancel();
    if (!_waiting) return;
    _tick = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!_waiting) {
        timer.cancel();
        _problem = null;
      }
      setState(() {});
    });
  }

  void _add(int digit) {
    if (_checking || _waiting || _digits.length >= PinScreen.length) return;
    setState(() {
      _digits += '$digit';
      _problem = null;
    });
    if (_digits.length == PinScreen.length) unawaited(_complete());
  }

  void _erase() {
    if (_digits.isEmpty || _checking) return;
    setState(() => _digits = _digits.substring(0, _digits.length - 1));
  }

  Future<void> _complete() async {
    _checking = true;
    // Long enough to see the last digit arrive.
    await Future<void>.delayed(const Duration(milliseconds: 160));
    if (!mounted) return;
    if (widget.isChoosing) {
      _chosen();
    } else {
      await _tried();
    }
    if (!mounted) return;
    setState(() {
      _digits = '';
      _checking = false;
    });
  }

  void _chosen() {
    final first = _firstEntry;
    if (first == null) {
      _firstEntry = _digits;
    } else if (first == _digits) {
      Navigator.of(context).pop(_digits);
    } else {
      _firstEntry = null;
      _problem = 'Those were different. Start again.';
    }
  }

  Future<void> _tried() async {
    final answer = await _settings.tryPin(_digits);
    if (!mounted) return;
    switch (answer) {
      case PinAnswer.right:
        Navigator.of(context).pop(widget.isConfirming ? true : null);
      case PinAnswer.wrong:
        _problem = 'That is not the PIN. Try again.';
      case PinAnswer.wait:
        _watchTheWait();
    }
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.backspace) {
      _erase();
      return KeyEventResult.handled;
    }
    final digit = digitOf(event);
    if (digit == null) return KeyEventResult.ignored;
    _add(digit);
    return KeyEventResult.handled;
  }

  bool get _canCancel => widget.isChoosing || widget.isConfirming;

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: _canCancel,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) unawaited(SystemNavigator.pop());
        },
        child: ColoredBox(
          color: Palette.soot,
          child: SafeFrame(
            child: Focus(
              canRequestFocus: false,
              skipTraversal: true,
              onKeyEvent: _onKey,
              child: Row(
                children: [
                  Expanded(child: _question()),
                  _pad(),
                  const SizedBox(width: 6 * Space.unit),
                ],
              ),
            ),
          ),
        ),
      );

  Widget _question() {
    final text = _waiting
        ? 'Too many tries. You can try again in ${clock(_settings.waitLeft + const Duration(seconds: 1))}.'
        : _problem ??
            (!widget.isChoosing
                ? 'Use the numbers on the screen or on your remote.'
                : _firstEntry == null
                    ? 'Choose four digits you will remember.'
                    : 'Enter the same four digits once more.');
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          widget.isChoosing
              ? 'PIN setup  ·  Step ${_firstEntry == null ? 1 : 2} of 2'
              : widget.isConfirming ? 'Confirm to continue' : 'Unlock',
          style: Lettering.small.copyWith(color: const Color(0xff9ac8af)),
        ),
        const SizedBox(height: Space.unit),
        Text(!widget.isChoosing ? 'Enter the PIN' : _firstEntry == null ? 'Choose a PIN' : 'Repeat the PIN',
            style: Lettering.title),
        const SizedBox(height: 4 * Space.unit),
        Semantics(
          container: true,
          label: '${_digits.length} of ${PinScreen.length} digits entered',
          excludeSemantics: true,
          child: Row(
            children: [
              for (var i = 0; i < PinScreen.length; i++)
                Container(
                  width: 108,
                  height: 108,
                  margin: const EdgeInsets.only(right: 2 * Space.unit),
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: Palette.panel,
                    borderRadius: Space.controlCorners,
                    border: Border.all(
                      width: 3,
                      color: i == _digits.length && !_waiting
                          ? Palette.chalk
                          : Palette.dust.withValues(alpha: 0.28),
                    ),
                  ),
                  child: i < _digits.length
                      ? const SizedBox.square(
                          dimension: 36,
                          child: DecoratedBox(
                            decoration: BoxDecoration(shape: BoxShape.circle, color: Palette.chalk),
                          ),
                        )
                      : null,
                ),
            ],
          ),
        ),
        const SizedBox(height: 4 * Space.unit),
        SizedBox(
          width: 900,
          height: 156,
          child: Semantics(
            liveRegion: true,
            child: Text(text, style: Lettering.body.copyWith(
              color: _waiting || _problem != null ? const Color(0xffffbc99) : Palette.chalk,
            )),
          ),
        ),
      ],
    );
  }

  Widget _pad() {
    const width = 204.0;
    Widget button(String label, VoidCallback action, {bool first = false}) => Selectable(
          label: label,
          autofocus: first,
          onPressed: action,
          builder: (context, light) {
            final lit = light != Light.off;
            return AnimatedContainer(
              duration: Motion.of(context, Motion.selection),
              width: width,
              height: 108,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                borderRadius: Space.controlCorners,
                color: switch (light) {
                  Light.pressed => Palette.glowPressed,
                  Light.lit => Palette.glow,
                  Light.off => Palette.panel,
                },
                border: Border.all(width: 2, color: lit ? Palette.glow : Palette.dust.withValues(alpha: 0.24)),
              ),
              child: Text(label, style: (label.length == 1 ? Lettering.heading : Lettering.body)
                  .copyWith(color: lit ? Palette.ink : Palette.chalk)),
            );
          },
        );
    Widget key(int digit, {bool first = false}) => button('$digit', () => _add(digit), first: first);
    Widget row(List<Widget> keys) => Padding(
          padding: const EdgeInsets.only(bottom: 1.5 * Space.unit),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (final key in keys)
                Padding(
                    padding: const EdgeInsets.only(right: 1.5 * Space.unit), child: key),
            ],
          ),
        );
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      children: [
        row([key(1, first: true), key(2), key(3)]),
        row([key(4), key(5), key(6)]),
        row([key(7), key(8), key(9)]),
        row([
          button('Erase', _erase),
          key(0),
          if (_canCancel)
            button('Back', () => unawaited(Navigator.of(context).maybePop()))
          else
            const SizedBox(width: width),
        ]),
      ],
    );
  }
}
