import 'package:flutter/widgets.dart';

import '../../app/services.dart';
import '../../domain/media_item.dart';
import '../../domain/media_kind.dart';
import '../../remote/item_cursor.dart';
import '../../ui/facts.dart';
import '../../ui/look.dart';
import '../../ui/room_print.dart';
import '../../ui/signs.dart';
import 'saved_progress.dart';

/// Video: titles down the screen, like a cinema's programme. The chosen one always stands at the
/// same height, so the eye never has to look for it.
class Bill extends StatelessWidget {
  const Bill({super.key, required this.items, required this.cursor, required this.onOpen});

  final List<MediaItem> items;
  final ItemCursor cursor;
  final void Function(int index) onOpen;

  static const _row = 80.0;
  static const _above = 3;
  static const _below = 4;
  static const _titleHeight = 272.0; // Three lines, with air.

  @override
  Widget build(BuildContext context) => CursorPane(
    cursor: cursor,
    shape: CursorShape.column,
    pageSize: _above + 1 + _below,
    autofocus: true,
    onOpen: onOpen,
    labelOf: (index) => items[index].title,
    child: ListenableBuilder(
      listenable: cursor,
      builder: (context, _) {
        final services = ServicesScope.of(context);
        final index = cursor.index;
        return Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 1150,
              child: _Settling(
                index: index,
                direction: cursor.direction,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    for (var i = index - _above; i < index; i++) _line(i),
                    SizedBox(height: _titleHeight, child: _chosen(context, index)),
                    for (var i = index + 1; i <= index + _below; i++) _line(i),
                  ],
                ),
              ),
            ),
            const SizedBox(width: 6 * Space.unit),
            Expanded(
              child: Container(
                margin: const EdgeInsets.only(right: 3 * Space.unit),
                padding: const EdgeInsets.all(2 * Space.unit),
                decoration: BoxDecoration(
                  color: Palette.wine.night,
                  borderRadius: RoomPrint.corners,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    // A static room illustration, never a fetch for the focused file.
                    FittedBox(
                      child: SizedBox.fromSize(
                        size: roomPlaces[MediaKind.video]!.size,
                        child: const RoomPrint(kind: MediaKind.video),
                      ),
                    ),
                    SavedProgress(id: items[cursor.lit].id),
                    const SizedBox(height: 2 * Space.unit),
                    Flexible(
                      child: FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.topLeft,
                        child: SizedBox(
                          width: 414,
                          child: FactColumn(
                            item: items[cursor.lit],
                            membership: services.membership,
                            signedIn: services.wallet.isSignedIn,
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            SizedBox(
              height: (_above + _below) * _row + _titleHeight,
              child: PositionBar(first: index.toDouble(), shown: 1, total: items.length.toDouble()),
            ),
          ],
        );
      },
    ),
  );

  Widget _chosen(BuildContext context, int index) {
    final lit = CursorFocus.of(context).focused && cursor.lit == index;
    return CursorItem(
      cursor: cursor,
      index: index,
      child: AnimatedContainer(
        duration: Motion.of(context, Motion.selection),
        alignment: Alignment.centerLeft,
        padding: const EdgeInsets.symmetric(horizontal: 3 * Space.unit),
        decoration: BoxDecoration(
          borderRadius: Space.controlCorners,
          color: Palette.wine.night,
          border: Border.all(
            color: !lit
                ? Palette.wine.night
                : cursor.isPressed
                ? Palette.glowPressed
                : Palette.glow,
            width: 6,
          ),
        ),
        child: Text(
          items[index].title,
          style: (items[index].title.length > 72 ? Lettering.heading : Lettering.title).copyWith(
            color: lit ? Palette.glow : Palette.chalk,
          ),
          maxLines: items[index].title.length > 72 ? 4 : 3,
          overflow: TextOverflow.ellipsis,
        ),
      ),
    );
  }

  Widget _line(int index) => SizedBox(
    height: _row,
    child: index < 0 || index >= items.length
        ? null
        : CursorItem(
            cursor: cursor,
            index: index,
            child: _Line(
              title: items[index].title,
              lit: cursor.lit == index,
              pressed: cursor.isPressed,
            ),
          ),
  );
}

class _Line extends StatelessWidget {
  const _Line({required this.title, required this.lit, required this.pressed});

  final String title;
  final bool lit;
  final bool pressed;

  @override
  Widget build(BuildContext context) => AnimatedContainer(
    duration: Motion.of(context, Motion.selection),
    decoration: BoxDecoration(
      borderRadius: Space.controlCorners,
      color: (pressed ? Palette.glowPressed : Palette.glow).withValues(alpha: lit ? 1 : 0),
    ),
    padding: const EdgeInsets.only(left: 42, right: 2 * Space.unit),
    alignment: Alignment.centerLeft,
    child: Text(
      title,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: Lettering.body.copyWith(color: lit ? Palette.ink : Palette.dust),
    ),
  );
}

/// Lets the list settle into place from the side it came from.
class _Settling extends StatelessWidget {
  const _Settling({required this.index, required this.direction, required this.child});

  final int index;
  final int direction;
  final Widget child;

  @override
  Widget build(BuildContext context) => TweenAnimationBuilder<double>(
    key: ValueKey(index),
    tween: Tween(begin: direction * 22, end: 0),
    duration: Motion.of(context, Motion.selection),
    curve: Curves.easeOut,
    builder: (context, offset, child) =>
        Transform.translate(offset: Offset(0, offset), child: child),
    child: child,
  );
}
