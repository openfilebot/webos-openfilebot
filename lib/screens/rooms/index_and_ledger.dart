import 'package:flutter/widgets.dart';

import '../../app/services.dart';
import '../../core/format.dart';
import '../../domain/arrange.dart';
import '../../domain/media_item.dart';
import '../../remote/item_cursor.dart';
import '../../ui/copy.dart';
import '../../ui/facts.dart';
import '../../ui/following_list.dart';
import '../../ui/look.dart';

/// Rows of an index: either a letter or the item at a place in the list.
typedef IndexRow = ({String? letter, int item});

/// Puts a letter above the first title that begins with it.
List<IndexRow> indexRows(List<MediaItem> items) {
  final rows = <IndexRow>[];
  String? last;
  for (final (index, item) in items.indexed) {
    final letter = initialOf(item.title);
    if (letter != last) rows.add((letter: letter, item: index));
    rows.add((letter: null, item: index));
    last = letter;
  }
  return rows;
}

/// The first title under the previous or next letter. Going back from the middle of a letter stops
/// at its beginning first.
int neighbouringLetter(List<MediaItem> items, int from, int direction) {
  bool begins(int index) =>
      index == 0 || initialOf(items[index].title) != initialOf(items[index - 1].title);
  for (var index = from + direction; index >= 0 && index < items.length; index += direction) {
    if (begins(index)) return index;
  }
  return from;
}

/// Documents: titles from A to Z, beside a sheet about the chosen one.
class DocumentIndex extends StatelessWidget {
  const DocumentIndex({super.key, required this.items, required this.cursor, required this.onOpen});

  final List<MediaItem> items;
  final ItemCursor cursor;
  final void Function(int index) onOpen;

  /// Paper by moonlight. White paper this size would light up the room.
  static const _paper = Color(0xFFB4C5E0);

  @override
  Widget build(BuildContext context) {
    final services = ServicesScope.of(context);
    final rows = indexRows(items);
    return CursorPane(
      cursor: cursor,
      shape: CursorShape.column,
      pageSize: 9,
      autofocus: true,
      onOpen: onOpen,
      onSideways: (direction) =>
          cursor.moveTo(neighbouringLetter(items, cursor.index, direction)),
      labelOf: (index) => items[index].title,
      child: ListenableBuilder(
        listenable: cursor,
        builder: (context, _) {
          final item = items[cursor.lit];
          final current =
              rows.indexWhere((row) => row.letter == null && row.item == cursor.index);
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 1080,
                child: FollowingList(
                  count: rows.length,
                  rowHeight: 84,
                  visibleRows: 10,
                  current: current,
                  builder: (context, row) => switch (rows[row]) {
                    (letter: final letter?, item: _) => _Letter(letter),
                    (letter: null, item: final index) => CursorItem(
                        cursor: cursor,
                        index: index,
                        child: TableRowLine(
                          lit: CursorFocus.of(context).focused && cursor.lit == index,
                          pressed: cursor.isPressed,
                          cells: [
                            (text: items[index].title, width: null),
                            (text: typeName(items[index]), width: 170),
                          ],
                        ),
                      ),
                  },
                ),
              ),
              const SizedBox(width: 5 * Space.unit),
              Expanded(
                child: Container(
                  height: 780,
                  decoration: const BoxDecoration(
                    color: _paper,
                    borderRadius: BorderRadius.only(
                      topLeft: Radius.circular(18), topRight: Radius.circular(66),
                      bottomLeft: Radius.circular(18), bottomRight: Radius.circular(18),
                    ),
                  ),
                  padding: const EdgeInsets.all(4 * Space.unit),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Flexible(
                        child: Text(item.title,
                            maxLines: 4,
                            overflow: TextOverflow.ellipsis,
                            style: Lettering.heading.copyWith(color: Palette.ink)),
                      ),
                      const SizedBox(height: 3 * Space.unit),
                      const ColoredBox(
                          color: Palette.ink, child: SizedBox(width: 120, height: 6)),
                      const SizedBox(height: 3 * Space.unit),
                      FactColumn(
                        item: item,
                        membership: services.membership,
                        signedIn: services.wallet.isSignedIn,
                        color: Palette.ink,
                        softColor: Palette.ink,
                        lines: 1,
                      ),
                    ],
                  ),
                ),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _Letter extends StatelessWidget {
  const _Letter(this.letter);

  final String letter;

  @override
  Widget build(BuildContext context) => Container(
        alignment: Alignment.bottomLeft,
        padding: const EdgeInsets.only(left: 2 * Space.unit, bottom: 6),
        decoration: BoxDecoration(
          border: Border(
              bottom: BorderSide(width: 3, color: Palette.dust.withValues(alpha: 0.5))),
        ),
        child: Text(letter, style: Lettering.heading.copyWith(height: 1)),
      );
}

/// Everything else: a plain table. There is nothing here to enjoy, only something to find.
class Ledger extends StatelessWidget {
  const Ledger({super.key, required this.items, required this.cursor, required this.onOpen});

  final List<MediaItem> items;
  final ItemCursor cursor;
  final void Function(int index) onOpen;

  static const double _type = 260, _size = 200, _date = 360;

  @override
  Widget build(BuildContext context) => CursorPane(
        cursor: cursor,
        shape: CursorShape.column,
        pageSize: 9,
        autofocus: true,
        onOpen: onOpen,
        labelOf: (index) => '${items[index].title}. ${typeName(items[index])}',
        child: Column(
          children: [
            const SizedBox(
              height: 60,
              child: Padding(
                // Lines up with the rows, which leave room for the position bar.
                padding: EdgeInsets.only(right: 2 * Space.unit + 8),
                child: TableRowLine(lit: false, isHeading: true, cells: [
                  (text: 'Name', width: null),
                  (text: 'Type', width: _type),
                  (text: 'Size', width: _size),
                  (text: 'Published', width: _date),
                ]),
              ),
            ),
            ListenableBuilder(
              listenable: cursor,
              builder: (context, _) => FollowingList(
                count: items.length,
                rowHeight: 84,
                visibleRows: 9,
                current: cursor.index,
                builder: (context, index) {
                  final item = items[index];
                  return CursorItem(
                    cursor: cursor,
                    index: index,
                    child: TableRowLine(
                      preserveEnding: true,
                      lit: CursorFocus.of(context).focused && cursor.lit == index,
                      pressed: cursor.isPressed,
                      cells: [
                        (text: item.title, width: null),
                        (text: typeName(item), width: _type),
                        (
                          text: item.sizeBytes == null ? '' : fileSize(item.sizeBytes!),
                          width: _size
                        ),
                        (
                          text: item.createdAt == null ? '' : fullDate(item.createdAt!),
                          width: _date
                        ),
                      ],
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      );
}

/// One line of a table. The cell without a width takes what is left.
class TableRowLine extends StatelessWidget {
  const TableRowLine({
    super.key,
    required this.lit,
    required this.cells,
    this.pressed = false,
    this.isHeading = false,
    this.preserveEnding = false,
  });

  final bool lit;
  final bool pressed;
  final bool isHeading;
  final bool preserveEnding;
  final List<({String text, double? width})> cells;

  @override
  Widget build(BuildContext context) => AnimatedContainer(
        duration: Motion.of(context, Motion.selection),
        padding: const EdgeInsets.symmetric(horizontal: 2 * Space.unit),
        decoration: BoxDecoration(
          borderRadius: Space.controlCorners,
          color: (pressed ? Palette.glowPressed : Palette.glow).withValues(alpha: lit ? 1 : 0),
        ),
        child: Row(
          children: [
            for (final (index, cell) in cells.indexed)
              if (cell.width == null)
                Expanded(child: Padding(
                  padding: EdgeInsets.only(right: index < cells.length - 1 ? 2 * Space.unit : 0),
                  child: _cell(cell.text, isMain: index == 0),
                ))
              else
                SizedBox(width: cell.width, child: _cell(cell.text, isMain: false)),
          ],
        ),
      );

  Widget _cell(String text, {required bool isMain}) {
    final style = (isMain && !isHeading ? Lettering.body : Lettering.small).copyWith(
      color: lit
          ? (isMain ? Palette.ink : Palette.inkSoft)
          : (isMain && !isHeading ? Palette.chalk : Palette.dust),
    );
    Text line(String value) => Text(value, maxLines: 1, overflow: TextOverflow.ellipsis, style: style);
    if (!isMain || !preserveEnding || text.length <= 13) return line(text);

    // Numbered archives often differ only at the end. Leave fitting names intact.
    return LayoutBuilder(builder: (context, constraints) {
      final measure = TextPainter(
        text: TextSpan(text: text, style: DefaultTextStyle.of(context).style.merge(style)),
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
        ellipsis: '…',
        maxLines: 1,
      )..layout(maxWidth: constraints.maxWidth);
      final overflow = measure.didExceedMaxLines;
      if (!overflow) {
        measure.dispose();
        return line(text);
      }
      var ending = text.characters.takeLast(13).toString();
      final limit = constraints.maxWidth * 0.55;
      measure.text = TextSpan(text: ending, style: DefaultTextStyle.of(context).style.merge(style));
      measure.layout(maxWidth: limit);
      if (measure.didExceedMaxLines) ending = ending.characters.takeLast(8).toString();
      measure.dispose();
      if (ending == text) return line(text);
      return Semantics(
        label: text,
        excludeSemantics: true,
        child: Row(children: [
          Expanded(child: line(text.substring(0, text.length - ending.length))),
          ConstrainedBox(
            constraints: BoxConstraints(maxWidth: limit),
            child: line(ending),
          ),
        ]),
      );
    });
  }
}
