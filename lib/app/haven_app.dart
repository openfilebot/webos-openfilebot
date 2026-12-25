import 'dart:async';

import 'package:flutter/widgets.dart';

import '../core/errors.dart';
import '../remote/back.dart';
import '../screens/pin_screen.dart';
import '../screens/plan_screen.dart';
import '../ui/copy.dart';
import '../ui/look.dart';
import '../ui/selectable.dart';
import 'services.dart';

class HavenApp extends StatefulWidget {
  const HavenApp({super.key, this.start = Services.start});

  /// Replaced in tests.
  final Future<Services> Function() start;

  @override
  State<HavenApp> createState() => _HavenAppState();
}

class _HavenAppState extends State<HavenApp> {
  final _navigatorKey = GlobalKey<NavigatorState>();
  final _fault = ValueNotifier<HavenException?>(null);
  final _ready = ValueNotifier<Services?>(null);
  late final AppLifecycleListener _lifecycle;
  bool _lockShown = false;

  @override
  void initState() {
    super.initState();
    // Locked as it leaves, so that nothing shows for a moment on the way back.
    _lifecycle = AppLifecycleListener(onHide: () {
      _ready.value?.settings.lock();
      _showLock();
    });
    unawaited(_start());
  }

  @override
  void dispose() {
    _lifecycle.dispose();
    _fault.dispose();
    _ready.dispose();
    super.dispose();
  }

  Future<void> _start() async {
    _fault.value = null;
    try {
      final services = await widget.start();
      if (!mounted) return;
      setState(() => _ready.value = services);
      _showLock();
      unawaited(services.refresh());
    } on Object catch (error) {
      if (!mounted) return;
      _fault.value = error is HavenException
          ? error
          : HavenException(HavenErrorCode.storage, 'Could not start', cause: error);
    }
  }

  void _showLock() {
    final settings = _ready.value?.settings;
    if (settings == null || !settings.isLocked || _lockShown) return;
    _lockShown = true;
    // A frame later: pushed in the same frame as the plan, the plan's own autofocus can win the
    // light and leave the remote's number keys on a screen that is no longer showing.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final navigator = _navigatorKey.currentState;
      if (!mounted || navigator == null || !identical(_ready.value?.settings, settings) ||
          !settings.isLocked) {
        _lockShown = false;
        return;
      }
      unawaited(navigator
          .push(PageRouteBuilder<void>(
            transitionDuration: Duration.zero,
            reverseTransitionDuration: Motion.selection,
            pageBuilder: (_, _, _) => const PinScreen.unlock(),
          ))
          .whenComplete(() => _lockShown = false));
    });
  }

  @override
  Widget build(BuildContext context) => BackHandler(
        navigatorKey: _navigatorKey,
        child: WidgetsApp(
          title: 'Haven',
          color: Palette.soot,
          textStyle: Lettering.body,
          debugShowCheckedModeBanner: false,
          navigatorKey: _navigatorKey,
          pageRouteBuilder: <T>(RouteSettings settings, WidgetBuilder builder) =>
              PageRouteBuilder<T>(
              settings: settings, pageBuilder: (context, _, _) => builder(context)),
          builder: (context, child) =>
              Stage(child: ServicesScope(services: _ready.value, child: child!)),
          home: _Start(ready: _ready, fault: _fault, onRetry: () => unawaited(_start())),
        ),
      );
}

/// The first screen: the unlit plan while starting, then the plan.
class _Start extends StatelessWidget {
  const _Start({required this.ready, required this.fault, required this.onRetry});

  final ValueNotifier<Services?> ready;
  final ValueNotifier<HavenException?> fault;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([ready, fault]),
        builder: (context, _) {
          if (ready.value != null) return const PlanScreen();
          final problem = fault.value;
          return problem == null ? const UnlitPlan() : _Fault(problem, onRetry: onRetry);
        },
      );
}

class _Fault extends StatelessWidget {
  const _Fault(this.error, {required this.onRetry});

  final HavenException error;
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final words = errorWords(error);
    return SafeFrame(
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(words.heading, style: Lettering.title),
          const SizedBox(height: 2 * Space.unit),
          SizedBox(width: 1200, child: Text(words.text, style: Lettering.body)),
          const SizedBox(height: 4 * Space.unit),
          TvButton(label: 'Try again', autofocus: true, onPressed: onRetry),
        ],
      ),
    );
  }
}
