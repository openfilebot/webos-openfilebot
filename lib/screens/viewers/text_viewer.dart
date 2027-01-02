import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../../app/services.dart';
import '../../content/content_service.dart';
import '../../core/errors.dart';
import '../../core/markdown.dart';
import '../../domain/media_kind.dart';
import '../../remote/keys.dart';
import '../../ui/copy.dart';
import '../../ui/look.dart';
import '../../ui/room_print.dart';
import '../../ui/selectable.dart';
import '../../ui/signs.dart';
import 'viewer.dart';

/// Text and Markdown in one column, at a size for reading from the sofa.
class TextViewer extends StatefulWidget {
  const TextViewer({super.key, required this.file});

  final ContentFile file;

  @override
  State<TextViewer> createState() => _TextViewerState();
}

class _TextViewerState extends State<TextViewer> {
  late final _settings = ServicesScope.of(context).settings;
  late final Future<List<MarkdownBlock>> _blocks = _read();
  final _scroll = ScrollController();
  final _page = FocusNode(debugLabel: 'page');
  final _pace = HoldPace();

  /// Changes when the length of the text on screen becomes known or changes.
  final _measured = ValueNotifier(0);

  static const _limit = 8 << 20;
  static const _sizes = [30.0, 38.0, 50.0];

  /// About 65 characters at each size.
  static const _widths = [1000.0, 1240.0, 1560.0];

  @override
  void dispose() {
    widget.file.close();
    _scroll.dispose();
    _page.dispose();
    _measured.dispose();
    super.dispose();
  }

  Future<List<MarkdownBlock>> _read() async {
    try {
      final bytes = await widget.file.readWhole(limit: _limit);
      return await _parse(bytes, widget.file.item.documentFormat == DocumentFormat.markdown);
    } finally {
      widget.file.close();
    }
  }

  /// In another isolate: a very long or hostile document must not hold up the remote.
  static Future<List<MarkdownBlock>> _parse(Uint8List bytes, bool isMarkdown) =>
      Isolate.run(() {
        final text = decodeText(bytes);
        return isMarkdown ? parseMarkdown(text) : plainBlocks(text);
      });

  void _changeSize() => unawaited(_settings.setTextSize(_settings.textSize + 1));

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent || !_scroll.hasClients) return KeyEventResult.ignored;
    final position = _scroll.position;
    final page = position.viewportDimension * 0.86; // A line or two stays, to find one's place.
    final line = _sizes[_settings.textSize] * 1.55 * 3 * _pace.stepFor(event);
    // Document navigation stays local: these keys are not media transport commands.
    if (event.logicalKey == LogicalKeyboardKey.home || event.logicalKey == LogicalKeyboardKey.end) {
      _scroll.jumpTo(event.logicalKey == LogicalKeyboardKey.home ? 0 : position.maxScrollExtent);
      return KeyEventResult.handled;
    }
    final key = switch (event.logicalKey) {
      LogicalKeyboardKey.pageUp || LogicalKeyboardKey.channelUp => RemoteKey.previous,
      LogicalKeyboardKey.pageDown || LogicalKeyboardKey.channelDown => RemoteKey.next,
      _ => RemoteKey.of(event),
    };
    final by = switch (key) {
      RemoteKey.up => -line,
      RemoteKey.down => line,
      RemoteKey.left || RemoteKey.rewind || RemoteKey.previous => -page,
      RemoteKey.right || RemoteKey.forward || RemoteKey.next => page,
      RemoteKey.ok => 0.0,
      _ => null,
    };
    if (by == null) return KeyEventResult.ignored;
    if (by == 0) {
      if (event is KeyDownEvent) _changeSize();
      return KeyEventResult.handled;
    }
    // From the top, a fresh press up reaches the buttons.
    if (key == RemoteKey.up && position.pixels <= 0 && event is KeyDownEvent) {
      return KeyEventResult.ignored;
    }
    final to = (position.pixels + by).clamp(0.0, position.maxScrollExtent);
    final time = Motion.of(context, Motion.selection);
    time == Duration.zero
        ? _scroll.jumpTo(to)
        : unawaited(_scroll.animateTo(to, duration: time, curve: Curves.easeOut));
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) => ColoredBox(
        color: Palette.teal.night,
        child: FutureBuilder(
          future: _blocks,
          builder: (context, read) {
            if (read.error case final error?) {
              return ViewerProblem(
                  words: errorWords(error is HavenException
                      ? error
                      : const HavenException(HavenErrorCode.unsupportedFormat, '')));
            }
            if (read.data?.isEmpty ?? false) {
              return SafeFrame(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    const SizedBox(
                      width: 600,
                      height: 312,
                      child: RoomPrint(kind: MediaKind.document),
                    ),
                    const SizedBox(height: 3 * Space.unit),
                    Text(widget.file.item.title, maxLines: 2, overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center, style: Lettering.heading),
                    const SizedBox(height: Space.unit),
                    const Text('This document is empty.', style: Lettering.body),
                    const SizedBox(height: 3 * Space.unit),
                    const BackButtonLine(autofocus: true),
                  ],
                ),
              );
            }
            return SafeFrame(
              child: Column(
                children: [
                  _topLine(),
                  const SizedBox(height: 2 * Space.unit),
                  Expanded(
                    child: switch (read.data) {
                      null => const Center(child: PassingLight()),
                      final blocks => _text(blocks),
                    },
                  ),
                  if (read.data?.isNotEmpty ?? false) _readingGuide(),
                ],
              ),
            );
          },
        ),
      );

  Widget _readingGuide() => ListenableBuilder(
        listenable: Listenable.merge([_scroll, _measured, _page]),
        builder: (context, _) {
          if (!_scroll.hasClients || !_scroll.position.hasContentDimensions) {
            return const SizedBox(height: 60);
          }
          final position = _scroll.position;
          final extent = position.maxScrollExtent;
          final progress = switch (extent) {
            <= 0 => '',
            _ when position.pixels <= 0 => 'Start of document',
            _ when position.pixels >= extent => 'End of document',
            _ => '${(100 * position.pixels / extent).round().clamp(1, 99)}%',
          };
          return Container(
            height: 60,
            decoration: const BoxDecoration(
              border: Border(top: BorderSide(color: Color(0xff526795), width: 2)),
            ),
            child: Row(
              children: [
                if (_page.hasFocus) ...[
                  if (extent > 0) ...[
                    const Text('Left/Right or CH±: page', style: Lettering.small),
                    const SizedBox(width: 4 * Space.unit),
                  ],
                  const Text('OK: text size', style: Lettering.small),
                ],
                const Spacer(),
                Text(progress, style: Lettering.small.copyWith(fontFeatures: Lettering.steady)),
              ],
            ),
          );
        },
      );

  Widget _topLine() => Row(
        children: [
          const BackButtonLine(),
          const SizedBox(width: 3 * Space.unit),
          Expanded(
            child: Text(widget.file.item.title,
                maxLines: 1, overflow: TextOverflow.ellipsis, style: Lettering.body),
          ),
          const SizedBox(width: 3 * Space.unit),
          ListenableBuilder(
            listenable: _settings,
            builder: (context, _) {
              const labels = ['Small', 'Medium', 'Large'];
              return TvButton(
                label: 'Text size: ${labels[_settings.textSize]}',
                onPressed: _changeSize,
              );
            },
          ),
        ],
      );

  Widget _text(List<MarkdownBlock> blocks) => Focus(
        focusNode: _page,
        autofocus: true,
        onKeyEvent: _onKey,
        child: ListenableBuilder(
          listenable: _settings,
          builder: (context, _) {
            final size = _sizes[_settings.textSize];
            return Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                const SizedBox(width: 4 * Space.unit + 8),
                SizedBox(
                  width: _widths[_settings.textSize],
                  child: NotificationListener<ScrollMetricsNotification>(
                    onNotification: (_) {
                      _measured.value++;
                      return false;
                    },
                    child: ListView.builder(
                      controller: _scroll,
                      // The guide already has its own space outside the viewport.
                      padding: EdgeInsets.zero,
                      itemCount: blocks.length,
                      itemBuilder: (context, index) => _Block(blocks[index], size),
                    ),
                  ),
                ),
                const SizedBox(width: 4 * Space.unit),
                ListenableBuilder(
                  listenable: Listenable.merge([_scroll, _measured]),
                  builder: (context, _) {
                    if (!_scroll.hasClients || !_scroll.position.hasContentDimensions) {
                      return const SizedBox(width: 8);
                    }
                    final position = _scroll.position;
                    return SizedBox(
                      width: 8,
                      child: PositionBar(
                        first: max(0, position.pixels),
                        shown: position.viewportDimension,
                        total: position.maxScrollExtent + position.viewportDimension,
                      ),
                    );
                  },
                ),
              ],
            );
          },
        ),
      );
}

/// Text files say nothing about their encoding. UTF-8 is by far the most common, and UTF-16 marks
/// itself.
String decodeText(Uint8List bytes) {
  if (bytes.length >= 2 &&
      ((bytes[0] == 0xff && bytes[1] == 0xfe) || (bytes[0] == 0xfe && bytes[1] == 0xff))) {
    final view = ByteData.sublistView(bytes);
    final endian = bytes[0] == 0xff ? Endian.little : Endian.big;
    return String.fromCharCodes([
      for (var at = 2; at + 1 < bytes.length; at += 2) view.getUint16(at, endian),
    ]);
  }
  final hasMark =
      bytes.length >= 3 && bytes[0] == 0xef && bytes[1] == 0xbb && bytes[2] == 0xbf;
  return utf8.decode(hasMark ? Uint8List.sublistView(bytes, 3) : bytes, allowMalformed: true);
}

/// Plain text keeps its own line breaks. It is cut into short pieces, so that only what is on
/// screen has to be laid out.
List<MarkdownBlock> plainBlocks(String text) {
  const longest = 2000; // Some files are a single line, megabytes long.
  final lines = [
    for (final line in text.replaceAll('\r\n', '\n').replaceAll('\r', '\n').split('\n'))
      if (line.length <= longest)
        line
      else
        for (var at = 0; at < line.length; at += longest)
          line.substring(at, min(at + longest, line.length)),
  ];
  const most = 12;
  return [
    for (var start = 0; start < lines.length; start += most)
      if (lines.skip(start).take(most).join('\n') case final piece
          when lines.length > 1 || piece.trim().isNotEmpty)
        ParagraphBlock([(text: piece, bold: false, italic: false, code: false)]),
  ];
}

class _Block extends StatelessWidget {
  const _Block(this.block, this.size);

  final MarkdownBlock block;
  final double size;

  /// A little less than chalk: a full screen of text is a lot of light.
  static const _color = Color(0xFFE3D8D1);

  @override
  Widget build(BuildContext context) {
    final style = TextStyle(fontSize: size, height: 1.55, color: _color);
    return switch (block) {
      HeadingBlock(:final level, :final spans) => Padding(
          padding: EdgeInsets.only(top: size * 0.9, bottom: size * 0.35),
          child: _spans(
              spans,
              style.copyWith(
                  fontSize: size * const [1.7, 1.4, 1.2, 1.1, 1, 1][level - 1],
                  height: 1.25,
                  fontWeight: FontWeight.w700,
                  color: Palette.chalk)),
        ),
      ParagraphBlock(:final spans) =>
        Padding(padding: EdgeInsets.only(bottom: size * 0.6), child: _spans(spans, style)),
      ListItemBlock(:final marker, :final depth, :final spans) => Padding(
          padding: EdgeInsets.only(left: size * 1.2 * depth, bottom: size * 0.3),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(width: size * 1.4, child: Text(marker, style: style)),
              Expanded(child: _spans(spans, style)),
            ],
          ),
        ),
      QuoteBlock(:final spans) => Container(
          margin: EdgeInsets.only(bottom: size * 0.6),
          padding: EdgeInsets.only(left: size),
          decoration: const BoxDecoration(
              border: Border(left: BorderSide(width: 6, color: Palette.dust))),
          child: _spans(spans, style.copyWith(color: Palette.dust)),
        ),
      LiteralBlock(:final text) => Container(
          width: double.infinity,
          margin: EdgeInsets.only(bottom: size * 0.6),
          padding: EdgeInsets.all(size * 0.6),
          color: Palette.teal.full,
          child: Text(text, style: _mono(style)),
        ),
      RuleBlock() => Padding(
          padding: EdgeInsets.symmetric(vertical: size * 0.8),
          child: ColoredBox(
              color: Palette.dust.withValues(alpha: 0.5), child: const SizedBox(height: 3)),
        ),
    };
  }

  static TextStyle _mono(TextStyle style) => style.copyWith(
      fontFamily: 'monospace', fontSize: max(28, style.fontSize! * 0.86), height: 1.45);

  static Widget _spans(List<MarkdownSpan> spans, TextStyle style) => Text.rich(TextSpan(
        style: style,
        children: [
          for (final span in spans)
            TextSpan(
              text: span.text,
              style: (span.code ? _mono(style) : style).copyWith(
                fontWeight: span.bold ? FontWeight.w700 : null,
                fontStyle: span.italic ? FontStyle.italic : null,
              ),
            ),
        ],
      ));
}
