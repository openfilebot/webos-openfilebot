import 'media_item.dart';
import 'media_kind.dart';

/// The order each section is browsed in. Documents go by title, because people look for one they
/// know. Everything else puts new arrivals first, because records last only weeks.
List<MediaItem> arrange(Iterable<MediaItem> items, MediaKind kind) {
  final chosen = [
    for (final item in items)
      if (item.kind == kind) item,
  ];
  if (kind == MediaKind.document) return chosen..sort(_byTitle);

  // The parts of a premiere stay together, in order, where its newest part belongs.
  final newest = <String, DateTime>{};
  for (final item in chosen) {
    final drip = item.drip;
    final created = item.createdAt;
    if (drip == null || created == null) continue;
    final known = newest[drip.seriesId];
    if (known == null || created.isAfter(known)) newest[drip.seriesId] = created;
  }
  final unknown = DateTime.fromMillisecondsSinceEpoch(0);
  DateTime when(MediaItem item) =>
      (item.drip == null ? item.createdAt : newest[item.drip!.seriesId]) ?? unknown;

  return chosen
    ..sort((a, b) {
      final time = when(b).compareTo(when(a));
      if (time != 0) return time;
      final series = (a.drip?.seriesId ?? '').compareTo(b.drip?.seriesId ?? '');
      if (series != 0) return series;
      final part = (a.drip?.index ?? 0).compareTo(b.drip?.index ?? 0);
      return part != 0 ? part : _byTitle(a, b);
    });
}

int _byTitle(MediaItem a, MediaItem b) {
  final letters = _rank(initialOf(a.title)).compareTo(_rank(initialOf(b.title)));
  if (letters != 0) return letters;
  final titles = fold(a.title).compareTo(fold(b.title));
  return titles != 0 ? titles : a.id.compareTo(b.id);
}

/// Everything that is not a letter gathers under `#`, after Z.
String _rank(String initial) => initial == '#' ? '\uffff' : initial;

/// The heading a title is filed under: its first letter without accents, or `#`.
String initialOf(String title) {
  final plain = fold(title).trimLeft();
  if (plain.isEmpty) return '#';
  final first = String.fromCharCode(plain.runes.first);
  final upper = first.toUpperCase();
  return upper != first ? upper : (first.runes.first > 0x7f ? first : '#');
}

/// Items matching every word of [query], in the title or the maker's name. Titles that begin with
/// the query come first.
List<MediaItem> search(Iterable<MediaItem> items, String query) {
  final plain = fold(query).trim();
  if (plain.isEmpty) return const [];
  final words = plain.split(RegExp(r'\s+'));
  final first = <MediaItem>[];
  final rest = <MediaItem>[];
  for (final item in items) {
    final title = fold(item.title);
    final text = '$title ${fold(item.creator ?? '')}';
    if (!words.every(text.contains)) continue;
    (title.startsWith(plain) ? first : rest).add(item);
  }
  return [...first..sort(_byTitle), ...rest..sort(_byTitle)];
}

const _plain = {
  'àáâãäåāăą': 'a', 'çćĉċč': 'c', 'ďđ': 'd', 'èéêëēĕėęě': 'e', 'ĝğġģ': 'g', 'ĥħ': 'h', //
  'ìíîïĩīĭįı': 'i', 'ĵ': 'j', 'ķ': 'k', 'ĺļľŀł': 'l', 'ñńņňŋ': 'n', 'òóôõöøōŏő': 'o',
  'ŕŗř': 'r', 'śŝşšș': 's', 'ţťŧț': 't', 'ùúûüũūŭůűų': 'u', 'ŵ': 'w', 'ýÿŷ': 'y', 'źżž': 'z',
  'æ': 'ae', 'œ': 'oe', 'ß': 'ss', 'þ': 'th', 'ð': 'd', '’‘': "'",
};

final _folds = {
  for (final MapEntry(key: letters, value: plain) in _plain.entries)
    for (final letter in letters.split('')) letter: plain,
};

/// Lower case without accents, so the 26 letters on the search pad can find "Événement".
String fold(String text) =>
    text.toLowerCase().split('').map((letter) => _folds[letter] ?? letter).join();
