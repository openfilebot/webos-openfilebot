import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:haven_native/pdfium.dart' show PdfPageSize;

import '../../content/content_service.dart';
import '../../core/errors.dart';
import '../../remote/keys.dart';
import '../../ui/copy.dart';
import '../../ui/glyphs.dart';
import '../../ui/look.dart';
import '../../ui/selectable.dart';
import '../../ui/signs.dart';
import 'viewer.dart';

/// PDF pages, one at a time.
class PdfViewer extends StatefulWidget {
  const PdfViewer({super.key, required this.file});

  final ContentFile file;

  @override
  State<PdfViewer> createState() => _PdfViewerState();
}

class _PdfViewerState extends State<PdfViewer> {
  final _page = FocusNode(debugLabel: 'page');
  final _pace = HoldPace();
  final _drawn = <int, ui.Image>{};
  final _drawing = <int>{};
  List<PdfPageSize>? _pages;
  HavenException? _error;
  int _index = 0;
  String _digits = '';
  Timer? _entryTimer;
  static const _barGap = 4 * Space.unit;
  static const _barWidth = 8.0;

  /// Distance from the top of the page, in canvas pixels.
  double _down = 0;
  bool _whole = false;

  static const _limit = 96 << 20;
  static const _column = 1240.0;
  static const _height = 860.0;
  static const _step = 150.0;

  @override
  void initState() {
    super.initState();
    unawaited(_open());
  }

  @override
  void dispose() {
    _entryTimer?.cancel();
    widget.file.close();
    for (final image in _drawn.values) {
      image.dispose();
    }
    _page.dispose();
    super.dispose();
  }

  Future<void> _open() async {
    try {
      final pages = await widget.file.openPdf(limit: _limit);
      if (!mounted) return;
      if (pages.isEmpty) {
        throw const HavenException(HavenErrorCode.unsupportedFormat, 'The PDF has no pages');
      }
      setState(() => _pages = pages);
      _prepare();
    } on HavenException catch (error) {
      if (mounted) setState(() => _error = error);
    }
  }

  Size _sizeOf(int index) {
    final page = _pages![index];
    final shape = page.height / page.width;
    if (!_whole) return Size(_column, _column * shape);
    // The whole page, however it is shaped.
    final available = Space.width - _barGap - _barWidth;
    final width = (_height / shape).clamp(1.0, available);
    return Size(width, width * shape);
  }

  double get _lowest => (_sizeOf(_index).height - _height).clamp(0, double.infinity).toDouble();

  bool get _scrollable => !_whole && _lowest > 0;

  /// Draws this page and then the next, and lets go of the others.
  void _prepare() {
    final near = {_index, _index + 1, _index - 1};
    _drawn.removeWhere((index, image) {
      if (near.contains(index)) return false;
      image.dispose();
      return true;
    });
    unawaited(_draw(_index).then((_) => _draw(_index + 1)));
  }

  Future<void> _draw(int index) async {
    if (!mounted || index >= _pages!.length || _drawn.containsKey(index)) return;
    if (!_drawing.add(index)) return;
    try {
      // Always at column width. The whole-page view shrinks the same drawing.
      final page = await widget.file.drawPdfPage(index, width: _column.round());
      final done = Completer<ui.Image>();
      ui.decodeImageFromPixels(
          page.bgra, page.width, page.height, ui.PixelFormat.bgra8888, done.complete);
      final image = await done.future;
      if (!mounted || (index - _index).abs() > 1) {
        image.dispose();
        return;
      }
      setState(() => _drawn[index] = image);
    } on HavenException catch (error) {
      if (mounted && index == _index) setState(() => _error = error);
    } finally {
      _drawing.remove(index);
    }
  }

  void _turn(int direction, {bool toEnd = false}) {
    final next = _index + direction;
    if (next < 0 || next >= _pages!.length) return;
    setState(() {
      _index = next;
      _down = toEnd ? _lowest : 0;
    });
    _prepare();
  }

  /// Moves within the page, and on to the next one from its edge.
  void _scroll(double by) {
    final to = _down + by;
    if (by > 0 && _down >= _lowest) {
      _turn(1);
    } else if (by < 0 && _down <= 0) {
      _turn(-1, toEnd: true);
    } else {
      setState(() => _down = to.clamp(0.0, _lowest));
    }
  }

  void _toggleWhole() => setState(() {
    _whole = !_whole;
    _down = 0;
  });

  void _clearEntry() {
    _entryTimer?.cancel();
    if (_digits.isNotEmpty && mounted) setState(() => _digits = '');
  }

  void _enterDigit(int digit) {
    final total = _pages!.length;
    // A fresh number replaces a complete or out-of-range entry.
    final startOver =
        _digits.length >= total.toString().length ||
        (int.tryParse(_digits) ?? 0) > total ||
        _digits == '0';
    setState(() => _digits = startOver ? '$digit' : '$_digits$digit');
    _entryTimer?.cancel();
    _entryTimer = Timer(const Duration(seconds: 6), _clearEntry);
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent || _pages == null) return KeyEventResult.ignored;
    final total = _pages!.length;
    final digit = digitOf(event);
    if (digit != null && total > 1) {
      if (event is KeyDownEvent) _enterDigit(digit);
      return KeyEventResult.handled;
    }
    if (_digits.isNotEmpty) {
      if (RemoteKey.of(event) == RemoteKey.ok) {
        final page = int.parse(_digits);
        if (event is KeyDownEvent && page >= 1 && page <= total) {
          _clearEntry();
          _turn(page - 1 - _index);
        }
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.backspace) {
        if (event is KeyDownEvent) {
          setState(() => _digits = _digits.substring(0, _digits.length - 1));
        }
        return KeyEventResult.handled;
      }
      // Back travels through the same PopScope for remote and system events.
      if (RemoteKey.of(event) == RemoteKey.back) return KeyEventResult.ignored;
      _clearEntry();
    }
    switch (event.logicalKey) {
      case LogicalKeyboardKey.home:
        _turn(-_index);
      case LogicalKeyboardKey.end:
        _turn(total - 1 - _index);
      case LogicalKeyboardKey.pageUp || LogicalKeyboardKey.channelUp:
        _turn(-1);
      case LogicalKeyboardKey.pageDown || LogicalKeyboardKey.channelDown:
        _turn(1);
      default:
        return _navigate(event);
    }
    return KeyEventResult.handled;
  }

  KeyEventResult _navigate(KeyEvent event) {
    final step = _step * _pace.stepFor(event);
    switch (RemoteKey.of(event)) {
      case RemoteKey.up when _index == 0 && _down <= 0 && event is KeyDownEvent:
        return KeyEventResult.ignored; // Up to the buttons.
      case RemoteKey.up:
        _scroll(-step);
      case RemoteKey.down:
        _scroll(step);
      case RemoteKey.left || RemoteKey.previous || RemoteKey.rewind:
        _turn(-1);
      case RemoteKey.right || RemoteKey.next || RemoteKey.forward:
        _turn(1);
      case RemoteKey.ok:
        if (event is KeyDownEvent) _toggleWhole();
      case _:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final error = _error;
    if (error != null) return ViewerProblem(words: errorWords(error));
    final pages = _pages;
    return PopScope(
      canPop: _digits.isEmpty,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) _clearEntry();
      },
      child: _reader(pages),
    );
  }

  Widget _reader(List<PdfPageSize>? pages) {
    return ColoredBox(
      color: Palette.teal.night,
      child: SafeFrame(
        child: Column(
          children: [
            Row(
              children: [
                const BackButtonLine(),
                const SizedBox(width: 3 * Space.unit),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(widget.file.item.title,
                          maxLines: 1, overflow: TextOverflow.ellipsis, style: Lettering.body),
                      if (pages != null)
                        Text([
                          if (_scrollable) 'Up / Down to scroll',
                          if (pages.length > 1) 'Type a page number',
                          if (!_scrollable || pages.length == 1)
                            _whole ? 'OK for column width' : 'OK for whole page',
                        ].join('  ·  '),
                            maxLines: 1, overflow: TextOverflow.ellipsis, style: Lettering.small),
                    ],
                  ),
                ),
                const SizedBox(width: 3 * Space.unit),
                if (pages != null && pages.length > 1) ...[
                  Column(
                    children: [
                      Text('Page ${_index + 1} of ${pages.length}',
                          style: Lettering.small.copyWith(fontFeatures: Lettering.steady)),
                      const SizedBox(height: Space.unit),
                      SizedBox(
                        width: 180,
                        height: 8,
                        child: ColoredBox(
                          color: Palette.chalk.withValues(alpha: 0.16),
                          child: FractionallySizedBox(
                            alignment: Alignment.centerLeft,
                            widthFactor: ((_index + 1) / pages.length).clamp(0.06, 1.0),
                            child: const ColoredBox(color: Palette.dust),
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(width: 3 * Space.unit),
                  TvButton(
                      label: 'Previous page',
                      glyph: Glyph.previous,
                      showsLabel: false,
                      onPressed: () => _turn(-1)),
                  const SizedBox(width: Space.unit),
                  TvButton(
                      label: 'Next page',
                      glyph: Glyph.next,
                      showsLabel: false,
                      onPressed: () => _turn(1)),
                  const SizedBox(width: Space.unit),
                ],
                if (pages != null)
                  TvButton(
                      label: _whole ? 'Column width' : 'Whole page', onPressed: _toggleWhole),
              ],
            ),
            const Spacer(),
            Focus(
              focusNode: _page,
              autofocus: true,
              onKeyEvent: _onKey,
              onFocusChange: (focused) {
                if (!focused) _clearEntry();
              },
              child: SizedBox(
                height: _height,
                child: pages == null
                    ? const Center(child: PassingLight())
                    : Stack(
                        alignment: Alignment.center,
                        children: [
                          _view(),
                          if (_digits.isNotEmpty) _preview(pages.length),
                        ],
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _preview(int total) {
    final number = int.parse(_digits);
    return Positioned(
      bottom: 2 * Space.unit,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: Palette.teal.night,
          borderRadius: Space.controlCorners,
          border: Border.all(color: Palette.dust),
        ),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 12),
          child: Text(
            number < 1 || number > total
                ? 'Page $_digits: enter 1 to $total'
                : 'Page $_digits    OK to go    Back to cancel',
            style: Lettering.body,
          ),
        ),
      ),
    );
  }

  Widget _view() {
    final size = _sizeOf(_index);
    final image = _drawn[_index];
    return Listener(
      behavior: HitTestBehavior.opaque,
      onPointerSignal: (event) {
        if (event is PointerScrollEvent && event.scrollDelta.dy != 0) {
          _clearEntry();
          _scroll(event.scrollDelta.dy > 0 ? _step : -_step);
        }
      },
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          if (_scrollable) const SizedBox(width: _barGap + _barWidth),
          ClipRect(
            child: SizedBox(
              width: size.width,
              height: _height,
              child: Stack(
                clipBehavior: Clip.none,
                children: [
                  AnimatedPositioned(
                    key: ValueKey(_index), // A new page appears in place and does not slide in.
                    duration: Motion.of(context, Motion.selection),
                    top: size.height < _height ? (_height - size.height) / 2 : -_down,
                    width: size.width,
                    height: size.height,
                    child: image == null
                        ? ColoredBox(
                            color: Palette.dust.withValues(alpha: 0.2),
                            child: const Center(child: PassingLight()))
                        // White paper toned down, for a dim room.
                        : RawImage(
                            image: image,
                            fit: BoxFit.fill,
                            color: Palette.dust,
                            colorBlendMode: BlendMode.modulate,
                            filterQuality: FilterQuality.medium,
                          ),
                  ),
                ],
              ),
            ),
          ),
          // Page number lives in the header. This rail tracks only the
          // visible portion of the sheet, even in a one-page document.
          if (_scrollable) ...[
            const SizedBox(width: _barGap),
            PositionBar(first: _down, shown: _height, total: size.height),
          ],
        ],
      ),
    );
  }
}
