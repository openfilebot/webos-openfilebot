import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import 'keys.dart';

/// Which item of a list is chosen, and which one the pointer is over.
///
/// Rooms can hold thousands of items, so they do not each get a focus node. The list has one, and
/// this says which item it stands for.
final class ItemCursor extends ChangeNotifier {
  ItemCursor({int count = 0, int index = 0})
      : _count = count,
        _index = count == 0 ? 0 : index.clamp(0, count - 1);

  int _count;
  int _index;
  int? _hovered;
  int _direction = 0;
  Timer? _press;

  int get count => _count;
  int get index => _index;
  int? get hovered => _hovered;
  bool get isEmpty => _count == 0;

  /// Which way the last move went: -1, 0 or 1. Lets a list slide the right way.
  int get direction => _direction;

  /// True for a moment after OK or a click, so that pressing looks different from choosing.
  bool get isPressed => _press?.isActive ?? false;

  void press() {
    _press?.cancel();
    _press = Timer(const Duration(milliseconds: 120), notifyListeners);
    notifyListeners();
  }

  @override
  void dispose() {
    _press?.cancel();
    super.dispose();
  }

  /// The one item that has the light. The pointer takes it, and gives it back on leaving.
  int get lit => _hovered ?? _index;

  void resize(int count, {int? index}) {
    _count = count;
    _index = count == 0 ? 0 : (index ?? _index).clamp(0, count - 1);
    _hovered = null;
    notifyListeners();
  }

  /// Moves, stopping at the ends. Returns whether anything changed.
  bool moveBy(int delta) => _count > 0 && moveTo((_index + delta).clamp(0, _count - 1));

  bool moveTo(int index) {
    if (index == _index && _hovered == null || index < 0 || index >= _count) return false;
    final changed = index != _index;
    _direction = (index - _index).sign;
    _index = index;
    _hovered = null;
    notifyListeners();
    return changed;
  }

  void hover(int? index) {
    if (_hovered == index) return;
    _hovered = index;
    notifyListeners();
  }

  /// Going from pointer to arrows carries on from what the pointer was over.
  void settle() {
    final hovered = _hovered;
    if (hovered == null) return;
    _index = hovered;
    _hovered = null;
    notifyListeners();
  }
}

/// How a room's items are laid out, and so what each arrow means there.
enum CursorShape {
  /// Up and down move. Left and right are free for the room's own use.
  column,

  /// Left and right move.
  row,

  /// All four move.
  grid,
}

/// Connects the remote, the pointer and the wheel to an [ItemCursor].
class CursorPane extends StatefulWidget {
  const CursorPane({
    super.key,
    required this.cursor,
    required this.shape,
    required this.pageSize,
    required this.onOpen,
    required this.labelOf,
    required this.child,
    this.columns = 1,
    this.onSideways,
    this.focusNode,
    this.autofocus = false,
  });

  final ItemCursor cursor;
  final CursorShape shape;

  /// Number of rows in a wall, or selectable titles in a list or shelf.
  final int pageSize;
  final void Function(int index) onOpen;

  /// What a screen reader says for an item.
  final String Function(int index) labelOf;

  /// Rebuilt by the room itself, which listens to the cursor and to [CursorFocus].
  final Widget child;

  /// For [CursorShape.grid].
  final int columns;

  /// Left (-1) or right (1) in a [CursorShape.column].
  final void Function(int direction)? onSideways;
  final FocusNode? focusNode;
  final bool autofocus;

  @override
  State<CursorPane> createState() => _CursorPaneState();
}

class _CursorPaneState extends State<CursorPane> {
  final _pace = HoldPace();
  FocusNode? _ownNode;
  bool _focused = false;

  FocusNode get _node => widget.focusNode ?? (_ownNode ??= FocusNode(debugLabel: 'items'));

  @override
  void dispose() {
    _ownNode?.dispose();
    super.dispose();
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final cursor = widget.cursor;
    if (cursor.isEmpty) return KeyEventResult.ignored;
    final button = event.logicalKey;
    if (button == LogicalKeyboardKey.home || button == LogicalKeyboardKey.end) {
      cursor.moveTo(button == LogicalKeyboardKey.home ? 0 : cursor.count - 1);
      return KeyEventResult.handled;
    }
    final page = switch (button) {
      LogicalKeyboardKey.pageDown || LogicalKeyboardKey.channelDown => widget.pageSize,
      LogicalKeyboardKey.pageUp || LogicalKeyboardKey.channelUp => -widget.pageSize,
      _ => 0,
    };
    if (page != 0) {
      cursor.settle();
      if (widget.shape == CursorShape.grid) {
        _moveRows(page);
      } else {
        cursor.moveBy(page);
      }
      // Keep focus in the collection even when the page ends at its boundary.
      return KeyEventResult.handled;
    }
    final key = RemoteKey.of(event);
    if (key == RemoteKey.ok) {
      // Holding OK opens once.
      if (event is KeyDownEvent) {
        cursor
          ..settle()
          ..press();
        widget.onOpen(cursor.index);
      }
      return KeyEventResult.handled;
    }
    if (key == null || key.index > RemoteKey.right.index) return KeyEventResult.ignored;

    cursor.settle();
    final step = _pace.stepFor(event);
    final forward = key == RemoteKey.down || key == RemoteKey.right;
    final vertical = key == RemoteKey.up || key == RemoteKey.down;
    var leaving = false;
    switch (widget.shape) {
      case CursorShape.column when vertical:
        leaving = !cursor.moveBy(forward ? step : -step);
      case CursorShape.column:
        final sideways = widget.onSideways;
        if (sideways == null) return KeyEventResult.ignored;
        sideways(forward ? 1 : -1);
      case CursorShape.row when !vertical:
        leaving = !cursor.moveBy(forward ? step : -step);
      case CursorShape.row:
        leaving = true;
      case CursorShape.grid when vertical:
        leaving = !_moveRows(forward ? step : -step);
      case CursorShape.grid:
        // Stops at the end of a row: running on to the next would be a surprise.
        final column = cursor.index % widget.columns;
        final edge = forward ? column == widget.columns - 1 : column == 0;
        leaving = edge || !cursor.moveBy(forward ? 1 : -1);
    }
    // At an edge a fresh press may leave the list. A held one stops there, so that racing to the
    // top does not end up on the Back button.
    return leaving && event is KeyDownEvent ? KeyEventResult.ignored : KeyEventResult.handled;
  }

  bool _moveRows(int rows) {
    final cursor = widget.cursor;
    final columns = widget.columns;
    final row = cursor.index ~/ columns;
    final lastRow = (cursor.count - 1) ~/ columns;
    final target = (row + rows).clamp(0, lastRow);
    if (target == row) return false;
    final index = target * columns + cursor.index % columns;
    return cursor.moveTo(index < cursor.count ? index : cursor.count - 1);
  }

  void _onSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    final turned = event.scrollDelta.dy != 0 ? event.scrollDelta.dy : event.scrollDelta.dx;
    if (turned == 0) return;
    final direction = turned > 0 ? 1 : -1;
    _node.requestFocus();
    widget.cursor.settle();
    widget.shape == CursorShape.grid ? _moveRows(direction) : widget.cursor.moveBy(direction);
  }

  @override
  Widget build(BuildContext context) => Listener(
        onPointerSignal: _onSignal,
        behavior: HitTestBehavior.opaque,
        child: Focus(
          focusNode: _node,
          autofocus: widget.autofocus,
          onFocusChange: (focused) => setState(() => _focused = focused),
          onKeyEvent: _onKey,
          includeSemantics: false,
          child: ListenableBuilder(
            listenable: widget.cursor,
            builder: (context, child) => Semantics(
              container: true,
              focusable: true,
              focused: _focused,
              label: widget.cursor.isEmpty ? null : widget.labelOf(widget.cursor.lit),
              child: child,
            ),
            child: CursorFocus(
              focused: _focused,
              node: _node,
              onOpen: widget.onOpen,
              child: widget.child,
            ),
          ),
        ),
      );
}

/// Tells a room's items whether their list is the part of the screen in use.
class CursorFocus extends InheritedWidget {
  const CursorFocus({
    super.key,
    required this.focused,
    required this.node,
    required this.onOpen,
    required super.child,
  });

  final bool focused;
  final FocusNode node;
  final void Function(int index) onOpen;

  static CursorFocus of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<CursorFocus>()!;

  @override
  bool updateShouldNotify(CursorFocus oldWidget) =>
      focused != oldWidget.focused || node != oldWidget.node || onOpen != oldWidget.onOpen;
}

/// Lets the pointer choose and open one item of a [CursorPane].
class CursorItem extends StatelessWidget {
  const CursorItem({super.key, required this.cursor, required this.index, required this.child});

  final ItemCursor cursor;
  final int index;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final pane = CursorFocus.of(context);
    return MouseRegion(
      // Not onEnter: that also fires when the list moves under a pointer lying still, which would
      // take the light away from someone using the arrows.
      onHover: (_) {
        if (cursor.hovered == index) return;
        pane.node.requestFocus();
        cursor.hover(index);
      },
      onExit: (_) {
        if (cursor.hovered == index) cursor.hover(null);
      },
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        excludeFromSemantics: true,
        onTap: () {
          cursor
            ..moveTo(index)
            ..press();
          pane.onOpen(index);
        },
        child: ExcludeSemantics(child: child),
      ),
    );
  }
}
