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
        index: index,
        lit: CursorFocus.of(context).focused && cursor.lit == index,
        pressed: cursor.isPressed,
      ),
    );
  }
}

class _Frame extends StatelessWidget {
  const _Frame({required this.item, required this.index, required this.lit, required this.pressed});

  final MediaItem item;
  final int index;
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
            decoration: BoxDecoration(
              color: Palette.stone.night,
              borderRadius: Space.controlCorners,
            ),
            foregroundDecoration: BoxDecoration(
              borderRadius: Space.controlCorners,
              border: Border.all(
                width: lit && pressed ? 12 : 6,
                color: lit ? Palette.glow : const Color(0x00000000),
              ),
            ),
            padding: const EdgeInsets.all(Space.unit),
            child: picture == null
                ? Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SizedBox(height: 108, child: CustomPaint(painter: _Ridge(index))),
                      const SizedBox(height: Space.unit),
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: Space.unit),
                        child: Text(item.title,
                            maxLines: 5,
                            overflow: TextOverflow.ellipsis,
                            style: Lettering.body.copyWith(fontSize: 32, height: 1.15)),
                      ),
                    ],
                  )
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

/// One continuous paper landscape across the row, not a thumbnail of the file.
class _Ridge extends CustomPainter {
  const _Ridge(this.index);
  final int index;

  @override
  void paint(Canvas canvas, Size size) {
    final ink = Paint();
    final dusk = (index ~/ PictureWall._columns).isOdd;
    final column = index % PictureWall._columns;
    canvas.save();
    canvas.clipRRect(RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(10)));
    canvas.scale(size.width / 360, size.height / 108);
    canvas.translate(-360.0 * column, 0);
    if (dusk) {
      canvas.translate(1440, 0);
      canvas.scale(-1, 1);
    }
    canvas.drawColor(Color(dusk ? 0xfff2b48e : 0xff82c4cb), BlendMode.srcOver);
    canvas.drawCircle(const Offset(104, 52), 36, ink..color = const Color(0xffffedbc));
    void layer(int colour, List<double> points) {
      final path = Path()..moveTo(0, 108);
      for (var i = 0; i < points.length; i += 2) {
        path.lineTo(points[i], points[i + 1]);
      }
      canvas.drawPath(path..lineTo(1440, 108)..close(), ink..color = Color(colour));
    }
    layer(dusk ? 0xffab6674 : 0xff46869b, const [
      0, 44, 160, 90, 302, 32, 420, 75, 550, 14, 690, 80, 818, 38,
      950, 86, 1130, 36, 1210, 64, 1310, 12, 1440, 72,
    ]);
    layer(dusk ? 0xff593e5a : 0xff20516a, const [
      0, 80, 74, 61, 231, 101, 415, 55, 670, 95, 850, 70, 970, 25,
      1130, 90, 1240, 52, 1440, 88,
    ]);
    layer(0xff103044, const [
      0, 74, 180, 99, 323, 77, 462, 104, 632, 66, 815, 98, 972, 74,
      1100, 102, 1270, 87, 1440, 48,
    ]);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_Ridge oldDelegate) => index != oldDelegate.index;
}
