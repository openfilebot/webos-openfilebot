import 'package:flutter/services.dart';

/// The remote's buttons, whatever a particular remote or keyboard calls them.
enum RemoteKey {
  up,
  down,
  left,
  right,
  ok,
  back,
  play,
  pause,
  playPause,
  stop,
  forward,
  rewind,
  next,
  previous;

  static final _keys = {
    LogicalKeyboardKey.arrowUp: up,
    LogicalKeyboardKey.arrowDown: down,
    LogicalKeyboardKey.arrowLeft: left,
    LogicalKeyboardKey.arrowRight: right,
    LogicalKeyboardKey.enter: ok,
    LogicalKeyboardKey.numpadEnter: ok,
    LogicalKeyboardKey.select: ok,
    LogicalKeyboardKey.gameButtonA: ok,
    LogicalKeyboardKey.goBack: back,
    LogicalKeyboardKey.browserBack: back,
    LogicalKeyboardKey.escape: back,
    LogicalKeyboardKey.mediaPlay: play,
    LogicalKeyboardKey.mediaPause: pause,
    LogicalKeyboardKey.mediaPlayPause: playPause,
    LogicalKeyboardKey.mediaStop: stop,
    LogicalKeyboardKey.mediaFastForward: forward,
    LogicalKeyboardKey.mediaRewind: rewind,
    LogicalKeyboardKey.mediaTrackNext: next,
    LogicalKeyboardKey.mediaTrackPrevious: previous,
  };

  /// Null for a button this app does not use, which must then do nothing.
  static RemoteKey? of(KeyEvent event) => _keys[event.logicalKey];
}

final _digits = {
  LogicalKeyboardKey.digit0: 0,
  LogicalKeyboardKey.digit1: 1,
  LogicalKeyboardKey.digit2: 2,
  LogicalKeyboardKey.digit3: 3,
  LogicalKeyboardKey.digit4: 4,
  LogicalKeyboardKey.digit5: 5,
  LogicalKeyboardKey.digit6: 6,
  LogicalKeyboardKey.digit7: 7,
  LogicalKeyboardKey.digit8: 8,
  LogicalKeyboardKey.digit9: 9,
  LogicalKeyboardKey.numpad0: 0,
  LogicalKeyboardKey.numpad1: 1,
  LogicalKeyboardKey.numpad2: 2,
  LogicalKeyboardKey.numpad3: 3,
  LogicalKeyboardKey.numpad4: 4,
  LogicalKeyboardKey.numpad5: 5,
  LogicalKeyboardKey.numpad6: 6,
  LogicalKeyboardKey.numpad7: 7,
  LogicalKeyboardKey.numpad8: 8,
  LogicalKeyboardKey.numpad9: 9,
};

int? digitOf(KeyEvent event) => _digits[event.logicalKey];

/// Makes a held arrow go faster the longer it is held.
final class HoldPace {
  int _repeats = 0;

  /// How many steps this press or repeat is worth.
  int stepFor(KeyEvent event) {
    _repeats = event is KeyRepeatEvent ? _repeats + 1 : 0;
    if (_repeats < 6) return 1;
    if (_repeats < 18) return 2;
    if (_repeats < 40) return 4;
    return 8;
  }
}
