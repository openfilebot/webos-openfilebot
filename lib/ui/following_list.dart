import 'package:flutter/widgets.dart';

import 'look.dart';
import 'signs.dart';

/// A list of equal rows that scrolls to keep the chosen one in view, with a bar showing where one
/// is. Only whole rows are ever visible, so no text is cut in half at the edges.
class FollowingList extends StatefulWidget {
  const FollowingList({
    super.key,
    required this.count,
    required this.rowHeight,
    required this.visibleRows,
    required this.current,
    required this.builder,
  });

  final int count;
  final double rowHeight;
  final int visibleRows;

  /// The row to keep in view. Not the one under the pointer: that must not move the list.
  final int current;
  final Widget Function(BuildContext context, int row) builder;

  @override
  State<FollowingList> createState() => _FollowingListState();
}

class _FollowingListState extends State<FollowingList> {
  late int _first = _firstFor(0);
  late final _scroll = ScrollController(initialScrollOffset: _first * widget.rowHeight);

  @override
  void didUpdateWidget(FollowingList oldWidget) {
    super.didUpdateWidget(oldWidget);
    final first = _firstFor(_first);
    if (first == _first) return;
    _first = first;
    // After layout, because the list may have just changed length.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scroll.hasClients) return;
      final to = _first * widget.rowHeight;
      final time = Motion.of(context, Motion.selection);
      time == Duration.zero
          ? _scroll.jumpTo(to)
          : _scroll.animateTo(to, duration: time, curve: Curves.easeOut);
    });
  }

  /// Keeps one row of context beyond the chosen one, where there is one.
  int _firstFor(int first) {
    final most = widget.count - widget.visibleRows;
    if (most <= 0) return 0;
    final margin = widget.visibleRows > 3 ? 1 : 0;
    final low = widget.current + margin - widget.visibleRows + 1;
    final high = widget.current - margin;
    return first.clamp(low, high < low ? low : high).clamp(0, most);
  }

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SizedBox(
        height: widget.rowHeight * widget.visibleRows,
        child: Row(
          children: [
            Expanded(
              child: ListView.builder(
                controller: _scroll,
                physics: const NeverScrollableScrollPhysics(),
                padding: EdgeInsets.zero,
                itemExtent: widget.rowHeight,
                itemCount: widget.count,
                itemBuilder: widget.builder,
              ),
            ),
            const SizedBox(width: 2 * Space.unit),
            PositionBar(
              first: _first.toDouble(),
              shown: widget.visibleRows.toDouble(),
              total: widget.count.toDouble(),
            ),
          ],
        ),
      );
}
