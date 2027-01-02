import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../app/services.dart';
import '../domain/arrange.dart';
import '../domain/media_item.dart';
import '../domain/media_kind.dart';
import '../remote/item_cursor.dart';
import '../ui/copy.dart';
import '../ui/following_list.dart';
import '../ui/glyphs.dart';
import '../ui/look.dart';
import '../ui/selectable.dart';
import 'door_screen.dart';
import 'rooms/index_and_ledger.dart' show TableRowLine;

/// A row of results: the name of a room, or a found item by its place in the list.
typedef ResultRow = ({MediaKind? room, int item});

/// Groups found items by room, in the order of the plan.
({List<MediaItem> items, List<ResultRow> rows}) groupByRoom(List<MediaItem> found) {
  final items = <MediaItem>[];
  final rows = <ResultRow>[];
  for (final kind in MediaKind.values) {
    final here = found.where((item) => item.kind == kind).toList();
    if (here.isEmpty) continue;
    rows.add((room: kind, item: items.length));
    for (final item in here) {
      rows.add((room: null, item: items.length));
      items.add(item);
    }
  }
  return (items: items, rows: rows);
}

/// Finds things by title or maker, with a pad of letters that never covers the results.
class SearchScreen extends StatefulWidget {
  const SearchScreen({super.key});

  @override
  State<SearchScreen> createState() => _SearchScreenState();
}

class _SearchScreenState extends State<SearchScreen> {
  late final _services = ServicesScope.of(context);
  final _cursor = ItemCursor();
  final _refreshFocus = FocusNode(debugLabel: 'Refresh search');
  final _padFocus = FocusNode(debugLabel: 'Search letters');
  FocusNode? _returnKey;
  final _resultsFocus = FocusNode(debugLabel: 'Search results');
  String _query = '';
  List<MediaItem> _items = const [];
  List<ResultRow> _rows = const [];

  static const _longest = 40;
  static final _typeable = RegExp(r"^[\p{L}\p{N} .,'&-]$", unicode: true);

  @override
  void initState() {
    super.initState();
    _services.library.addListener(_refresh);
  }

  @override
  void dispose() {
    _services.library.removeListener(_refresh);
    _refreshFocus.dispose();
    _padFocus.dispose();
    _resultsFocus.dispose();
    _cursor.dispose();
    super.dispose();
  }

  void _type(String letter) {
    if (_query.length >= _longest || (letter == ' ' && (_query.isEmpty || _query.endsWith(' ')))) {
      return;
    }
    _query += letter.toLowerCase();
    _find();
  }

  void _erase() {
    if (_query.isEmpty) return;
    _query = _query.characters.skipLast(1).toString();
    _find();
  }

  void _refresh() => _find(keepSelection: true);

  Future<void> _reload() async {
    final library = _services.library;
    if (library.isLoading) return;
    _refreshFocus.requestFocus();
    await library.load(fresh: true);
    if (!mounted || library.error != null || _items.isEmpty) return;
    // A viewer may have returned to the pad while the index was loading.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _refreshFocus.hasFocus && _items.isNotEmpty) {
        _resultsFocus.requestFocus();
      }
    });
  }

  void _find({bool keepSelection = false}) {
    final selected = keepSelection && _items.isNotEmpty ? _items[_cursor.index].id : null;
    final found = groupByRoom(search(_services.library.items, _query));
    setState(() {
      _items = found.items;
      _rows = found.rows;
    });
    final next = selected == null ? 0 : _items.indexWhere((item) => item.id == selected);
    // If the title disappeared, stay at the nearest available position.
    _cursor.resize(_items.length, index: next < 0 ? null : next);
  }

  /// A keyboard connected to the TV types straight into the query.
  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.tab && _items.isNotEmpty) {
      final keyboard = HardwareKeyboard.instance;
      if (keyboard.isControlPressed || keyboard.isAltPressed || keyboard.isMetaPressed) {
        return KeyEventResult.ignored;
      }
      if (!keyboard.isShiftPressed && _padFocus.hasFocus) {
        _returnKey = FocusManager.instance.primaryFocus;
        _resultsFocus.requestFocus();
        return KeyEventResult.handled;
      }
      final previous = _returnKey;
      if (keyboard.isShiftPressed && _resultsFocus.hasFocus && previous != null && previous.context != null) {
        previous.requestFocus();
        return KeyEventResult.handled;
      }
    }
    if (event.logicalKey == LogicalKeyboardKey.backspace) {
      _erase();
      return KeyEventResult.handled;
    }
    final character = event.character;
    if (character == null || !_typeable.hasMatch(character)) return KeyEventResult.ignored;
    _type(character);
    return KeyEventResult.handled;
  }

  void _open(int index) {
    final item = _items[index];
    _services.library.remember(item);
    unawaited(
        Navigator.of(context).push(FadeRoute<void>(builder: (_) => DoorScreen(item: item))));
  }

  @override
  Widget build(BuildContext context) => ColoredBox(
        color: Palette.soot,
        child: SafeFrame(
          child: Focus(
            canRequestFocus: false,
            skipTraversal: true,
            onKeyEvent: _onKey,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    const BackButtonLine(),
                    const SizedBox(width: 3 * Space.unit),
                    Expanded(child: _QueryLine(_query)),
                    if (_items.isNotEmpty) ...[
                      const SizedBox(width: 3 * Space.unit),
                      Semantics(
                        liveRegion: true,
                        child: Text(
                          _services.library.isLoading
                              ? 'Updating…'
                              : _services.library.error != null
                                  ? 'Showing previous results'
                                  : _items.length == 1
                                      ? '1 result'
                                      : '${_items.length} results',
                          style: Lettering.body,
                        ),
                      ),
                    ],
                    const SizedBox(width: 3 * Space.unit),
                    TvButton(
                      focusNode: _refreshFocus,
                      glyph: Glyph.refresh,
                      label: _services.library.isLoading
                          ? 'Refreshing…'
                          : _services.library.error != null
                              ? 'Try again'
                              : 'Refresh',
                      onPressed: () => unawaited(_reload()),
                    ),
                  ],
                ),
                const SizedBox(height: 4 * Space.unit),
                Expanded(
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Focus(
                        focusNode: _padFocus,
                        canRequestFocus: false,
                        skipTraversal: true,
                        child: _Pad(onType: _type, onErase: _erase, onClear: () {
                          _query = '';
                          _find();
                        }),
                      ),
                      const SizedBox(width: 6 * Space.unit),
                      Expanded(child: _items.isEmpty ? _nothing() : _results()),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      );

  String _message() {
    final library = _services.library;
    if (library.isLoading) return 'Loading the library… You can keep typing.';
    final error = library.error;
    if (error != null) {
      return '${errorWords(error).heading}. Choose Try again to reload the library.';
    }
    if (!library.hasLoaded) return 'Choose Refresh to load the library.';
    if (library.items.isEmpty) return 'The library is empty. There are no titles to search yet.';
    if (_query.trim().isEmpty) {
      return 'Choose letters to find something by its title or maker. Every room is searched.';
    }
    return 'Nothing found for “${_query.trim()}”. Try fewer letters, or another spelling.';
  }

  Widget _nothing() => Padding(
        padding: const EdgeInsets.only(top: 2 * Space.unit),
        child: Semantics(
          liveRegion: true,
          child: Text(_message(), style: Lettering.body),
        ),
      );

  Widget _results() => CursorPane(
        cursor: _cursor,
        focusNode: _resultsFocus,
        shape: CursorShape.column,
        pageSize: 8,
        onOpen: _open,
        labelOf: (index) => '${_items[index].title}. ${roomName(_items[index].kind)}',
        child: ListenableBuilder(
          listenable: _cursor,
          builder: (context, _) => FollowingList(
            count: _rows.length,
            rowHeight: 84,
            visibleRows: 9,
            current:
                _rows.indexWhere((row) => row.room == null && row.item == _cursor.index),
            builder: (context, row) => switch (_rows[row]) {
              (room: final kind?, item: _) => _RoomHeading(kind),
              (room: null, item: final index) => CursorItem(
                  cursor: _cursor,
                  index: index,
                  child: TableRowLine(
                    preserveEnding: _items[index].kind == MediaKind.other,
                    lit: CursorFocus.of(context).focused && _cursor.lit == index,
                    pressed: _cursor.isPressed,
                    cells: [
                      (text: _items[index].title, width: null),
                      (
                        text: accessWord(
                            _items[index], _services.membership.accessOf(_items[index]),
                            signedIn: _services.wallet.isSignedIn),
                        width: 230
                      ),
                    ],
                  ),
                ),
            },
          ),
        ),
      );
}

class _RoomHeading extends StatelessWidget {
  const _RoomHeading(this.kind);

  final MediaKind kind;

  @override
  Widget build(BuildContext context) => Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          // The colour of the room, so results say where they came from.
          Container(width: 36, height: 36, decoration: BoxDecoration(
            shape: BoxShape.circle, color: switch (kind) {
              MediaKind.video => const Color(0xffdb6552),
              MediaKind.audio => const Color(0xff78b499),
              MediaKind.image => const Color(0xff73b8bd),
              MediaKind.document => const Color(0xffb4c5ea),
              MediaKind.other => const Color(0xffe7a14f),
            })),
          const SizedBox(width: 1.5 * Space.unit),
          Text(roomName(kind), style: Lettering.small.copyWith(fontWeight: FontWeight.w700)),
        ],
      );
}

class _QueryLine extends StatelessWidget {
  const _QueryLine(this.query);

  final String query;

  @override
  Widget build(BuildContext context) => Semantics(
        label: 'Searching for ${query.isEmpty ? 'nothing yet' : query}',
        excludeSemantics: true,
        child: Container(
          height: Space.target,
          alignment: Alignment.centerLeft,
          padding: const EdgeInsets.symmetric(horizontal: 2 * Space.unit),
          decoration: const BoxDecoration(color: Palette.panel, borderRadius: Space.controlCorners),
          child: query.isEmpty
              ? Text('Search', style: Lettering.heading.copyWith(color: Palette.dust))
              // Reads from the end, so what was typed last is always in view.
              : SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  reverse: true,
                  physics: const NeverScrollableScrollPhysics(),
                  child: Text(query, maxLines: 1, style: Lettering.heading),
                ),
        ),
      );
}

class _Pad extends StatelessWidget {
  const _Pad({required this.onType, required this.onErase, required this.onClear});

  final void Function(String letter) onType;
  final VoidCallback onErase;
  final VoidCallback onClear;

  static const _keys = 'abcdefghijklmnopqrstuvwxyz1234567890';
  static const _across = 6;
  static const _size = 96.0;
  static const _gap = 12.0;

  @override
  Widget build(BuildContext context) => FocusTraversalGroup(
        child: Column(
          children: [
            for (var row = 0; row * _across < _keys.length; row++)
              Padding(
                padding: const EdgeInsets.only(bottom: _gap),
                child: Row(
                  children: [
                    for (final letter in _keys
                        .substring(row * _across, (row + 1) * _across)
                        .split(''))
                      Padding(
                        padding: const EdgeInsets.only(right: _gap),
                        child: _Key(
                          letter,
                          autofocus: letter == 'a',
                          onPressed: () => onType(letter),
                        ),
                      ),
                  ],
                ),
              ),
            Row(
              children: [
                _wide(TvButton(
                    label: 'Space',
                    glyph: Glyph.space,
                    showsLabel: false,
                    width: _wideKey,
                    onPressed: () => onType(' '))),
                _wide(TvButton(
                    label: 'Erase',
                    glyph: Glyph.erase,
                    showsLabel: false,
                    width: _wideKey,
                    onPressed: onErase)),
                _wide(TvButton(label: 'Clear', width: _wideKey, onPressed: onClear)),
              ],
            ),
          ],
        ),
      );

  static const _wideKey = 2 * _size + _gap;

  static Widget _wide(Widget child) =>
      Padding(padding: const EdgeInsets.only(right: _gap), child: child);
}

class _Key extends StatelessWidget {
  const _Key(this.letter, {required this.onPressed, this.autofocus = false});

  final String letter;
  final VoidCallback onPressed;
  final bool autofocus;

  @override
  Widget build(BuildContext context) => Selectable(
        label: letter,
        autofocus: autofocus,
        onPressed: onPressed,
        builder: (context, light) => AnimatedContainer(
          duration: Motion.of(context, Motion.selection),
          width: _Pad._size,
          height: Space.target,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            borderRadius: Space.controlCorners,
            color: switch (light) {
            Light.off => Palette.panel,
            Light.lit => Palette.glow,
            Light.pressed => Palette.glowPressed,
          }),
          child: Text(letter.toUpperCase(),
              style: Lettering.body.copyWith(
                  height: 1,
                  color: light == Light.off ? Palette.chalk : Palette.ink,
                  fontWeight: FontWeight.w700)),
        ),
      );
}
