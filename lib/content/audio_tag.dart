import 'dart:convert';
import 'dart:typed_data';

import '../core/errors.dart';
import 'byte_source.dart';

typedef AudioChapter = ({Duration start, String title});

/// Track list and cover from an MP3's ID3 tag.
///
/// Haven's publishing tools join an album into one file and store the tracks as ID3 chapters. This
/// follows `haven-dapp-main/src/lib/id3-chapters.ts`, except that the extended header is measured as
/// the ID3 specification says; that file has versions 2.3 and 2.4 the other way round. A missing or
/// damaged tag means no tracks, never an error: it must not get in the way of playing.
final class AudioTag {
  const AudioTag({this.chapters = const [], this.cover});

  final List<AudioChapter> chapters;

  /// Encoded picture bytes, normally JPEG or PNG.
  final Uint8List? cover;

  static const none = AudioTag();
  static const _maxTag = 16 << 20;
  static const _header = 10;

  static Future<AudioTag> read(ByteSource source) async {
    try {
      final total = await source.length();
      if (total < _header) return none;
      final header = await source.read(0, _header);
      if (!_isId3(header)) return none;
      final size = _syncsafe(header, 6);
      if (size > _maxTag || size > total - _header) return none;
      return parse(await source.read(0, _header + size));
    } on HavenException {
      return none;
    }
  }

  static AudioTag parse(Uint8List tag) {
    if (tag.length < _header || !_isId3(tag)) return none;
    final major = tag[3];
    if (major != 3 && major != 4) return none; // v2.2 has no chapters.
    final flags = tag[5];
    final end = _header + _syncsafe(tag, 6);
    var data = Uint8List.sublistView(tag, _header, end < tag.length ? end : tag.length);
    if (flags & 0x80 != 0) data = _deunsync(data);
    if (flags & 0x40 != 0) {
      if (data.length < 4) return none;
      // v2.3 counts only what follows the size field; v2.4 counts the field as well.
      final skip = major == 3 ? _u32(data, 0) + 4 : _syncsafe(data, 0);
      if (skip > data.length) return none;
      data = Uint8List.sublistView(data, skip);
    }

    final chapters = <String, AudioChapter>{};
    List<String>? order;
    Uint8List? cover;
    for (final (:id, :body) in _frames(data, major)) {
      switch (id) {
        case 'CHAP':
          final chapter = _chapter(body, major);
          if (chapter != null) chapters[chapter.$1] = chapter.$2;
        case 'CTOC':
          final entries = _contents(body);
          if (entries != null && entries.isNotEmpty) order ??= entries;
        case 'APIC':
          cover ??= _picture(body);
      }
    }
    return AudioTag(chapters: _inOrder(chapters, order), cover: cover);
  }

  /// The track playing at [position], or -1 when there are none.
  static int chapterAt(List<AudioChapter> chapters, Duration position) {
    var best = chapters.isEmpty ? -1 : 0;
    Duration? bestStart;
    for (final (index, chapter) in chapters.indexed) {
      if (chapter.start <= position && (bestStart == null || chapter.start > bestStart)) {
        best = index;
        bestStart = chapter.start;
      }
    }
    return best;
  }

  /// The author's order first, then anything it left out, by start time.
  static List<AudioChapter> _inOrder(Map<String, AudioChapter> chapters, List<String>? order) {
    final listed = {...?order?.where(chapters.containsKey)};
    final rest = [
      for (final MapEntry(:key, :value) in chapters.entries)
        if (!listed.contains(key)) value,
    ]..sort((a, b) => a.start.compareTo(b.start));
    return [for (final id in listed) chapters[id]!, ...rest];
  }

  static Iterable<({String id, Uint8List body})> _frames(Uint8List data, int major) sync* {
    for (var at = 0; at + _header <= data.length;) {
      if (data[at] == 0) return; // Padding fills the rest.
      final id = latin1.decode(Uint8List.sublistView(data, at, at + 4));
      final size = major == 3 ? _u32(data, at + 4) : _syncsafe(data, at + 4);
      final start = at + _header;
      if (size > data.length - start) return;
      // Compressed or encrypted frames are skipped rather than misread.
      final opaque = data[at + 9] & (major == 3 ? 0xc0 : 0x0c) != 0;
      if (!opaque) yield (id: id, body: Uint8List.sublistView(data, start, start + size));
      at = start + size;
    }
  }

  static (String, AudioChapter)? _chapter(Uint8List body, int major) {
    final id = _text0(body, 0);
    if (id == null || id.end + 16 > body.length) return null;
    var title = '';
    for (final frame in _frames(Uint8List.sublistView(body, id.end + 16), major)) {
      if (frame.id == 'TIT2') {
        title = _string(frame.body).trim();
        break;
      }
    }
    final start = Duration(milliseconds: _u32(body, id.end));
    return (id.text, (start: start, title: title.isEmpty ? id.text : title));
  }

  static List<String>? _contents(Uint8List body) {
    final id = _text0(body, 0);
    if (id == null || id.end + 2 > body.length) return null;
    final count = body[id.end + 1];
    var at = id.end + 2;
    final out = <String>[];
    for (var i = 0; i < count; i++) {
      final entry = _text0(body, at);
      if (entry == null) return null;
      out.add(entry.text);
      at = entry.end;
    }
    return out;
  }

  static Uint8List? _picture(Uint8List body) {
    if (body.length < 4) return null;
    final wide = body[0] == 1 || body[0] == 2;
    final mime = _text0(body, 1);
    if (mime == null || mime.text.isEmpty) return null;
    var at = mime.end + 1; // Past the picture-type byte.
    if (wide) {
      while (at + 1 < body.length && (body[at] != 0 || body[at + 1] != 0)) {
        at += 2;
      }
      at += 2;
    } else {
      while (at < body.length && body[at] != 0) {
        at++;
      }
      at++;
    }
    return at < body.length ? Uint8List.fromList(Uint8List.sublistView(body, at)) : null;
  }

  static ({String text, int end})? _text0(Uint8List data, int from) {
    if (from >= data.length) return null;
    final end = data.indexOf(0, from);
    if (end < 0) return null;
    return (text: latin1.decode(Uint8List.sublistView(data, from, end)), end: end + 1);
  }

  /// One encoding byte, then the text. UTF-16 without a byte-order mark is read as little-endian,
  /// which is what writers that forget the mark produce.
  static String _string(Uint8List data) {
    if (data.isEmpty) return '';
    final raw = Uint8List.sublistView(data, 1);
    final String text;
    switch (data[0]) {
      case 1 || 2:
        final view = ByteData.sublistView(raw);
        final hasMark = raw.length >= 2 &&
            ((raw[0] == 0xff && raw[1] == 0xfe) || (raw[0] == 0xfe && raw[1] == 0xff));
        final big = hasMark ? raw[0] == 0xfe : data[0] == 2;
        text = String.fromCharCodes([
          for (var at = hasMark ? 2 : 0; at + 1 < raw.length; at += 2)
            view.getUint16(at, big ? Endian.big : Endian.little),
        ]);
      case 3:
        text = utf8.decode(raw, allowMalformed: true);
      default:
        text = latin1.decode(raw);
    }
    return text.replaceAll('\u0000', '');
  }

  static bool _isId3(Uint8List data) => data[0] == 0x49 && data[1] == 0x44 && data[2] == 0x33;

  static Uint8List _deunsync(Uint8List data) {
    final out = BytesBuilder();
    for (var at = 0; at < data.length; at++) {
      out.addByte(data[at]);
      if (data[at] == 0xff && at + 1 < data.length && data[at + 1] == 0) at++;
    }
    return out.takeBytes();
  }

  static int _u32(Uint8List data, int at) => ByteData.sublistView(data).getUint32(at);

  static int _syncsafe(Uint8List data, int at) =>
      (data[at] & 127) << 21 |
      (data[at + 1] & 127) << 14 |
      (data[at + 2] & 127) << 7 |
      (data[at + 3] & 127);
}
