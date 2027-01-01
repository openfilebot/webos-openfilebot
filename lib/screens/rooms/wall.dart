import 'package:flutter/widgets.dart';

import '../../app/services.dart';
import '../../domain/media_item.dart';
import '../../remote/item_cursor.dart';
import '../../ui/copy.dart';
import '../../ui/following_list.dart';
import '../../ui/look.dart';

/// Pictures: frames on a wall. A frame shows its title until the picture has been opened.
class PictureWall extends StatelessWidget {
  const PictureWall({super.key, required this.items, required this.cursor, required this.onOpen});

  final List<MediaItem> items;
  final ItemCursor cursor;
  final void Function(int index) onOpen;

  static const _columns = 4;
  static const _rowHeight = 420.0;

  @override
  Widget build(BuildContext context) {
    final services = ServicesScope.of(context);
    return CursorPane(
      cursor: cursor,
      shape: CursorShape.grid,
      pageSize: 2,
      columns: _columns,
      autofocus: true,
      onOpen: onOpen,
      labelOf: (index) => items[index].title,
      child: ListenableBuilder(
        listenable: Listenable.merge([cursor, services.pictures]),
        builder: (context, _) => FollowingList(
          count: (items.length + _columns - 1) ~/ _columns,
          rowHeight: _rowHeight,
          visibleRows: 2,
          current: cursor.index ~/ _columns,
          builder: (context, row) => Padding(
            padding: const EdgeInsets.only(bottom: 3 * Space.unit),
            child: Row(
              children: [
                for (var column = 0; column < _columns; column++) ...[
                  if (column > 0) const SizedBox(width: 2.5 * Space.unit),
                  Expanded(child: _place(context, row * _columns + column)),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _place(BuildContext context, int index) {
    if (index >= items.length) return const SizedBox.shrink();
    return CursorItem(
      cursor: cursor,
      index: index,
      child: _Frame(
        item: items[index],
        lit: CursorFocus.of(context).focused && cursor.lit == index,
        pressed: cursor.isPressed,
      ),
    );
  }
}

class _Frame extends StatelessWidget {
  const _Frame({required this.item, required this.lit, required this.pressed});

  final MediaItem item;
  final bool lit;
  final bool pressed;

  @override
  Widget build(BuildContext context) {
    final services = ServicesScope.of(context);
    final picture = services.pictures.of(item.id);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: AnimatedContainer(
            duration: Motion.of(context, Motion.selection),
            width: double.infinity,
            color: Palette.stone.night,
            foregroundDecoration: BoxDecoration(
              border: Border.all(
                width: lit && pressed ? 20 : 12,
                color: lit ? Palette.glow : Palette.dust.withValues(alpha: 0.3),
              ),
            ),
            padding: EdgeInsets.all(picture == null ? 3 * Space.unit : 12),
            child: picture == null
                ? Text(item.title,
                    maxLines: 5,
                    overflow: TextOverflow.ellipsis,
                    style: Lettering.body.copyWith(height: 1.25))
                : RawImage(image: picture, fit: BoxFit.contain),
          ),
        ),
        const SizedBox(height: Space.unit),
        Text(
          picture == null
              ? accessWord(item, services.membership.accessOf(item),
                  signedIn: services.wallet.isSignedIn)
              : item.title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: Lettering.small.copyWith(color: lit ? Palette.chalk : Palette.dust),
        ),
      ],
    );
  }
}
