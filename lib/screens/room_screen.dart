import 'dart:async';

import 'package:flutter/widgets.dart';

import '../app/services.dart';
import '../domain/media_item.dart';
import '../domain/media_kind.dart';
import '../remote/item_cursor.dart';
import '../ui/copy.dart';
import '../ui/look.dart';
import '../ui/room_print.dart';
import '../ui/selectable.dart';
import 'door_screen.dart';
import 'rooms/bill.dart';
import 'rooms/index_and_ledger.dart';
import 'rooms/shelf.dart';
import 'rooms/wall.dart';

/// Space for a room's own layout, below the top line.
const roomBody = Size(Space.width, 840);

/// One media type, browsed in the way that suits it.
class RoomScreen extends StatefulWidget {
  const RoomScreen({super.key, required this.kind});

  final MediaKind kind;

  @override
  State<RoomScreen> createState() => _RoomScreenState();
}

class _RoomScreenState extends State<RoomScreen> {
  late final Services _services = ServicesScope.of(context);
  late final Listenable _sources =
      Listenable.merge([_services.library, _services.membership, _services.wallet]);
  final _cursor = ItemCursor();
  List<MediaItem> _items = const [];
  bool _openOnly = false;

  @override
  void initState() {
    super.initState();
    _items = _wanted();
    _cursor.resize(_items.length, index: _placeOf(_services.library.lastChosen(widget.kind)));
    _sources.addListener(_changed);
    _services.library.lastOpened.addListener(_follow);
  }

  @override
  void dispose() {
    _services.library.lastOpened.removeListener(_follow);
    _sources.removeListener(_changed);
    _cursor.dispose();
    super.dispose();
  }

  List<MediaItem> _wanted() {
    final all = _services.library.room(widget.kind);
    return _openOnly ? all.where(_services.membership.opens).toList() : all;
  }

  int? _placeOf(String? id) {
    final index = _items.indexWhere((item) => item.id == id);
    return index < 0 ? null : index;
  }

  /// The library or membership changed. Whatever was chosen stays chosen if it is still here.
  void _changed() {
    final chosen = _items.elementAtOrNull(_cursor.index)?.id;
    setState(() => _items = _wanted());
    _cursor.resize(_items.length, index: _placeOf(chosen));
  }

  void _follow() {
    final place = _placeOf(_services.library.lastOpened.value?.id);
    if (place != null) _cursor.moveTo(place);
  }

  void _open(int index) {
    final item = _items[index];
    _services.library.remember(item);
    unawaited(
        Navigator.of(context).push(FadeRoute<void>(builder: (_) => DoorScreen(item: item))));
  }

  @override
  Widget build(BuildContext context) => ColoredBox(
        color: paintOf(widget.kind).full,
        child: SafeFrame(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              _TopLine(
                kind: widget.kind,
                cursor: _cursor,
                openOnly: _openOnly,
                startsHere: _items.isEmpty,
                // Nothing in the last room opens on a TV, so there is nothing to filter.
                onToggle: widget.kind == MediaKind.other
                    ? null
                    : () {
                        _openOnly = !_openOnly;
                        _changed();
                      },
              ),
              const Spacer(),
              SizedBox.fromSize(
                size: roomBody,
                child: _items.isEmpty ? _Empty(widget.kind, filtered: _openOnly) : _room(),
              ),
            ],
          ),
        ),
      );

  Widget _room() => switch (widget.kind) {
        MediaKind.video => Bill(items: _items, cursor: _cursor, onOpen: _open),
        MediaKind.audio => Shelf(items: _items, cursor: _cursor, onOpen: _open),
        MediaKind.image => PictureWall(items: _items, cursor: _cursor, onOpen: _open),
        MediaKind.document => DocumentIndex(items: _items, cursor: _cursor, onOpen: _open),
        MediaKind.other => Ledger(items: _items, cursor: _cursor, onOpen: _open),
      };
}

class _TopLine extends StatelessWidget {
  const _TopLine({
    required this.kind,
    required this.cursor,
    required this.openOnly,
    required this.startsHere,
    required this.onToggle,
  });

  final MediaKind kind;
  final ItemCursor cursor;
  final bool openOnly;
  final bool startsHere;
  final VoidCallback? onToggle;

  @override
  Widget build(BuildContext context) => SizedBox(
        height: Space.target,
        child: Row(
          children: [
            BackButtonLine(autofocus: startsHere),
            const SizedBox(width: 3 * Space.unit),
            Text(roomName(kind), style: Lettering.heading),
            const Spacer(),
            ListenableBuilder(
              listenable: cursor,
              builder: (context, _) => Text(
                cursor.isEmpty ? '' : '${cursor.lit + 1} of ${cursor.count}',
                style: Lettering.small.copyWith(fontFeatures: Lettering.steady),
              ),
            ),
            if (onToggle != null) ...[
              const SizedBox(width: 3 * Space.unit),
              TvButton(
                label: openOnly ? 'Open to me' : 'Everything',
                isOn: openOnly,
                onPressed: onToggle,
              ),
            ],
          ],
        ),
      );
}

class _Empty extends StatelessWidget {
  const _Empty(this.kind, {required this.filtered});

  final MediaKind kind;
  final bool filtered;

  @override
  Widget build(BuildContext context) => Center(
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 490,
              height: 340,
              child: FittedBox(
                child: SizedBox.fromSize(
                  size: roomPlaces[kind]!.size,
                  child: RoomPrint(kind: kind),
                ),
              ),
            ),
            const SizedBox(width: 6 * Space.unit),
            SizedBox(
              width: 760,
              child: Text(emptyRoom(kind, filtered: filtered), style: Lettering.body),
            ),
          ],
        ),
      );
}
