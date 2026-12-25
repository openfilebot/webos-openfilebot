import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'keys.dart';

/// Makes Back work, however the TV delivers it.
///
/// LG's documents do not say whether a Flutter app receives Back as a key, as a system "pop route"
/// message, or as both. All are accepted, and one press counts once. On the main screen the app
/// hands over to the TV and draws nothing of its own, which is what LG requires.
class BackHandler extends StatefulWidget {
  const BackHandler({super.key, required this.navigatorKey, required this.child});

  final GlobalKey<NavigatorState> navigatorKey;
  final Widget child;

  @override
  State<BackHandler> createState() => _BackHandlerState();
}

// Must sit above WidgetsApp: observers are asked in the order they were added, and WidgetsApp has
// one that would otherwise answer first.
class _BackHandlerState extends State<BackHandler> with WidgetsBindingObserver {
  /// Runs while a second report of the same press could still arrive.
  Timer? _samePress;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    FocusManager.instance.addLateKeyEventHandler(_onKey);
  }

  @override
  void dispose() {
    _samePress?.cancel();
    FocusManager.instance.removeLateKeyEventHandler(_onKey);
    WidgetsBinding.instance.removeObserver(this);
    super.dispose();
  }

  @override
  Future<bool> didPopRoute() async {
    await _back();
    return true;
  }

  KeyEventResult _onKey(KeyEvent event) {
    if (RemoteKey.of(event) != RemoteKey.back) return KeyEventResult.ignored;
    if (event is KeyDownEvent) unawaited(_back());
    return KeyEventResult.handled;
  }

  Future<void> _back() async {
    if (_samePress?.isActive ?? false) return;
    _samePress = Timer(const Duration(milliseconds: 250), () {});
    final navigator = widget.navigatorKey.currentState;
    if (navigator != null && await navigator.maybePop()) return;
    await SystemNavigator.pop();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}
