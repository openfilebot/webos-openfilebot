import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../app/services.dart';
import '../../content/content_service.dart';
import '../../core/format.dart';
import '../../domain/media_item.dart';
import '../../remote/keys.dart';
import '../../ui/look.dart';
import '../../ui/signs.dart';
import '../door_screen.dart';
import 'playback.dart';
import 'time_line.dart';
import 'viewer.dart';

/// The picture, and nothing else until a button is pressed.
class VideoViewer extends StatefulWidget {
  const VideoViewer({super.key, required this.file, required this.startAt});

  final ContentFile file;
  final Duration startAt;

  @override
  State<VideoViewer> createState() => _VideoViewerState();
}

class _VideoViewerState extends State<VideoViewer> {
  late final Services _services = ServicesScope.of(context);
  late final Playback _playback =
      Playback(file: widget.file, places: _services.places, startAt: widget.startAt);
  late final MediaItem? _next = _services.library.nextPart(widget.file.item);
  final _screen = FocusNode(debugLabel: 'picture');
  final _play = FocusNode(debugLabel: 'play');
  final _time = FocusNode(debugLabel: 'time');
  final _pace = HoldPace();
  Timer? _hiding;
  bool _shown = false;
  bool _leaving = false;

  static const _showFor = Duration(seconds: 5);

  @override
  void initState() {
    super.initState();
    _playback.addListener(_onPlayback);
    FocusManager.instance.addEarlyKeyEventHandler(_onAnyKey);
  }

  @override
  void dispose() {
    FocusManager.instance.removeEarlyKeyEventHandler(_onAnyKey);
    _hiding?.cancel();
    _playback.dispose();
    _screen.dispose();
    _play.dispose();
    _time.dispose();
    super.dispose();
  }

  void _onPlayback() {
    if (_playback.hasEnded && !_leaving && (ModalRoute.of(context)?.isCurrent ?? false)) {
      _leaving = true;
      final next = _next;
      next == null ? unawaited(leaveViewer(context)) : _goTo(next);
      return;
    }
    setState(() {});
  }

  void _goTo(MediaItem next) {
    _services.library.remember(next);
    unawaited(Navigator.of(context).pushReplacement(
        FadeRoute<void>(builder: (_) => DoorScreen(item: next, quiet: true))));
  }

  /// Shows the controls with [first] selected, or keeps them up a little longer.
  void _show([FocusNode? first]) {
    if (!_shown) {
      setState(() => _shown = true);
      final node = first ?? _play;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && _shown) node.requestFocus();
      });
    }
    _hiding?.cancel();
    _hiding = Timer(_showFor, () {
      // While paused they stay: someone has stopped to do something.
      _playback.isPlaying ? _hide() : _show();
    });
  }

  void _hide() {
    _hiding?.cancel();
    if (!_shown) return;
    setState(() => _shown = false);
    _screen.requestFocus();
  }

  /// Using a control keeps them all up. The control itself decides what the key does.
  KeyEventResult _onAnyKey(KeyEvent event) {
    if (_shown && event is! KeyUpEvent) _show();
    return KeyEventResult.ignored;
  }

  /// Sees every key the selected control did not use.
  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final key = RemoteKey.of(event);
    if (key == null || key == RemoteKey.back) return KeyEventResult.ignored;
    final isFirst = event is KeyDownEvent;
    final wasShown = _shown;
    switch (key) {
      case RemoteKey.play || RemoteKey.pause || RemoteKey.playPause:
        if (isFirst) _playback.toggle(); // LG asks that Play also pauses and Pause also plays.
        _show();
      case RemoteKey.stop:
        if (isFirst) unawaited(leaveViewer(context));
      case RemoteKey.forward || RemoteKey.rewind:
        _seek(event, key == RemoteKey.forward);
      case RemoteKey.next:
        final next = _next;
        if (isFirst && next != null) _goTo(next);
      case RemoteKey.previous:
        if (isFirst) _playback.seekTo(Duration.zero);
        _show(_time);
      case RemoteKey.left || RemoteKey.right when !wasShown:
        _seek(event, key == RemoteKey.right);
      case RemoteKey.ok || RemoteKey.up || RemoteKey.down when !wasShown:
        _show();
      case _: // Moving between the controls is Flutter's job.
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  void _seek(KeyEvent event, bool forward) {
    _playback.seekBy(skip * ((forward ? 1 : -1) * _pace.stepFor(event)));
    _show(_time);
  }

  @override
  Widget build(BuildContext context) {
    final problem = _playback.problem;
    if (problem != null) return ViewerProblem(words: problem, onRetry: _playback.retry);
    final next = _next;
    return PopScope(
      canPop: !_shown,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _hide();
      },
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: _onKey,
        child: Listener(
          onPointerHover: (_) => _show(),
          onPointerDown: (_) {
            _show();
            _hiding?.cancel();
          },
          onPointerUp: (_) => _show(),
          onPointerCancel: (_) => _show(),
          child: Stack(
            fit: StackFit.expand,
            children: [
              Focus(
                focusNode: _screen,
                autofocus: true,
                // Reached only by hiding the controls, never by moving up from them.
                skipTraversal: true,
                child: ColoredBox(
                  color: Palette.soot,
                  child: Center(
                    child: AspectRatio(
                        aspectRatio: _playback.aspectRatio, child: _playback.picture),
                  ),
                ),
              ),
              if (_playback.waitingLabel case final label?)
                Center(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      color: Palette.soot.withValues(alpha: 0.92),
                      borderRadius: Space.controlCorners,
                    ),
                    child: Padding(
                      padding: const EdgeInsets.all(2 * Space.unit),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(label, style: Lettering.body),
                          const SizedBox(height: Space.unit),
                          const PassingLight(width: 300),
                        ],
                      ),
                    ),
                  ),
                ),
              if (_shown)
                Align(
                  alignment: Alignment.bottomCenter,
                  child: _Controls(
                    playback: _playback,
                    title: widget.file.item.title,
                    playNode: _play,
                    timeNode: _time,
                    onNext: next == null ? null : () => _goTo(next),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _Controls extends StatelessWidget {
  const _Controls({
    required this.playback,
    required this.title,
    required this.playNode,
    required this.timeNode,
    required this.onNext,
  });

  final Playback playback;
  final String title;
  final FocusNode playNode;
  final FocusNode timeNode;
  final VoidCallback? onNext;

  @override
  Widget build(BuildContext context) => Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            stops: const [0, 0.22, 0.62, 1],
            colors: [
              Palette.soot.withValues(alpha: 0),
              Palette.soot.withValues(alpha: 0.78),
              Palette.soot.withValues(alpha: 0.91),
              Palette.soot,
            ],
          ),
        ),
        padding: const EdgeInsets.fromLTRB(Space.side, 96, Space.side, Space.edge),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis,
                      style: Lettering.heading),
                ),
                if (playback.length > Duration.zero) ...[
                  const SizedBox(width: 3 * Space.unit),
                  Text('${clock(playback.length - playback.position)} left',
                      style: Lettering.small.copyWith(
                          color: Palette.chalk, fontFeatures: Lettering.steady)),
                ],
              ],
            ),
            TimeLine(playback: playback, focusNode: timeNode),
            const SizedBox(height: Space.unit),
            Row(
              children: [
                PlaybackButtons(
                  playback: playback,
                  playNode: playNode,
                  onNext: onNext,
                  nextLabel: 'Next part',
                  showLabels: true,
                ),
                if (onNext == null)
                  const Expanded(
                    child: FittedBox(
                      fit: BoxFit.scaleDown,
                      alignment: Alignment.centerRight,
                      child: Text('Back hides controls', style: Lettering.small),
                    ),
                  ),
              ],
            ),
          ],
        ),
      );
}
