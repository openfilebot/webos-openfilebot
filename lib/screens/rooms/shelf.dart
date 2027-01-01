import 'package:flutter/widgets.dart';

import '../../app/services.dart';
import '../../domain/media_item.dart';
import '../../remote/item_cursor.dart';
import '../../ui/copy.dart';
import '../../ui/facts.dart';
import '../../ui/look.dart';
import '../../ui/signs.dart';
import 'saved_progress.dart';

/// Audio: recordings stand on a shelf by their spines, and the chosen one turns to face you.
class Shelf extends StatelessWidget {
  const Shelf({super.key, required this.items, required this.cursor, required this.onOpen});

  final List<MediaItem> items;
  final ItemCursor cursor;
  final void Function(int index) onOpen;

  static const _spine = 96.0;
  static const _before = 4;
  static const _after = 7;
  static const _sleeve = 620.0;

  @override
  Widget build(BuildContext context) => CursorPane(
        cursor: cursor,
        shape: CursorShape.row,
        pageSize: _before + 1 + _after,
        autofocus: true,
        onOpen: onOpen,
        labelOf: (index) => items[index].title,
        child: ListenableBuilder(
          listenable: cursor,
          builder: (context, _) {
            final services = ServicesScope.of(context);
            final index = cursor.index;
            final item = items[cursor.lit];
            // Keep a fixed centre for short shelves, even at either end.
            final after = items.length <= _before + 1 ? _before : _after;
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  height: _sleeve,
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    crossAxisAlignment: CrossAxisAlignment.end,
                    children: [
                      for (var i = index - _before; i < index; i++) _place(i),
                      const SizedBox(width: 1.5 * Space.unit),
                      CursorItem(
                        cursor: cursor,
                        index: index,
                        child: _Sleeve(
                          item: items[index],
                          lit: CursorFocus.of(context).focused && cursor.lit == index,
                          pressed: cursor.isPressed,
                        ),
                      ),
                      const SizedBox(width: 1.5 * Space.unit),
                      for (var i = index + 1; i <= index + after; i++) _place(i),
                    ],
                  ),
                ),
                // The shelf itself.
                const ColoredBox(
                    color: Color(0xff518578), child: SizedBox(width: double.infinity, height: 5)),
                const SizedBox(height: 2 * Space.unit),
                if (cursor.lit != index)
                  Text(item.title, maxLines: 1, overflow: TextOverflow.ellipsis, style: Lettering.body),
                Text(
                  [
                    accessWord(item, services.membership.accessOf(item),
                        signedIn: services.wallet.isSignedIn),
                    ...factsOf(item, services.membership),
                  ].join('   ·   '),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: Lettering.small.copyWith(color: Palette.chalk),
                ),
                const Spacer(),
                PositionBar(
                    axis: Axis.horizontal,
                    first: index.toDouble(),
                    shown: 1,
                    total: items.length.toDouble()),
              ],
            );
          },
        ),
      );

  Widget _place(int index) => SizedBox(
        width: _spine,
        child: index < 0 || index >= items.length
            ? null
            : CursorItem(
                cursor: cursor,
                index: index,
                child: _Spine(
                    title: items[index].title,
                    lit: cursor.lit == index,
                    pressed: cursor.isPressed,
                    isEven: index.isEven),
              ),
      );
}

class _Sleeve extends StatelessWidget {
  const _Sleeve({required this.item, required this.lit, required this.pressed});

  final MediaItem item;
  final bool lit;
  final bool pressed;

  @override
  Widget build(BuildContext context) => AnimatedContainer(
        duration: Motion.of(context, Motion.selection),
        width: Shelf._sleeve,
        height: Shelf._sleeve,
        decoration: BoxDecoration(
          color: Palette.moss.night,
          borderRadius: Space.controlCorners,
        ),
        foregroundDecoration: BoxDecoration(
          borderRadius: Space.controlCorners,
          border: Border.all(
            width: lit && pressed ? 12 : 6,
            color: lit ? Palette.glow : Palette.dust.withValues(alpha: 0.25),
          ),
        ),
        padding: const EdgeInsets.all(3 * Space.unit),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Expanded(
              child: SizedBox.expand(child: CustomPaint(painter: _RecordPrint())),
            ),
            const SizedBox(height: 2 * Space.unit),
            Text(item.title, maxLines: 7, overflow: TextOverflow.ellipsis,
                style: item.title.length > 42 ? Lettering.body : Lettering.heading),
            if (item.creator case final creator?)
              Text(creator,
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: Lettering.body),
            SavedProgress(id: item.id),
          ],
        ),
      );
}

/// A cropped record on a two-colour sleeve. The print yields space to long
/// titles and saved positions without loading artwork or sampling audio.
class _RecordPrint extends CustomPainter {
  const _RecordPrint();

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final ink = Paint();
    canvas.save();
    canvas.clipRRect(RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(12)));
    canvas.drawColor(const Color(0xff518578), BlendMode.srcOver);
    canvas.drawPath(Path()..moveTo(0, h)..lineTo(w * .42, 0)..lineTo(w, 0)..lineTo(w, h)..close(),
        ink..color = const Color(0xff9ac8af));
    final centre = Offset(w * .61, h * .5);
    final radius = w * .48;
    canvas.drawCircle(centre, radius, ink..color = Palette.soot);
    ink..style = PaintingStyle.stroke..strokeWidth = 3..color = const Color(0xff34484a);
    for (var groove = 10; groove >= 5; groove--) {
      canvas.drawCircle(centre, radius * groove / 11, ink);
    }
    ink.style = PaintingStyle.fill;
    canvas.drawCircle(centre, radius * .4, ink..color = const Color(0xffe99b62));
    canvas.drawCircle(centre, radius * .28, ink..color = const Color(0xfff7cd8e));
    canvas.drawCircle(centre, 11, ink..color = Palette.soot);
    canvas.restore();
  }

  @override
  bool shouldRepaint(_RecordPrint oldDelegate) => false;
}

class _Spine extends StatelessWidget {
  const _Spine(
      {required this.title, required this.lit, required this.pressed, required this.isEven});

  final String title;
  final bool lit;
  final bool pressed;

  /// Neighbours differ slightly, or a full shelf would look like one block.
  final bool isEven;

  @override
  Widget build(BuildContext context) => AnimatedContainer(
        duration: Motion.of(context, Motion.selection),
        height: isEven ? 560 : 544,
        margin: const EdgeInsets.symmetric(horizontal: 4),
        decoration: BoxDecoration(
          borderRadius: const BorderRadius.vertical(top: Radius.circular(12)),
          color: lit
            ? (pressed ? Palette.glowPressed : Palette.glow)
            : isEven
                ? Palette.moss.night
                : const Color(0xff30534c),
        ),
        padding: const EdgeInsets.symmetric(vertical: 2 * Space.unit),
        child: RotatedBox(
          quarterTurns: 1,
          child: Align(
            alignment: Alignment.centerLeft,
            child: Text(title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: Lettering.small.copyWith(color: lit ? Palette.ink : Palette.chalk)),
          ),
        ),
      );
}
