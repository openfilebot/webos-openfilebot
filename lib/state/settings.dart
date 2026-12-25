
import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart';

import '../core/bytes.dart';
import '../core/errors.dart';
import '../storage/sealed_store.dart';

enum PinAnswer { right, wrong, wait }

/// Choices kept on this TV, and the PIN lock.
///
/// The index does not mark adult content, so the app cannot lock single items. The PIN therefore
/// covers the whole app.
final class Settings extends ChangeNotifier {
  Settings(this._store, {DateTime Function()? now}) : _now = now ?? DateTime.now;

  final DocumentStore _store;
  final DateTime Function() _now;

  static const _document = 'settings';
  static const _triesAllowed = 5;
  static const _wait = Duration(seconds: 60);
  static const _rounds = 20000;
  static const textSizes = 3;

  bool _remembersPlaces = true;
  int _textSize = 1;
  Uint8List? _salt;
  Uint8List? _seal;
  int _wrongTries = 0;
  DateTime? _waitUntil;
  bool _locked = false;

  bool get remembersPlaces => _remembersPlaces;

  /// 0, 1 or 2, from small to large.
  int get textSize => _textSize;
  bool get hasPin => _seal != null;
  bool get isLocked => _locked;

  /// How long until another PIN may be tried.
  Duration get waitLeft {
    final left = _waitUntil?.difference(_now()) ?? Duration.zero;
    return left.isNegative ? Duration.zero : left;
  }

  Future<void> load() async {
    if (await _store.read(_document) case final Map<String, Object?> saved) {
      _remembersPlaces = saved['remembersPlaces'] != false;
      if (saved['textSize'] case final int size when size >= 0 && size < textSizes) {
        _textSize = size;
      }
      if (saved case {'salt': final String salt, 'seal': final String seal}) {
        _salt = tryFromHex(salt);
        _seal = tryFromHex(seal);
      }
      if (saved['wrongTries'] case final int tries) _wrongTries = tries;
      if (saved['waitUntil'] case final int until) {
        _waitUntil = DateTime.fromMillisecondsSinceEpoch(until);
      }
    }
    _locked = hasPin;
    notifyListeners();
  }

  Future<void> setRemembersPlaces(bool value) {
    _remembersPlaces = value;
    return _changed();
  }

  Future<void> setTextSize(int value) {
    _textSize = value % textSizes;
    return _changed();
  }

  /// Sets the PIN, or removes it with null.
  Future<void> setPin(String? digits) {
    _salt = digits == null ? null : randomBytes(16);
    _seal = digits == null ? null : _sealOf(digits, _salt!);
    _wrongTries = 0;
    _waitUntil = null;
    return _changed();
  }

  void lock() {
    if (!hasPin || _locked) return;
    _locked = true;
    notifyListeners();
  }

  /// Tries a PIN. After five wrong ones there is a wait, which a restart does not shorten.
  Future<PinAnswer> tryPin(String digits) async {
    if (waitLeft > Duration.zero) return PinAnswer.wait;
    final right = _seal == null || bytesEqual(_sealOf(digits, _salt!), _seal!);
    if (right) {
      _wrongTries = 0;
      _waitUntil = null;
      _locked = false;
    } else if (++_wrongTries >= _triesAllowed) {
      _wrongTries = 0;
      _waitUntil = _now().add(_wait);
    }
    await _changed();
    if (right) return PinAnswer.right;
    return waitLeft > Duration.zero ? PinAnswer.wait : PinAnswer.wrong;
  }

  /// Four digits are few, so each guess is made slow. The result is also stored encrypted.
  static Uint8List _sealOf(String digits, Uint8List salt) {
    var value = concatBytes([salt, utf8Bytes(digits)]);
    for (var i = 0; i < _rounds; i++) {
      value = Uint8List.fromList(sha256.convert(value).bytes);
    }
    return value;
  }

  Future<void> _changed() async {
    notifyListeners();
    try {
      await _store.write(_document, {
        'remembersPlaces': _remembersPlaces,
        'textSize': _textSize,
        if (_salt != null) 'salt': toHex(_salt!),
        if (_seal != null) 'seal': toHex(_seal!),
        'wrongTries': _wrongTries,
        if (_waitUntil != null) 'waitUntil': _waitUntil!.millisecondsSinceEpoch,
      });
    } on HavenException {
      // Still in force until the app closes. A full disk must not stop anyone using the app.
    }
  }
}

/// Where something was left.
final class SavedPlace {
  const SavedPlace({required this.at, required this.length, required this.savedAt});

  final Duration at;
  final Duration length;
  final DateTime savedAt;
}

/// Where films and albums were left. Kept on this TV and never sent anywhere.
final class SavedPlaces extends ChangeNotifier {
  SavedPlaces(this._store, this._settings);

  final DocumentStore _store;
  final Settings _settings;

  static const _document = 'places';
  static const _most = 200;

  /// Too near the start to be worth asking about, or so near the end that it was finished.
  static const _earliest = Duration(seconds: 30);
  static const _finishedAt = 0.96;

  final _places = <String, SavedPlace>{};

  bool get isEmpty => _places.isEmpty;

  Future<void> load() async {
    if (await _store.read(_document) case final Map<String, Object?> saved) {
      saved.forEach((id, value) {
        if (value case [final int at, final int length, final int savedAt]) {
          _places[id] = SavedPlace(
            at: Duration(milliseconds: at),
            length: Duration(milliseconds: length),
            savedAt: DateTime.fromMillisecondsSinceEpoch(savedAt),
          );
        }
      });
    }
  }

  SavedPlace? of(String id) => _settings.remembersPlaces ? _places[id] : null;

  /// Called now and then while playing, and when leaving.
  Future<void> save(String id, Duration at, Duration length) async {
    if (!_settings.remembersPlaces || length <= Duration.zero) return;
    if (at < _earliest || at.inMilliseconds > length.inMilliseconds * _finishedAt) {
      if (_places.remove(id) == null) return;
    } else {
      _places[id] = SavedPlace(at: at, length: length, savedAt: DateTime.now());
      if (_places.length > _most) {
        final oldest = _places.entries.reduce(
            (a, b) => a.value.savedAt.isBefore(b.value.savedAt) ? a : b);
        _places.remove(oldest.key);
      }
    }
    notifyListeners();
    await _write();
  }

  Future<void> forgetAll() async {
    _places.clear();
    notifyListeners();
    try {
      await _store.delete(_document);
    } on HavenException {
      await _write(); // An empty list hides them just as well.
    }
  }

  Future<void> _write() async {
    try {
      await _store.write(_document, {
        for (final MapEntry(:key, :value) in _places.entries)
          key: [
            value.at.inMilliseconds,
            value.length.inMilliseconds,
            value.savedAt.millisecondsSinceEpoch,
          ],
      });
    } on HavenException {
      // Losing a saved place is not worth interrupting a film for.
    }
  }
}
