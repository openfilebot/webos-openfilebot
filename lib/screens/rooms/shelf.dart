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
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                SizedBox(
                  height: _sleeve,
                  child: Row(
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
                      for (var i = index + 1; i <= index + _after; i++) _place(i),
                    ],
                  ),
                ),
                // The shelf itself.
                const ColoredBox(
                    color: Palette.dust, child: SizedBox(width: double.infinity, height: 8)),
                const SizedBox(height: 2 * Space.unit),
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
        color: Palette.moss.night,
        foregroundDecoration: BoxDecoration(
          border: Border.all(
            width: lit && pressed ? 20 : 12,
            color: lit ? Palette.glow : Palette.dust.withValues(alpha: 0.25),
          ),
        ),
        padding: const EdgeInsets.all(4 * Space.unit),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Text(item.title,
                  maxLines: 7, overflow: TextOverflow.ellipsis, style: Lettering.heading),
            ),
            if (item.creator case final creator?)
              Text(creator,
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: Lettering.body),
            SavedProgress(id: item.id),
          ],
        ),
      );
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
        color: lit
            ? (pressed ? Palette.glowPressed : Palette.glow)
            : isEven
                ? Palette.moss.night
                : Color.lerp(Palette.moss.night, Palette.moss.full, 0.4),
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
