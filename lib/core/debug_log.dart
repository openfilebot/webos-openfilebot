import 'dart:io';

import '../storage/app_paths.dart';

/// Field debugging: appends timestamped lines to `appdata/haven/debug.log`,
/// which can be pulled over ssh when the TV gives no console. Never throws.
abstract final class DebugLog {
  static File? _file;

  static Future<void> line(String message) async {
    try {
      final file = _file ??= File('${(await AppPaths.root()).path}/debug.log');
      await file.writeAsString('${DateTime.now().toIso8601String()} $message\n',
          mode: FileMode.append, flush: true);
    } on Object {
      // Logging must never break playback.
    }
  }
}
