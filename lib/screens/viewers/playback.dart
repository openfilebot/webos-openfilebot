import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:video_player/video_player.dart';

import '../../content/content_service.dart';
import '../../state/settings.dart';
import '../../ui/copy.dart';

/// Plays a video or a recording and keeps its place. The only file that uses `video_player`, so
/// that LG's implementation has one point of contact with the app.
final class Playback extends ChangeNotifier {
  Playback({required this.file, required this.places, required this.startAt}) {
    _lifecycle = AppLifecycleListener(onHide: pause, onPause: pause);
    unawaited(_open());
  }

  final ContentFile file;
  final SavedPlaces places;
  final Duration startAt;

  static const _saveEvery = Duration(seconds: 10);

  /// Seeking waits for the arrow to be let go, so holding it does not start a hundred seeks.
  static const _settle = Duration(milliseconds: 350);

  late final AppLifecycleListener _lifecycle;
  VideoPlayerController? _player;
  Timer? _saving;
  Timer? _seeking;
  Duration? _target;
  DoorWords? _problem;
  bool _ready = false;
  bool _ended = false;
  bool _gone = false;

  bool get isReady => _ready;
  bool get hasEnded => _ended;
  DoorWords? get problem => _problem;
  bool get isPlaying => _player?.value.isPlaying ?? false;

  /// Whether the person is waiting for something.
  bool get isWaiting =>
      _problem == null && (!_ready || _target != null || (_player?.value.isBuffering ?? false));

  Duration get length => _player?.value.duration ?? Duration.zero;

  /// Where it is, or where it is about to be while seeking.
  Duration get position => _target ?? _player?.value.position ?? startAt;

  /// 0 to 1.
  double get progress {
    final all = length.inMilliseconds;
    return all <= 0 ? 0 : (position.inMilliseconds / all).clamp(0, 1).toDouble();
  }

  double get aspectRatio => _player?.value.aspectRatio ?? 16 / 9;

  /// The moving picture, once there is one.
  Widget? get picture => _ready ? VideoPlayer(_player!) : null;

  Future<void> _open() async {
    try {
      final address = await file.serve();
      if (_gone) return;
      final player = _player = VideoPlayerController.networkUrl(address);
      await player.initialize();
      if (_gone) return;
      if (startAt > Duration.zero && startAt < player.value.duration) {
        await player.seekTo(startAt);
      }
      if (_gone) return;
      _ready = true;
      player.addListener(_onPlayer);
      await player.play();
      _saving = Timer.periodic(_saveEvery, (_) {
        if (isPlaying) unawaited(_save());
      });
      _tell();
    } on Object {
      await _fail();
    }
  }

  void _onPlayer() {
    final value = _player!.value;
    if (value.hasError) {
      unawaited(_fail());
      return;
    }
    final atEnd = value.isCompleted ||
        (value.duration > Duration.zero && value.position >= value.duration && !value.isPlaying);
    if (atEnd && !_ended && _target == null) {
      _ended = true;
      unawaited(_save());
    }
    _tell();
  }

  /// The player only knows that it stopped. The reason, if there is a better one, is on our side.
  Future<void> _fail() async {
    if (_gone || _problem != null) return;
    _problem = playerWords;
    try {
      final trouble = await file.trouble();
      if (trouble != null) _problem = errorWords(trouble);
    } on Exception {
      // The general words will do.
    }
    if (!_gone) await _save();
    _tell();
  }

  void toggle() => isPlaying ? pause() : play();

  void play() {
    if (!_ready || _ended) return;
    unawaited(_player!.play());
  }

  void pause() {
    if (!_ready || !isPlaying) return;
    unawaited(_player!.pause());
    unawaited(_save());
  }

  void seekBy(Duration by) => seekTo(position + by);

  void seekTo(Duration to) {
    if (!_ready || _ended || length <= Duration.zero) return;
    // Stops just short of the end: overshooting must not count as having finished.
    final last = length - const Duration(seconds: 2);
    _target = to < Duration.zero || last < Duration.zero ? Duration.zero : (to > last ? last : to);
    _seeking?.cancel();
    _seeking = Timer(_settle, () => unawaited(_seek()));
    _tell();
  }

  Future<void> _seek() async {
    final target = _target;
    if (target == null || _gone) return;
    try {
      await _player!.seekTo(target);
    } on Exception {
      // It carries on from where it was.
    }
    // Another seek may have begun meanwhile.
    if (_target == target) _target = null;
    _tell();
  }

  Future<void> _save() => places.save(file.item.id, position, length);

  void _tell() {
    if (!_gone) notifyListeners();
  }

  @override
  void dispose() {
    if (_ready) unawaited(_save());
    _gone = true;
    _saving?.cancel();
    _seeking?.cancel();
    _lifecycle.dispose();
    final player = _player;
    player?.removeListener(_onPlayer);
    // The player first, so that it does not see the file disappear.
    unawaited(Future(() async {
      try {
        await player?.dispose();
      } on Exception {
        // Nothing left to do for it.
      } finally {
        file.close();
      }
    }));
    super.dispose();
  }
}
