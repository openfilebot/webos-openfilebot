/// A piece of text with one style.
typedef MarkdownSpan = ({String text, bool bold, bool italic, bool code});

sealed class MarkdownBlock {
  const MarkdownBlock();
}

final class HeadingBlock extends MarkdownBlock {
  const HeadingBlock(this.level, this.spans);
  final int level;
  final List<MarkdownSpan> spans;
}

final class ParagraphBlock extends MarkdownBlock {
  const ParagraphBlock(this.spans);
  final List<MarkdownSpan> spans;
}

final class ListItemBlock extends MarkdownBlock {
  const ListItemBlock({required this.marker, required this.depth, required this.spans});
  final String marker;
  final int depth;
  final List<MarkdownSpan> spans;
}

final class QuoteBlock extends MarkdownBlock {
  const QuoteBlock(this.spans);
  final List<MarkdownSpan> spans;
}

/// Code and tables: shown exactly as written, in letters of equal width.
final class LiteralBlock extends MarkdownBlock {
  const LiteralBlock(this.text);
  final String text;
}

final class RuleBlock extends MarkdownBlock {
  const RuleBlock();
}

/// Reads the Markdown people write in practice, for reading on a TV.
///
/// Links keep their text and lose their address, since there is no browser to follow them with.
/// Pictures become their description: fetching one would tell its host who is reading.
List<MarkdownBlock> parseMarkdown(String source) {
  final lines = source.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n');
  final blocks = <MarkdownBlock>[];
  final paragraph = <String>[];
  final quote = <String>[];

  void endText() {
    if (paragraph.isNotEmpty) blocks.add(ParagraphBlock(parseSpans(_joined(paragraph))));
    if (quote.isNotEmpty) blocks.add(QuoteBlock(parseSpans(_joined(quote))));
    paragraph.clear();
    quote.clear();
  }

  for (var i = _afterFrontMatter(lines); i < lines.length; i++) {
    final line = lines[i];
    final trimmed = line.trim();

    if (trimmed.isEmpty) {
      endText();
      continue;
    }

    final fence = _fence.firstMatch(line);
    if (fence != null) {
      endText();
      final mark = fence.group(1)!;
      final body = <String>[];
      while (++i < lines.length) {
        final end = lines[i].trim();
        if (end.startsWith(mark) && end.replaceAll(mark[0], '').isEmpty) break;
        body.add(lines[i]);
      }
      blocks.add(LiteralBlock(body.join('\n')));
      continue;
    }

    // A line of dashes under text makes that text a heading, so this comes before rules.
    if (paragraph.isNotEmpty && _underline.hasMatch(trimmed)) {
      final spans = parseSpans(_joined(paragraph));
      paragraph.clear();
      blocks.add(HeadingBlock(trimmed.startsWith('=') ? 1 : 2, spans));
      continue;
    }

    final heading = _heading.firstMatch(trimmed);
    if (heading != null) {
      endText();
      blocks.add(HeadingBlock(heading.group(1)!.length, parseSpans(heading.group(2)!)));
      continue;
    }

    if (_isRule(trimmed)) {
      endText();
      blocks.add(const RuleBlock());
      continue;
    }

    if (trimmed.startsWith('>')) {
      if (paragraph.isNotEmpty) endText();
      quote.add(trimmed.replaceFirst(RegExp(r'^(> ?)+'), ''));
      continue;
    }

    final item = _item.firstMatch(line);
    if (item != null) {
      endText();
      final indent = item.group(1)!.replaceAll('\t', '    ').length;
      final mark = item.group(2)!;
      final text = [item.group(3)!];
      // Lines that carry on the same item, until something else begins.
      while (i + 1 < lines.length && _carriesOn(lines[i + 1])) {
        text.add(lines[++i].trim());
      }
      blocks.add(ListItemBlock(
        marker: '-*+'.contains(mark) ? '•' : mark.replaceFirst(')', '.'),
        depth: (indent ~/ 2).clamp(0, 4),
        spans: parseSpans(_joined(text)),
      ));
      continue;
    }

    if (trimmed.startsWith('|') || (i + 1 < lines.length && _tableRule.hasMatch(lines[i + 1].trim()))) {
      endText();
      final rows = [trimmed];
      while (i + 1 < lines.length && lines[i + 1].contains('|') && lines[i + 1].trim().isNotEmpty) {
        rows.add(lines[++i].trim());
      }
      blocks.add(LiteralBlock(_table(rows)));
      continue;
    }

    if (quote.isNotEmpty) {
      quote.add(trimmed); // Markdown lets a quotation run on without its marks.
    } else {
      paragraph.add(line.trimLeft());
    }
  }
  endText();
  return blocks;
}

final _fence = RegExp(r'^\s{0,3}(`{3,}|~{3,})');
final _heading = RegExp(r'^(#{1,6})\s+(.*?)\s*#*$');
final _underline = RegExp(r'^(=+|-+)$');
final _item = RegExp(r'^(\s*)([-*+]|\d{1,9}[.)])\s+(.*)$');
final _tableRule = RegExp(r'^\|?\s*:?-{3,}:?\s*(\|\s*:?-{3,}:?\s*)+\|?$');

bool _isRule(String line) {
  final marks = line.replaceAll(' ', '');
  return marks.length >= 3 && '-*_'.contains(marks[0]) && marks.replaceAll(marks[0], '').isEmpty;
}

bool _carriesOn(String line) {
  final trimmed = line.trim();
  return trimmed.isNotEmpty &&
      !_item.hasMatch(line) &&
      !_heading.hasMatch(trimmed) &&
      !_fence.hasMatch(line) &&
      !_isRule(trimmed) &&
      !trimmed.startsWith('>');
}

/// Two spaces or a backslash at the end of a line mean a real line break.
String _joined(List<String> lines) {
  final out = StringBuffer();
  for (final (index, line) in lines.indexed) {
    final breaks = line.endsWith('  ') || line.endsWith(r'\');
    out.write(line.endsWith(r'\') ? line.substring(0, line.length - 1) : line.trimRight());
    if (index < lines.length - 1) out.write(breaks ? '\n' : ' ');
  }
  return out.toString();
}

/// Settings some tools keep between two `---` lines at the very top.
int _afterFrontMatter(List<String> lines) {
  if (lines.first.trim() != '---') return 0;
  for (var i = 1; i < lines.length && i < 100; i++) {
    if (lines[i].trim() == '---') return i + 1;
  }
  return 0;
}

/// Lines up a table's columns.
String _table(List<String> rows) {
  final cells = [
    for (final row in rows)
      if (!_tableRule.hasMatch(row))
        [
          for (final cell in row.replaceAll(RegExp(r'^\||\|$'), '').split('|'))
            parseSpans(cell.trim()).map((span) => span.text).join(),
        ],
  ];
  final widths = <int>[];
  for (final row in cells) {
    for (final (column, cell) in row.indexed) {
      if (column == widths.length) widths.add(0);
      if (cell.length > widths[column]) widths[column] = cell.length;
    }
  }
  return [
    for (final row in cells)
      [for (final (column, cell) in row.indexed) cell.padRight(widths[column])]
          .join('   ')
          .trimRight(),
  ].join('\n');
}

/// Bold, italic and code within a line. Marks without a partner are kept as they are.
List<MarkdownSpan> parseSpans(String text) {
  final out = <MarkdownSpan>[];
  final plain = StringBuffer();
  var bold = false;
  var italic = false;

  void end() {
    if (plain.isEmpty) return;
    out.add((text: plain.toString(), bold: bold, italic: italic, code: false));
    plain.clear();
  }

  for (var i = 0; i < text.length;) {
    final letter = text[i];
    if (letter == r'\' && i + 1 < text.length && _escapable.contains(text[i + 1])) {
      plain.write(text[i + 1]);
      i += 2;
      continue;
    }
    if (letter == '`') {
      final close = text.indexOf('`', i + 1);
      if (close > i + 1) {
        end();
        out.add((text: text.substring(i + 1, close), bold: bold, italic: italic, code: true));
        i = close + 1;
        continue;
      }
    }
    if (letter == '[' || (letter == '!' && text.startsWith('![', i))) {
      final link = _link.matchAsPrefix(text, i);
      if (link != null) {
        final words = link.group(2)!;
        if (link.group(1)!.isNotEmpty) {
          plain.write(words.isEmpty ? '[picture]' : '[picture: $words]');
        } else {
          end();
          for (final span in parseSpans(words)) {
            out.add((
              text: span.text,
              bold: bold || span.bold,
              italic: italic || span.italic,
              code: span.code
            ));
          }
        }
        i = link.end;
        continue;
      }
    }
    if (letter == '<') {
      final address = _address.matchAsPrefix(text, i);
      if (address != null) {
        plain.write(address.group(1));
        i = address.end;
        continue;
      }
    }
    if (letter == '*' || letter == '_') {
      final isDouble = i + 1 < text.length && text[i + 1] == letter;
      final mark = isDouble ? letter * 2 : letter;
      final isOn = isDouble ? bold : italic;
      final after = i + mark.length;
      final spaceAfter = after >= text.length || text[after] == ' ';
      final spaceBefore = i == 0 || text[i - 1] == ' ';
      // An underscore inside a word, as in file_name, is only an underscore.
      final insideWord = letter == '_' && !spaceBefore && !spaceAfter && _isLetter(text[after]) &&
          _isLetter(text[i - 1]);
      final opens = !isOn && !spaceAfter && !insideWord && text.indexOf(mark, after) > after;
      if (opens || (isOn && !spaceBefore && !insideWord)) {
        end();
        isDouble ? bold = !bold : italic = !italic;
        i = after;
        continue;
      }
    }
    plain.write(letter);
    i++;
  }
  end();
  return out;
}

const _escapable = r'\`*_{}[]()#+-.!|>~<';
final _link = RegExp(r'(!?)\[([^\]]*)\](?:\([^)\s]*(?:\s+"[^"]*")?\)|\[[^\]]*\])');
final _address = RegExp(r'<((?:https?://|mailto:)[^>\s]+)>');
final _letterPattern = RegExp(r'[\p{L}\p{N}]', unicode: true);

bool _isLetter(String text) => _letterPattern.hasMatch(text);
