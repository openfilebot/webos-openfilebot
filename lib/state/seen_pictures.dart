import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';

/// Small copies of pictures opened since the app started, so the wall can show them.
///
/// In memory only. Nothing decrypted is written to the TV, and pictures are not fetched just to
/// decorate the wall: that would tell the hosts someone was looking.
final class SeenPictures extends ChangeNotifier {
  static const _most = 60;
  static const _width = 420;

  final _pictures = <String, ui.Image>{};

  ui.Image? of(String id) => _pictures[id];

  Future<void> add(String id, Uint8List bytes) async {
    if (_pictures.containsKey(id)) return;
    try {
      final codec = await ui.instantiateImageCodec(bytes, targetWidth: _width);
      final frame = await codec.getNextFrame();
      codec.dispose();
      if (_pictures.containsKey(id)) {
        frame.image.dispose();
        return;
      }
      _pictures[id] = frame.image;
      if (_pictures.length > _most) {
        // The wall may still be drawing it, so it is left for the collector.
        _pictures.remove(_pictures.keys.first);
      }
      notifyListeners();
    } on Exception {
      // The frame goes on showing the title.
    }
  }

  /// On signing out: these were opened with that wallet's keys.
  void forgetAll() {
    _pictures.clear();
    notifyListeners();
  }
}
