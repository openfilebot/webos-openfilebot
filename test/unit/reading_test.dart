import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:haven_lgtv_openfilebot/content/audio_tag.dart';
import 'package:haven_lgtv_openfilebot/core/markdown.dart';
import 'package:haven_lgtv_openfilebot/screens/viewers/text_viewer.dart';

void main() {
  group('album tracks', () {
    List<int> u32(int value) => [value >> 24 & 255, value >> 16 & 255, value >> 8 & 255, value & 255];
    List<int> frame(String id, List<int> body) =>
        [...ascii.encode(id), ...u32(body.length), 0, 0, ...body];
    List<int> chapter(String id, int start, String title) => frame('CHAP', [
          ...ascii.encode(id), 0, //
          ...u32(start), ...u32(0), ...u32(0), ...u32(0),
          ...frame('TIT2', [3, ...utf8.encode(title)]),
        ]);
    Uint8List tag(List<int> frames) => Uint8List.fromList([
          ...ascii.encode('ID3'), 3, 0, 0, //
          0, 0, frames.length >> 7 & 127, frames.length & 127,
          ...frames,
        ]);

    test('come in the order the album gives, with the cover', () {
      final read = AudioTag.parse(tag([
        ...chapter('a', 0, 'Dusk'),
        ...chapter('b', 60000, 'Dawn'),
        ...frame('CTOC', [...ascii.encode('toc'), 0, 3, 2, 0x62, 0, 0x61, 0]),
        ...frame('APIC', [0, ...ascii.encode('image/png'), 0, 3, 0, 9, 8, 7]),
      ]));
      expect([for (final track in read.chapters) track.title], ['Dawn', 'Dusk']);
      expect(read.cover, [9, 8, 7]);
      expect(AudioTag.chapterAt(read.chapters, const Duration(seconds: 59)), 1);
      expect(AudioTag.chapterAt(read.chapters, const Duration(seconds: 60)), 0);
    });

    test('damage means no tracks, not a failure', () {
      expect(AudioTag.parse(Uint8List(3)).chapters, isEmpty);
      final whole = tag(chapter('a', 0, 'Dusk'));
      for (var length = 0; length < whole.length; length++) {
        AudioTag.parse(Uint8List.sublistView(whole, 0, length));
      }
      expect(AudioTag.chapterAt(const [], Duration.zero), -1);
    });
  });

  group('Markdown', () {
    String plain(List<MarkdownSpan> spans) => spans.map((span) => span.text).join();

    test('blocks', () {
      final blocks = parseMarkdown('''
---
tool: setting
---
# Title #

First line
second line

Under
---

- one
  goes on
  1. inner
> quoted
> more

```dart
a | b
```

| A | Bee |
|---|-----|
| 1 | 2 |

***
''');
      expect(blocks.map((block) => block.runtimeType), [
        HeadingBlock,
        ParagraphBlock,
        HeadingBlock,
        ListItemBlock,
        ListItemBlock,
        QuoteBlock,
        LiteralBlock,
        LiteralBlock,
        RuleBlock,
      ]);
      expect(plain((blocks[0] as HeadingBlock).spans), 'Title');
      expect(plain((blocks[1] as ParagraphBlock).spans), 'First line second line');
      expect((blocks[2] as HeadingBlock).level, 2);
      expect(plain((blocks[3] as ListItemBlock).spans), 'one goes on');
      expect((blocks[4] as ListItemBlock).marker, '1.');
      expect((blocks[6] as LiteralBlock).text, 'a | b');
      expect((blocks[7] as LiteralBlock).text, 'A   Bee\n1   2');
    });

    test('styles within a line', () {
      final spans = parseSpans('a **b** _c_ `d*` file_name_here 2 * 3 [e](http://x) ![f](y)');
      expect(plain(spans), 'a b c d* file_name_here 2 * 3 e [picture: f]');
      expect(spans.firstWhere((span) => span.text == 'b').bold, isTrue);
      expect(spans.firstWhere((span) => span.text == 'c').italic, isTrue);
      expect(spans.firstWhere((span) => span.text == 'd*').code, isTrue);
    });
  });

  test('text in either encoding is read, and long lines are cut', () {
    expect(decodeText(Uint8List.fromList([0xef, 0xbb, 0xbf, ...utf8.encode('é')])), 'é');
    expect(decodeText(Uint8List.fromList([0xff, 0xfe, 0xe9, 0x00])), 'é');
    expect(plainBlocks(''), isEmpty);
    final blocks = plainBlocks('x' * 100000).cast<ParagraphBlock>();
    expect(blocks.length, greaterThan(1));
    final whole = blocks.map((block) => block.spans.single.text).join().replaceAll('\n', '');
    expect(whole.length, 100000);
  });
}
