import 'dart:io';

/// Where the app may write.
///
/// `webos/meta/flutter-conf.json` leaves FLUTTER_HOME blank, which LG's embedder resolves to
/// `<bundle>/appdata`. LG removes that folder with the app, so uninstalling clears everything.
abstract final class AppPaths {
  static Directory? _root;

  static Future<Directory> root() async {
    final known = _root;
    if (known != null) return known;
    final bundle = File(Platform.resolvedExecutable).parent;
    final candidates = [
      Directory('${bundle.path}/appdata/haven'),
      // Desktop runs during development.
      if (Platform.environment['XDG_DATA_HOME'] case final String data)
        Directory('$data/haven-lgtv'),
      if (Platform.environment['HOME'] case final String home)
        Directory('$home/.local/share/haven-lgtv'),
    ];
    Object? lastError;
    for (final candidate in candidates) {
      try {
        await candidate.create(recursive: true);
        final probe = File('${candidate.path}/.write-test');
        await probe.writeAsString('');
        await probe.delete();
        return _root = candidate;
      } on FileSystemException catch (error) {
        lastError = error;
      }
    }
    throw StateError('No writable folder for app data: $lastError');
  }
}
