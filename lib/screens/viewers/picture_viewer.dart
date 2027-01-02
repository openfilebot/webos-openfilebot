import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart' show RenderImage;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../../app/services.dart';
import '../../content/content_service.dart';
import '../../core/errors.dart';
import '../../domain/media_item.dart';
import '../../domain/media_kind.dart';
import '../../remote/keys.dart';
import '../../state/opening.dart';
import '../../ui/copy.dart';
import '../../ui/glyphs.dart';
import '../../ui/look.dart';
import '../../ui/signs.dart';
import '../door_screen.dart';

/// One picture at a time, and the next without going back to the wall.
class PictureViewer extends StatefulWidget {
  const PictureViewer({super.key, required this.file});

  final ContentFile file;

  @override
  State<PictureViewer> createState() => _PictureViewerState();
}

class _PictureViewerState extends State<PictureViewer> {
  late final Services _services = ServicesScope.of(context);

  /// Pictures that open for this wallet, in the order of the wall.
  late final List<MediaItem> _items = _collection();
  late int _index = _items.indexWhere((item) => item.id == widget.file.item.id);

  /// The picture on screen and its neighbours. Null when opening one needs the person.
  final _loaded = <String, Future<Uint8List?>>{};

  /// Those already here, so that turning back shows them without a blank frame.
  final _here = <String, Uint8List>{};

  /// Being read now. Leaving stops them.
  final _reading = <ContentFile>{};
  final _pace = HoldPace();
  Timer? _hiding;
  bool _captioned = true;
  bool _locating = false;
  final _raster = GlobalKey();
  double _zoom = 1;
  Offset _shift = Offset.zero;

  static const _limit = 64 << 20;
  static const _zooms = [1.0, 2.0, 4.0];
  static const _step = 160.0;

  @override
  void initState() {
    super.initState();
    _loaded[widget.file.item.id] = _readAndClose(widget.file);
    _arrived();
  }

  @override
  void dispose() {
    _hiding?.cancel();
    for (final file in _reading) {
      file.close();
    }
    super.dispose();
  }

  MediaItem get _item => _items[_index];

  List<MediaItem> _collection() {
    final here = widget.file.item;
    return [
      for (final item in _services.library.room(MediaKind.image))
        if (item.id == here.id || _services.membership.opens(item)) item,
      // Opened from a list that has changed since.
      if (!_services.library.room(MediaKind.image).any((item) => item.id == here.id)) here,
    ];
  }

  Future<Uint8List?> _readAndClose(ContentFile file) async {
    if (!mounted) {
      file.close();
      return null;
    }
    _reading.add(file);
    try {
      final bytes = await file.readWhole(limit: _limit);
      _here[file.item.id] = bytes;
      unawaited(_services.pictures.add(file.item.id, bytes));
      return bytes;
    } finally {
      _reading.remove(file);
      file.close();
    }
  }

  /// Fetches a picture without asking anyone anything. Null means its door has to be shown.
  Future<Uint8List?> _fetch(MediaItem item) async {
    final opening = _services.opening(item);
    try {
      await opening.begin();
      if (opening.state case DoorOpen(:final file)) return await _readAndClose(file);
      return null;
    } finally {
      opening.dispose();
    }
  }

  void _load(MediaItem item) {
    if (_loaded.containsKey(item.id)) return;
    final loading = _loaded[item.id] = _fetch(item);
    loading.ignore(); // Whoever shows it handles the failure.
  }

  /// A new picture is on screen: caption it, and get its neighbours ready.
  void _arrived() {
    _zoom = 1;
    _shift = Offset.zero;
    _load(_item);
    final near = {
      for (final index in [_index - 1, _index, _index + 1])
        if (index >= 0 && index < _items.length) _items[index].id,
    };
    _loaded.removeWhere((id, _) => !near.contains(id));
    _here.removeWhere((id, _) => !near.contains(id));
    _services.library.remember(_item);
    _caption();
    // Only once this one has arrived, so that it does not have to share the connection.
    final index = _index;
    unawaited(_loaded[_item.id]!.then((bytes) {
      if (!mounted || index != _index) return;
      if (bytes == null) {
        unawaited(Navigator.of(context)
            .pushReplacement(FadeRoute<void>(builder: (_) => DoorScreen(item: _item))));
        return;
      }
      if (index + 1 < _items.length) _load(_items[index + 1]);
      if (index > 0) _load(_items[index - 1]);
    }, onError: (Object _) {}));
  }

  void _caption() {
    _hiding?.cancel();
    _locating = false;
    if (!_captioned) setState(() => _captioned = true);
    _hiding = Timer(const Duration(seconds: 4), () => setState(() => _captioned = false));
  }

  void _turn(int direction) {
    final next = _index + direction;
    if (next < 0 || next >= _items.length) {
      _caption(); // Shows "12 of 12", which says why nothing happened.
      return;
    }
    setState(() => _index = next);
    _arrived();
  }

  void _nextZoom() => _setZoom(_zooms[(_zooms.indexOf(_zoom) + 1) % _zooms.length]);

  void _setZoom(double zoom) {
    setState(() {
      _zoom = zoom;
      _shift = _within(_zoom == 1 ? Offset.zero : _shift);
    });
    _caption();
  }

  void _move(Offset by) {
    setState(() => _shift = _within(_shift + by));
    if (_captioned) {
      _caption();
    } else {
      _hiding?.cancel();
      _locating = true;
      _hiding = Timer(const Duration(seconds: 2), () => setState(() => _locating = false));
    }
  }

  /// The frame includes letterboxing. Only pan where the enlarged image
  /// actually extends past the TV edge, using the already decoded pixels.
  Offset _within(Offset shift) {
    final limit = _panLimit() ?? Offset.zero;
    return Offset(shift.dx.clamp(-limit.dx, limit.dx), shift.dy.clamp(-limit.dy, limit.dy));
  }

  Offset? _panLimit() {
    const stage = Stage.size;
    var fitted = stage;
    if (_item.mime != 'image/svg+xml') {
      final render = _raster.currentContext?.findRenderObject();
      final image = render is RenderImage ? render.image : null;
      if (image == null) return null;
      final size = Size(image.width.toDouble(), image.height.toDouble());
      fitted = applyBoxFit(BoxFit.contain, size, stage).destination;
    }
    final across = ((fitted.width * _zoom - stage.width) / 2).clamp(0.0, double.infinity);
    final down = ((fitted.height * _zoom - stage.height) / 2).clamp(0.0, double.infinity);
    return Offset(across, down);
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    // Keep arrows available for panning. Dedicated page keys still browse.
    final turn = switch (event.logicalKey) {
      LogicalKeyboardKey.channelDown || LogicalKeyboardKey.pageDown => 1,
      LogicalKeyboardKey.channelUp || LogicalKeyboardKey.pageUp => -1,
      LogicalKeyboardKey.home => -_index,
      LogicalKeyboardKey.end => _items.length - 1 - _index,
      _ => null,
    };
    if (turn != null) {
      if (turn != 0) _turn(turn);
      return KeyEventResult.handled;
    }
    final key = RemoteKey.of(event);
    if (_zoom > 1) {
      final step = _step * _pace.stepFor(event);
      final by = switch (key) {
        RemoteKey.left => Offset(step, 0),
        RemoteKey.right => Offset(-step, 0),
        RemoteKey.up => Offset(0, step),
        RemoteKey.down => Offset(0, -step),
        _ => null,
      };
      if (by != null) {
        _move(by);
        return KeyEventResult.handled;
      }
    }
    switch (key) {
      case RemoteKey.left || RemoteKey.previous || RemoteKey.rewind:
        _turn(-1);
      case RemoteKey.right || RemoteKey.next || RemoteKey.forward:
        _turn(1);
      case RemoteKey.up || RemoteKey.down:
        _caption();
      case RemoteKey.ok:
        if (event is KeyDownEvent) _nextZoom();
      case RemoteKey.stop:
        if (event is KeyDownEvent) unawaited(Navigator.of(context).maybePop());
      case _:
        return KeyEventResult.ignored;
    }
    return KeyEventResult.handled;
  }

  void _onWheel(PointerSignalEvent event) {
    if (event is! PointerScrollEvent || event.scrollDelta.dy == 0) return;
    final down = event.scrollDelta.dy > 0;
    _zoom > 1 ? _move(Offset(0, down ? -_step : _step)) : _turn(down ? 1 : -1);
  }

  @override
  Widget build(BuildContext context) => PopScope(
        canPop: _zoom == 1,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop && _zoom > 1) _setZoom(1);
        },
        child: _surface(),
      );

  Widget _surface() => Focus(
        autofocus: true,
        onKeyEvent: _onKey,
        child: Listener(
          behavior: HitTestBehavior.opaque,
          onPointerHover: (_) => _caption(),
          onPointerSignal: _onWheel,
          child: ColoredBox(
            color: Palette.soot,
            child: FutureBuilder<Uint8List?>(
              key: ValueKey(_item.id),
              future: _loaded[_item.id],
              initialData: _here[_item.id],
              builder: (context, loaded) {
                final bytes = loaded.data;
                final problem = switch (loaded.error) {
                  null => null,
                  final HavenException error => errorWords(error),
                  _ => _unreadable,
                };
                return Stack(
                  fit: StackFit.expand,
                  children: [
                    if (problem != null)
                      _Problem(problem)
                    else if (bytes == null)
                      const Center(child: PassingLight())
                    else
                      Semantics(
                        image: true,
                        label: _item.title,
                        child: AnimatedContainer(
                          duration: Motion.of(context, Motion.selection),
                          transformAlignment: Alignment.center,
                          transform: Matrix4.identity()
                            ..setEntry(0, 0, _zoom)
                            ..setEntry(1, 1, _zoom)
                            ..setEntry(0, 3, _shift.dx)
                            ..setEntry(1, 3, _shift.dy),
                          child: _Picture(
                            bytes: bytes,
                            rasterKey: _raster,
                            isSvg: _item.mime == 'image/svg+xml',
                          ),
                        ),
                      ),
                    if (_captioned) _bar(),
                    if (_zoom > 1 && (_captioned || _locating) && _item.mime != 'image/svg+xml')
                      if (_panLimit() case final limit?) _locator(limit),
                  ],
                );
              },
            ),
          ),
        ),
      );

  // A map of the pannable frame, not a second copy of the image. An axis
  // with letterboxing fills the map because there is no travel on that axis.
  Widget _locator(Offset limit) => Positioned(
        top: Space.edge,
        right: Space.side,
        child: IgnorePointer(
          child: Container(
            width: 176,
            height: 106,
            padding: const EdgeInsets.all(8),
            decoration: BoxDecoration(color: Palette.soot.withValues(alpha: 0.9),
                borderRadius: BorderRadius.circular(12)),
            child: ColoredBox(
              color: const Color(0xff447489),
              child: FractionallySizedBox(
                widthFactor: Stage.size.width / (Stage.size.width + 2 * limit.dx),
                heightFactor: Stage.size.height / (Stage.size.height + 2 * limit.dy),
                alignment: Alignment(
                  limit.dx == 0 ? 0 : -_shift.dx / limit.dx,
                  limit.dy == 0 ? 0 : -_shift.dy / limit.dy,
                ),
                child: DecoratedBox(
                  key: const ValueKey('picture-viewport'),
                  decoration: BoxDecoration(
                    color: Palette.chalk.withValues(alpha: 0.25),
                    border: Border.all(color: Palette.chalk, width: 4),
                  ),
                ),
              ),
            ),
          ),
        ),
      );

  Widget _bar() => Align(
        alignment: Alignment.bottomCenter,
        child: Container(
          width: double.infinity,
          decoration: BoxDecoration(gradient: LinearGradient(
            begin: Alignment.topCenter,
            end: Alignment.bottomCenter,
            colors: [Palette.soot.withValues(alpha: 0), Palette.soot.withValues(alpha: 0.91), Palette.soot],
            stops: const [0, 0.38, 1],
          )),
          padding: const EdgeInsets.fromLTRB(Space.side, 96, Space.side, Space.edge),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(_item.title,
                        maxLines: _zoom > 1 ? 1 : 2,
                        overflow: TextOverflow.ellipsis,
                        style: Lettering.body),
                    Text(_zoom == 1
                        ? (_items.length > 1 ? 'Left / Right to browse   ·   OK to zoom' : 'OK to zoom')
                        : '${_zoom.toInt()}×  ·  Arrows to move  ·  Back to fit',
                        style: Lettering.small),
                  ],
                ),
              ),
              const SizedBox(width: 3 * Space.unit),
              Text('${_index + 1} of ${_items.length}',
                  style: Lettering.small.copyWith(fontFeatures: Lettering.steady)),
              const SizedBox(width: 3 * Space.unit),
              _PointerButton(Glyph.back, 'Back',
                  () => unawaited(Navigator.of(context).maybePop())),
              if (_items.length > 1)
                _PointerButton(Glyph.previous, 'Previous picture', () => _turn(-1)),
              _PointerButton(Glyph.zoom, _zoom == 4 ? 'Fit picture' : 'Zoom', _nextZoom),
              if (_items.length > 1)
                _PointerButton(Glyph.next, 'Next picture', () => _turn(1)),
            ],
          ),
        ),
      );
}

const _unreadable = (
  heading: 'This picture cannot be shown',
  text: 'It arrived, but in a form this TV does not know.',
);

/// Shown in place of the picture, so the arrows still lead to its neighbours.
class _Problem extends StatelessWidget {
  const _Problem(this.words);

  final DoorWords words;

  @override
  Widget build(BuildContext context) => Center(
        child: SizedBox(
          width: 1100,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(words.heading, textAlign: TextAlign.center, style: Lettering.heading),
              const SizedBox(height: Space.unit),
              Text(words.text, textAlign: TextAlign.center, style: Lettering.body),
            ],
          ),
        ),
      );
}

class _Picture extends StatelessWidget {
  const _Picture({required this.bytes, required this.isSvg, required this.rasterKey});

  final Key rasterKey;

  final Uint8List bytes;
  final bool isSvg;

  @override
  Widget build(BuildContext context) {
    if (isSvg) {
      return SvgPicture.memory(bytes,
          fit: BoxFit.contain, placeholderBuilder: (_) => const Center(child: PassingLight()));
    }
    return Image(
      key: rasterKey,
      // Enough for a 4K panel. A camera original decoded in full could use a quarter of the
      // TV's memory.
      image: ResizeImage(MemoryImage(bytes),
          width: 3840, height: 2160, policy: ResizeImagePolicy.fit),
      fit: BoxFit.contain,
      excludeFromSemantics: true,
      errorBuilder: (_, _, _) => const _Problem(_unreadable),
    );
  }
}

/// For the pointer only. With the remote, the arrows and OK already do all of this directly.
class _PointerButton extends StatefulWidget {
  const _PointerButton(this.glyph, this.label, this.onPressed);

  final Glyph glyph;
  final String label;
  final VoidCallback onPressed;

  @override
  State<_PointerButton> createState() => _PointerButtonState();
}

class _PointerButtonState extends State<_PointerButton> {
  bool _lit = false;

  @override
  Widget build(BuildContext context) => MouseRegion(
        onEnter: (_) => setState(() => _lit = true),
        onExit: (_) => setState(() => _lit = false),
        child: Semantics(
          button: true,
          label: widget.label,
          child: GestureDetector(
            onTap: widget.onPressed,
            child: Container(
              width: 96,
              height: Space.target,
              margin: const EdgeInsets.only(left: Space.unit),
              alignment: Alignment.center,
              decoration: BoxDecoration(
                borderRadius: Space.controlCorners,
                color: _lit ? Palette.glow : Palette.panel,
                border: Border.all(
                    width: 2,
                    color: _lit ? Palette.glow : Palette.dust.withValues(alpha: 0.45)),
              ),
              child: GlyphIcon(widget.glyph,
                  color: _lit ? Palette.ink : Palette.chalk, size: 34),
            ),
          ),
        ),
      );
}
