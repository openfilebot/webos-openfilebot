import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../app/services.dart';
import '../../content/audio_tag.dart';
import '../../content/content_service.dart';
import '../../core/format.dart';
import '../../remote/item_cursor.dart';
import '../../remote/keys.dart';
import '../../ui/following_list.dart';
import '../../ui/look.dart';
import '../../ui/signs.dart';
import '../rooms/index_and_ledger.dart' show TableRowLine;
import '../rooms/shelf.dart' show RecordPrint;
import 'playback.dart';
import 'time_line.dart';
import 'viewer.dart';

/// Listening. After a minute alone the screen goes nearly dark, because nobody is watching it.
class AudioViewer extends StatefulWidget {
  const AudioViewer({super.key, required this.file, required this.startAt});

  final ContentFile file;
  final Duration startAt;

  @override
  State<AudioViewer> createState() => _AudioViewerState();
}

class _AudioViewerState extends State<AudioViewer> {
  late final Playback _playback = Playback(
      file: widget.file, places: ServicesScope.of(context).places, startAt: widget.startAt);
  final _play = FocusNode(debugLabel: 'play');
  final _tracks = ItemCursor();
  final _pace = HoldPace();
  AudioTag _tag = AudioTag.none;
  Timer? _resting;
  Timer? _moving;

  /// Counts places on the dark screen. Null while the screen is in use.
  int? _dark;
  bool _leaving = false;

  static const _restAfter = Duration(minutes: 1);
  static const _moveEvery = Duration(seconds: 30);

  @override
  void initState() {
    super.initState();
    _playback.addListener(_onPlayback);
    FocusManager.instance.addEarlyKeyEventHandler(_onAnyKey);
    _stayAwake();
    unawaited(_readTag());
  }

  @override
  void dispose() {
    FocusManager.instance.removeEarlyKeyEventHandler(_onAnyKey);
    _resting?.cancel();
    _moving?.cancel();
    _playback.dispose();
    _play.dispose();
    _tracks.dispose();
    super.dispose();
  }

  Future<void> _readTag() async {
    try {
      final tag = await widget.file.audioTag();
      if (!mounted) return;
      setState(() => _tag = tag);
      _tracks.resize(tag.chapters.length, index: _track);
    } on Exception {
      // It plays just as well without a track list.
    }
  }

  int get _track => AudioTag.chapterAt(_tag.chapters, _playback.position);

  bool get _isAlbum => _tag.chapters.length > 1;
  String get _title => _isAlbum ? _tag.chapters[_track].title : widget.file.item.title;
  String get _state => _playback.waitingLabel ?? (_playback.isPlaying ? 'Playing' : 'Paused');
  String get _status => _isAlbum ? '$_state  ·  Track ${_track + 1} of ${_tag.chapters.length}' : _state;

  void _onPlayback() {
    if (_playback.hasEnded && !_leaving && (ModalRoute.of(context)?.isCurrent ?? false)) {
      _leaving = true;
      unawaited(leaveViewer(context));
      return;
    }
    if (_playback.problem != null && _dark != null) {
      _stayAwake();
      return;
    }
    setState(() {});
  }

  void _stayAwake() {
    _resting?.cancel();
    _moving?.cancel();
    if (_dark != null) setState(() => _dark = null);
    _resting = Timer(_restAfter, () {
      if (_playback.problem != null) return;
      setState(() => _dark = 0);
      _moving = Timer.periodic(_moveEvery, (_) => setState(() => _dark = _dark! + 1));
    });
  }

  /// Any key brings the screen back. A key that only woke it does nothing else, so nobody presses
  /// Stop by accident in the dark. Playback keys work either way, and so does Back, through
  /// [PopScope].
  KeyEventResult _onAnyKey(KeyEvent event) {
    if (!mounted || event is KeyUpEvent || !(ModalRoute.of(context)?.isCurrent ?? false)) {
      return KeyEventResult.ignored;
    }
    final key = RemoteKey.of(event);
    if (key == RemoteKey.back) return KeyEventResult.ignored;
    final wasDark = _dark != null;
    _stayAwake();
    final plays = key != null && key.index > RemoteKey.back.index;
    return wasDark && !plays ? KeyEventResult.handled : KeyEventResult.ignored;
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final isFirst = event is KeyDownEvent;
    switch (RemoteKey.of(event)) {
      case RemoteKey.play || RemoteKey.pause || RemoteKey.playPause:
        if (isFirst) _playback.toggle();
      case RemoteKey.stop:
        if (isFirst) unawaited(leaveViewer(context));
      case RemoteKey.forward:
        _playback.seekBy(skip * _pace.stepFor(event));
      case RemoteKey.rewind:
        _playback.seekBy(-skip * _pace.stepFor(event));
      case RemoteKey.next:
        if (isFirst) _changeTrack(1);
      case RemoteKey.previous:
        if (isFirst) _changeTrack(-1);
      case _:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  /// Back goes to the start of this track first, as on any record player.
  void _changeTrack(int direction) {
    final chapters = _tag.chapters;
    if (chapters.isEmpty) {
      if (direction < 0) _playback.seekTo(Duration.zero);
      return;
    }
    final now = _track;
    final into = _playback.position - chapters[now].start;
    final next = direction < 0 && into > const Duration(seconds: 4) ? now : now + direction;
    if (next < 0 || next >= chapters.length) return;
    _playback.seekTo(chapters[next].start);
  }

  @override
  Widget build(BuildContext context) {
    final problem = _playback.problem;
    if (problem != null) return ViewerProblem(words: problem, onRetry: _playback.retry);
    final dark = _dark;
    return PopScope(
      canPop: dark == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _stayAwake();
      },
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: _onKey,
        child: Listener(
          behavior: HitTestBehavior.opaque,
          onPointerHover: (_) => _stayAwake(),
          onPointerDown: (_) => _stayAwake(),
          child: ColoredBox(
            color: Palette.soot,
            child: Stack(
              fit: StackFit.expand,
              children: [
                ExcludeSemantics(excluding: dark != null, child: SafeFrame(child: _listening())),
                // Laid over the controls, which stay as they were with the same one selected.
                if (dark != null)
                  ColoredBox(
                    color: Palette.soot,
                    child: _DarkRoom(
                      place: dark,
                      title: _title,
                      status: _status,
                      time: clock(_playback.position, scale: _playback.length),
                    ),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _listening() {
    final item = widget.file.item;
    final chapters = _tag.chapters;
    final length = _playback.length.inMilliseconds;
    final isAlbum = _isAlbum;
    return Row(
      children: [
        Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            _Sleeve(cover: _tag.cover),
            SizedBox(
              height: 60,
              width: _Sleeve._size,
              child: _playback.waitingLabel == null ? null : const Center(child: PassingLight(width: 260)),
            ),
          ],
        ),
        const SizedBox(width: 6 * Space.unit),
        Expanded(
          child: Column(
            mainAxisAlignment: MainAxisAlignment.center,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(_status, style: Lettering.small.copyWith(
                  color: const Color(0xff9ac8af), fontFeatures: Lettering.steady)),
              const SizedBox(height: Space.unit),
              Text(_title,
                  maxLines: 2, overflow: TextOverflow.ellipsis, style: Lettering.heading),
              const SizedBox(height: 6),
              Text(isAlbum ? item.title : (item.creator ?? ''),
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: Lettering.small),
              TimeLine(
                playback: _playback,
                marks: [
                  if (length > 0)
                    for (final chapter in chapters) chapter.start.inMilliseconds / length,
                ],
              ),
              const SizedBox(height: Space.unit),
              FittedBox(
                child: PlaybackButtons(
                  playback: _playback,
                  playNode: _play,
                  autofocus: true,
                  onPrevious: isAlbum ? () => _changeTrack(-1) : null,
                  onNext: isAlbum ? () => _changeTrack(1) : null,
                ),
              ),
              if (isAlbum) ...[
                const SizedBox(height: 3 * Space.unit),
                _trackList(chapters),
              ],
            ],
          ),
        ),
      ],
    );
  }

  Widget _trackList(List<AudioChapter> chapters) => CursorPane(
        cursor: _tracks,
        shape: CursorShape.column,
        pageSize: 5,
        onOpen: (index) => _playback.seekTo(chapters[index].start),
        labelOf: (index) => chapters[index].title,
        child: ListenableBuilder(
          listenable: _tracks,
          builder: (context, _) {
            final playing = _track;
            return FollowingList(
              count: chapters.length,
              rowHeight: 80,
              visibleRows: chapters.length < 5 ? chapters.length : 5,
              current: _tracks.index,
              builder: (context, index) => CursorItem(
                cursor: _tracks,
                index: index,
                child: TableRowLine(
                  lit: CursorFocus.of(context).focused && _tracks.lit == index,
                  pressed: _tracks.isPressed,
                  // Marked in words as well: which one is playing is not which one is selected.
                  cells: [
                    (text: '${index + 1}.  ${chapters[index].title}', width: null),
                    (text: index == playing ? (_playback.waitingLabel == null ? _state : 'Current') : '', width: 146),
                    (text: clock(chapters[index].start), width: 156),
                  ],
                ),
              ),
            );
          },
        ),
      );
}

class _Sleeve extends StatelessWidget {
  const _Sleeve({required this.cover});

  final Uint8List? cover;

  static const _size = 640.0;

  @override
  Widget build(BuildContext context) {
    const print = CustomPaint(painter: RecordPrint());
    final cover = this.cover;
    return SizedBox.square(
      dimension: _size,
      child: cover == null
          ? print
          : Image.memory(cover,
              fit: BoxFit.contain,
              cacheWidth: 1280,
              gaplessPlayback: true,
              excludeFromSemantics: true,
              errorBuilder: (_, _, _) => print),
    );
  }
}

/// Title and time, dim, in a new place every half minute, so that nothing marks the panel.
class _DarkRoom extends StatelessWidget {
  const _DarkRoom({required this.place, required this.title, required this.time, required this.status});

  final int place;
  final String status;
  final String title;
  final String time;

  @override
  Widget build(BuildContext context) {
    final color = Palette.dust.withValues(alpha: 0.42);
    return SafeFrame(
      child: Align(
        // Steps that never fall into a short pattern.
        alignment: Alignment((place * 0.618) % 1 * 2 - 1, (place * 0.414) % 1 * 2 - 1),
        child: SizedBox(
          width: 760,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(status, style: Lettering.small.copyWith(color: color)),
              Text(time,
                  style: Lettering.display
                      .copyWith(color: color, fontFeatures: Lettering.steady)),
              Text(title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: Lettering.body.copyWith(color: color)),
            ],
          ),
        ),
      ),
    );
  }
}
