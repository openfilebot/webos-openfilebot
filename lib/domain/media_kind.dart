/// The sections of the app. Everything Haven stores falls into exactly one.
enum MediaKind { video, audio, image, document, other }

enum DocumentFormat { pdf, markdown, text }

/// `mime` in the index is a number; see ARKIV_FORMAT "MIME enum". Append only, never renumber.
const _mimeByCode = <int, String>{
  1: 'video/mp4',
  2: 'video/webm',
  3: 'video/quicktime',
  4: 'audio/mpeg',
  5: 'audio/wav',
  6: 'audio/ogg',
  7: 'image/png',
  8: 'image/jpeg',
  9: 'image/webp',
  10: 'image/gif',
  11: 'image/svg+xml',
  12: 'text/plain',
  13: 'text/markdown',
  14: 'application/pdf',
};

const _mimeByExtension = <String, String>{
  'mp4': 'video/mp4',
  'm4v': 'video/mp4',
  'webm': 'video/webm',
  'mkv': 'video/x-matroska',
  'mov': 'video/quicktime',
  'avi': 'video/x-msvideo',
  'mp3': 'audio/mpeg',
  'flac': 'audio/flac',
  'ogg': 'audio/ogg',
  'oga': 'audio/ogg',
  'opus': 'audio/ogg',
  'wav': 'audio/wav',
  'm4a': 'audio/mp4',
  'aac': 'audio/aac',
  'png': 'image/png',
  'jpg': 'image/jpeg',
  'jpeg': 'image/jpeg',
  'webp': 'image/webp',
  'gif': 'image/gif',
  'svg': 'image/svg+xml',
  'bmp': 'image/bmp',
  'heic': 'image/heic',
  'heif': 'image/heif',
  'pdf': 'application/pdf',
  'md': 'text/markdown',
  'markdown': 'text/markdown',
  'txt': 'text/plain',
};

final _mimePattern = RegExp(r'^[a-z0-9][a-z0-9.+-]*/[a-z0-9][a-z0-9.+-]*$');

/// The type to use for a record: the index's code, then its MIME text, then the file extension.
String? resolveMime({Object? code, Object? contentType, String? fileName}) {
  if (code is int && _mimeByCode.containsKey(code)) return _mimeByCode[code];
  if (contentType is String) {
    final bare = contentType.split(';').first.trim().toLowerCase();
    if (_mimePattern.hasMatch(bare)) return bare;
  }
  return mimeFromFileName(fileName);
}

String? mimeFromFileName(String? name) {
  if (name == null) return null;
  final path = name.split(RegExp('[?#]')).first;
  final dot = path.lastIndexOf('.');
  if (dot < 0 || dot == path.length - 1) return null;
  return _mimeByExtension[path.substring(dot + 1).toLowerCase()];
}

/// [group] is the record's `grp`, used only when the type itself is unknown.
MediaKind kindOf(String? mime, {String? group}) {
  if (mime != null) {
    if (mime.startsWith('video/')) return MediaKind.video;
    if (mime.startsWith('audio/')) return MediaKind.audio;
    if (mime.startsWith('image/')) return MediaKind.image;
    if (documentFormatOf(mime) != null) return MediaKind.document;
    return MediaKind.other;
  }
  return switch (group) {
    'haven.audio.full' => MediaKind.audio,
    'haven.image.full' => MediaKind.image,
    'haven.text.full' => MediaKind.document,
    'haven.video.full' || 'haven.video.drip.part' => MediaKind.video,
    _ => MediaKind.other,
  };
}

DocumentFormat? documentFormatOf(String? mime) => switch (mime) {
      'application/pdf' => DocumentFormat.pdf,
      'text/markdown' => DocumentFormat.markdown,
      'text/plain' => DocumentFormat.text,
      _ => null,
    };
