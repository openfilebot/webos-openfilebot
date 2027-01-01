import 'dart:async';
import 'dart:math';

import 'package:flutter/widgets.dart';
import 'package:video_player/video_player.dart';

import '../../content/content_service.dart';
import '../../core/debug_log.dart';
import '../../core/errors.dart';
import '../../state/settings.dart';
import '../../ui/copy.dart';

/// Plays a video or a recording and keeps its place. The only file that uses `video_player`, so
/// that LG's implementation has one point of contact with the app.
final class Playback extends ChangeNotifier {
  Playback({required this.file, required this.places, required this.startAt})
      : _lastPosition = startAt {
    _lifecycle = AppLifecycleListener(onHide: pause, onPause: pause);
    unawaited(_open(resumeFrom: startAt));
  }

  final ContentFile file;
  final SavedPlaces places;
  final Duration startAt;

  static const _saveEvery = Duration(seconds: 10);
  static const _pollEvery = Duration(seconds: 1);

  /// Seeking waits for the arrow to be let go, so holding it does not start a hundred seeks.
  static const _settle = Duration(milliseconds: 350);

  static const _initialWarmBytes = 1024 * 1024;
  static const _minCushionBytes = 2 * 1024 * 1024;
  static const _maxCushionBytes = 256 * 1024 * 1024;
  static const _targetCushionSeconds = 45;
  static const _maxRebufferHold = Duration(seconds: 30);
  static const _maxAutoRecovers = 3;

  late final AppLifecycleListener _lifecycle;
  VideoPlayerController? _player;
  Uri? _address;
  Timer? _saving;
  Timer? _polling;
  Timer? _seeking;
  Duration? _target;
  Duration _lastPosition;
  Duration _knownLength = Duration.zero;
  double _buffered = 0;
  DateTime? _rebufferSince;
  DoorWords? _problem;
  int _recoverAttempts = 0;
  bool _wantsToPlay = true;
  bool _rebuffering = false;
  bool _recovering = false;
  bool _pollingInFlight = false;
  bool _ready = false;
  bool _everReady = false;
  bool _ended = false;
  bool _gone = false;

  bool get isReady => _ready;
  Duration? get seekTarget => _target;
  bool get hasEnded => _ended;
  DoorWords? get problem => _problem;

  /// True while playing or holding briefly to build a buffer cushion before continuing.
  bool get isPlaying => ((_player?.value.isPlaying ?? false) || _rebuffering || _recovering) && _wantsToPlay;

  String? get waitingLabel {
    if (_problem != null) return null;
    if (_recovering) return 'Reconnecting…';
    if (!_ready) return 'Opening…';
    if (_target != null) return 'Seeking…';
    if (_rebuffering || (_player?.value.isBuffering ?? false)) return 'Buffering…';
    return null;
  }

  bool get isWaiting => waitingLabel != null;

  Duration get length {
    final live = _player?.value.duration ?? Duration.zero;
    return live > Duration.zero ? live : _knownLength;
  }

  /// Where it is, or where it is about to be while seeking or recovering.
  Duration get position {
    if (_target != null) return _target!;
    if (_recovering || !_ready) return _lastPosition;
    return _player?.value.position ?? _lastPosition;
  }

  /// 0 to 1.
  double get progress {
    final all = length.inMilliseconds;
    return all <= 0 ? 0 : (position.inMilliseconds / all).clamp(0, 1).toDouble();
  }

  /// How far ahead of [progress] the stream buffer reaches, from 0 to 1.
  double get buffered => max(progress, _buffered).clamp(0, 1).toDouble();

  double get aspectRatio => _player?.value.aspectRatio ?? 16 / 9;

  /// The moving picture, once there is one.
  Widget? get picture => _ready && _player != null ? VideoPlayer(_player!) : null;

  Future<void> _open({required Duration resumeFrom}) async {
    try {
      final address = _address ??= await file.serve();
      if (_gone) return;
      _startPolling();
      if (resumeFrom <= Duration.zero) {
        await file.warmup(offset: 0, minBytes: _initialWarmBytes);
        if (_gone) return;
      }
      final player = VideoPlayerController.networkUrl(address);
      _player = player;
      await player.initialize();
      if (_gone) {
        await player.dispose();
        return;
      }
      if (player.value.duration > Duration.zero) {
        _knownLength = player.value.duration;
      }
      // The remote still works during reconnect. Prefer the latest destination,
      // including a request to restart at zero, over the old recovery snapshot.
      final destination = _target ?? resumeFrom;
      if (destination > Duration.zero && destination < player.value.duration) {
        await player.seekTo(destination);
      }
      if (_gone) return;
      _lastPosition = player.value.position;
      if (_target == destination) _target = null;
      _ready = true;
      _everReady = true;
      _recovering = false;
      // Another key may have arrived while the platform seek was in flight.
      if (_target != null) _scheduleSeek();
      player.addListener(_onPlayer);
      if (_wantsToPlay) {
        await player.play();
      }
      _saving ??= Timer.periodic(_saveEvery, (_) {
        if (_player?.value.isPlaying ?? false) unawaited(_save());
      });
      unawaited(_pollBuffer());
      _tell();
    } on Object catch (error) {
      unawaited(DebugLog.line('playback open failed: $error'));
      // The recovery loop owns these retries. _handleFailure ignores nested
      // failures, which would otherwise leave the viewer waiting indefinitely.
      if (_recovering && !_gone) {
        final failed = _player;
        _player = null;
        await failed?.dispose();
        rethrow;
      }
      await _handleFailure();
    }
  }

  void _startPolling() {
    _polling ??= Timer.periodic(_pollEvery, (_) => unawaited(_pollBuffer()));
  }

  void _onPlayer() {
    final player = _player;
    if (player == null || _gone || _recovering) return;
    final value = player.value;
    if (value.hasError) {
      unawaited(_handleFailure());
      return;
    }
    if (value.duration > Duration.zero) {
      _knownLength = value.duration;
    }
    if (value.position > Duration.zero) {
      if (value.position > _lastPosition + const Duration(seconds: 2)) {
        // Sustained forward playback resets the transient recovery counter.
        _recoverAttempts = 0;
      }
      _lastPosition = value.position;
    }

    final atEnd = value.isCompleted ||
        (value.duration > Duration.zero &&
            value.position >= value.duration &&
            !value.isPlaying &&
            !value.isBuffering);
    if (atEnd && !_ended && _target == null && !_rebuffering) {
      _ended = true;
      _wantsToPlay = false;
      unawaited(_save());
      _tell();
      return;
    }

    // When the player runs dry mid-stream, pause briefly until a healthy cushion builds up so it
    // does not stutter frame by frame on a slow connection.
    if (_wantsToPlay &&
        !_ended &&
        _target == null &&
        !_rebuffering &&
        value.isBuffering &&
        value.position > Duration.zero) {
      _beginRebuffer();
      return;
    }
    _tell();
  }

  void _beginRebuffer() {
    if (_rebuffering || _gone || _player == null) return;
    _rebuffering = true;
    _rebufferSince = DateTime.now();
    unawaited(_player!.pause());
    unawaited(DebugLog.line('playback rebuffers at ${position.inSeconds}s'));
    _tell();
    unawaited(_pollBuffer());
  }

  Future<void> _pollBuffer() async {
    if (_gone || _problem != null || _target != null || _pollingInFlight) return;
    _pollingInFlight = true;
    try {
      BufferStatus? status;
      try {
        status = await file.bufferStatus().timeout(const Duration(seconds: 3));
      } on Object {
        return;
      }
      if (_gone || status == null || status.length <= 0) return;

      final nextBuffered = status.bufferedEnd >= status.length
          ? 1.0
          : (progress + status.bufferedAhead / status.length).clamp(0.0, 1.0);
      final changed = (nextBuffered - _buffered).abs() >= 0.002;
      _buffered = nextBuffered;

      if (_rebuffering && _wantsToPlay && !_recovering && _target == null) {
        final remaining = max(0, status.length - status.cursor);
        final target = min(remaining, _cushionBytesFor(status.length));
        final waited = DateTime.now().difference(_rebufferSince ?? DateTime.now());
        final minEscape = min(remaining, _minCushionBytes);
        final ready = status.bufferedAhead >= target ||
            status.bufferedEnd >= status.length ||
            (waited >= _maxRebufferHold && status.bufferedAhead >= minEscape);
        if (ready) {
          _rebuffering = false;
          _rebufferSince = null;
          final player = _player;
          if (player != null && !_gone && _wantsToPlay) {
            await player.play();
          }
          _tell();
          return;
        }
        // Never spin silently forever if a paused player ran dry and no bytes arrive within the
        // rebuffer hold window: escalate into recovery (or surface the error screen).
        if (waited >= _maxRebufferHold) {
          unawaited(DebugLog.line(
              'playback rebuffer stalled after ${waited.inSeconds}s (ahead=${status.bufferedAhead}); recovering'));
          _rebuffering = false;
          _rebufferSince = null;
          unawaited(_handleFailure());
          return;
        }
      }

      if (changed) _tell();
    } finally {
      _pollingInFlight = false;
    }
  }

  int _cushionBytesFor(int totalBytes) {
    final seconds = length.inSeconds;
    if (seconds <= 0 || totalBytes <= 0) return 2 * 1024 * 1024;
    final bytesPerSecond = totalBytes ~/ max(1, seconds);
    return (bytesPerSecond * _targetCushionSeconds).clamp(_minCushionBytes, _maxCushionBytes);
  }

  /// Attempts to ride out a dropped connection by re-warming the stream and reopening the player
  /// at [_lastPosition] before giving up and showing an error screen.
  Future<void> _handleFailure() async {
    if (_gone || _problem != null || _recovering) return;
    final failedPlayer = _player;
    HavenException? trouble;
    try {
      trouble = await file.trouble();
    } on Exception {
      // Fall back to player state.
    }

    if (_gone || _problem != null || _recovering || failedPlayer != _player) return;
    final transient = trouble == null ||
        trouble.code == HavenErrorCode.network ||
        trouble.code == HavenErrorCode.rateLimited ||
        trouble.code == HavenErrorCode.pieceUnavailable;
    unawaited(DebugLog.line(
        'playback failure trouble=${trouble?.code} ${trouble?.detail} transient=$transient '
        'attempts=$_recoverAttempts everReady=$_everReady'));

    if (_everReady && transient && _recoverAttempts < _maxAutoRecovers) {
      await _recover();
      return;
    }
    await _fail(trouble);
  }

  Future<void> _recover() async {
    _seeking?.cancel();
    _recovering = true;
    _rebuffering = false;
    _rebufferSince = null;
    final resumeAt = _target ?? _lastPosition;
    _tell();

    final previous = _player;
    _player = null;
    _ready = false;
    previous?.removeListener(_onPlayer);
    try {
      await previous?.dispose();
    } on Exception {
      // Replaced below.
    }

    while (!_gone && _recoverAttempts < _maxAutoRecovers) {
      final attempt = _recoverAttempts++;
      final waitMs = 1500 * (1 << attempt);
      await Future<void>.delayed(Duration(milliseconds: waitMs));
      if (_gone) return;
      try {
        await file.warmup(minBytes: _minCushionBytes).timeout(const Duration(seconds: 25));
        if (_gone) return;
        unawaited(DebugLog.line('playback recover attempt=$_recoverAttempts warmed at $resumeAt'));
        await _open(resumeFrom: resumeAt);
        return;
      } on Object catch (error) {
        unawaited(DebugLog.line('playback recover attempt=$_recoverAttempts failed: $error'));
        // Next recovery round, if any remain.
      }
    }

    if (_gone) return;
    _recovering = false;
    HavenException? trouble;
    try {
      trouble = await file.trouble();
    } on Exception {
      // General words below.
    }
    await _fail(trouble);
  }

  /// The player only knows that it stopped. The reason, if there is a better one, is on our side.
  Future<void> _fail([HavenException? knownTrouble]) async {
    if (_gone || _problem != null) return;
    _rebuffering = false;
    _recovering = false;
    _problem = knownTrouble == null ? playerWords : errorWords(knownTrouble);
    if (knownTrouble == null) {
      try {
        final trouble = await file.trouble();
        if (trouble != null) _problem = errorWords(trouble);
      } on Exception {
        // The general words will do.
      }
    }
    if (!_gone) await _save();
    _tell();
  }

  /// Called when the viewer chooses "Try again" after a prolonged outage.
  void retry() {
    if (_gone || _problem == null) return;
    final resumeAt = _target ?? _lastPosition;
    _seeking?.cancel();
    final previous = _player;
    _player = null;
    _ready = false;
    _ended = false;
    _problem = null;
    _rebuffering = false;
    _recovering = false;
    _recoverAttempts = 0;
    _wantsToPlay = true;
    _tell();
    previous?.removeListener(_onPlayer);
    unawaited(Future(() async {
      try {
        await previous?.dispose();
      } on Exception {
        // Ignored before reopening.
      }
      if (!_gone) await _open(resumeFrom: resumeAt);
    }));
  }

  void toggle() => isPlaying ? pause() : play();

  void play() {
    if (_ended || _problem != null) return;
    _wantsToPlay = true;
    if (_recovering) {
      _tell();
      return;
    }
    if (_rebuffering) {
      unawaited(_pollBuffer());
      return;
    }
    if (!_ready) return;
    unawaited(_player!.play());
    _tell();
  }

  void pause() {
    _wantsToPlay = false;
    final wasHolding = _rebuffering;
    _rebuffering = false;
    _rebufferSince = null;
    if (_ready && (_player?.value.isPlaying ?? false)) {
      unawaited(_player!.pause());
    }
    if (_ready || wasHolding) {
      unawaited(_save());
      _tell();
    }
  }

  void seekBy(Duration by) => seekTo(position + by);

  static Duration destinationFor(Duration to, Duration length) {
    // Stops just short of the end: overshooting must not count as having finished.
    final last = length - const Duration(seconds: 2);
    return to < Duration.zero || last < Duration.zero ? Duration.zero : (to > last ? last : to);
  }

  void seekTo(Duration to) {
    if ((!_ready && !_recovering) || _ended || length <= Duration.zero) return;
    _target = destinationFor(to, length);
    _lastPosition = _target!;
    _buffered = 0;
    _rebuffering = false;
    _rebufferSince = null;
    if (!_recovering) _scheduleSeek();
    _tell();
  }

  void _scheduleSeek() {
    _seeking?.cancel();
    _seeking = Timer(_settle, () => unawaited(_seek()));
  }

  Future<void> _seek() async {
    final target = _target;
    final player = _player;
    if (target == null || _gone || player == null) return;
    try {
      await player.seekTo(target);
      if (_wantsToPlay && !_gone && player == _player && !player.value.isPlaying) {
        await player.play();
      }
    } on Exception {
      // It carries on from where it was.
    }
    // Another seek may have begun meanwhile.
    if (_gone || player != _player) return;
    if (_target == target) _target = null;
    unawaited(_pollBuffer());
    _tell();
  }

  Future<void> _save() => places.save(file.item.id, position, length);

  void _tell() {
    if (!_gone) notifyListeners();
  }

  @override
  void dispose() {
    if (_ready || _everReady) unawaited(_save());
    _gone = true;
    _saving?.cancel();
    _polling?.cancel();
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
