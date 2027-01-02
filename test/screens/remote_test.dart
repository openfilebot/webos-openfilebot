import 'dart:async';
import 'dart:convert';

import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:haven_lgtv_openfilebot/app/config.dart';
import 'package:haven_lgtv_openfilebot/app/haven_app.dart';
import 'package:haven_lgtv_openfilebot/app/services.dart';
import 'package:haven_lgtv_openfilebot/core/errors.dart';
import 'package:haven_lgtv_openfilebot/domain/media_kind.dart';
import 'package:haven_lgtv_openfilebot/remote/item_cursor.dart';
import 'package:haven_lgtv_openfilebot/screens/add_tokens_screen.dart';
import 'package:haven_lgtv_openfilebot/screens/pin_screen.dart';
import 'package:haven_lgtv_openfilebot/screens/plan_screen.dart';
import 'package:haven_lgtv_openfilebot/screens/room_screen.dart';
import 'package:haven_lgtv_openfilebot/screens/search_screen.dart';
import 'package:haven_lgtv_openfilebot/screens/viewers/text_viewer.dart';
import 'package:haven_lgtv_openfilebot/ui/copy.dart';
import 'package:haven_lgtv_openfilebot/ui/look.dart';
import 'package:haven_lgtv_openfilebot/ui/qr_code.dart';
import 'package:haven_lgtv_openfilebot/ui/room_print.dart' show RoomPrint;
import 'package:haven_lgtv_openfilebot/ui/selectable.dart';

import '../support/fakes.dart';

/// An index row for a members-only film: two tokens of `community` open it.
Map<String, Object?> sealedRow(String title, {String contract = community}) {
  final row = indexRow(title, 1);
  (row['attributes'] as List).add({
    'name': 'gate',
    'type': 'str',
    'value': jsonEncode({
      'version': 3,
      'chain': 'EthMainnet',
      'tokenAddress': contract,
      'threshold': '2000000000000000000',
      'epoch': 670,
      'encryptedAesKey': 'AAAA',
    }),
  });
  return row;
}

/// Drives the app the way a remote does.
void main() {
  /// Calls the app makes to the TV itself.
  late List<String> system;

  Future<Services> start(WidgetTester tester,
      {List<Map<String, Object?>>? rows, MemoryStore? store, FakeEvm? evm, FakeArkiv? index}) async {
    system = [];
    tester.view
      ..physicalSize = const Size(1920, 1080)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform,
        (call) async {
      system.add(call.method);
      return null;
    });
    final services = fakeServices(
      index: index,
      store: store,
      evm: evm,
      rows: rows ??
          [
            for (var i = 1; i <= 9; i++) indexRow('Film $i', 1),
            indexRow('Song', 4),
            for (var i = 1; i <= 7; i++) indexRow('Photo $i', 8),
            indexRow('Letter', 12),
            indexRow('Notes', 13),
          ],
    );
    await services.settings.load();
    await tester.pumpWidget(HavenApp(start: () async => services));
    await tester.pumpAndSettle();
    return services;
  }

  Future<void> press(WidgetTester tester, LogicalKeyboardKey key, [int times = 1]) async {
    for (var i = 0; i < times; i++) {
      await tester.sendKeyEvent(key);
      await tester.pumpAndSettle();
    }
    await tester.pump(const Duration(milliseconds: 300)); // Longer than one press of Back.
  }

  const ok = LogicalKeyboardKey.enter;
  const back = LogicalKeyboardKey.escape;
  const up = LogicalKeyboardKey.arrowUp;
  const down = LogicalKeyboardKey.arrowDown;
  const left = LogicalKeyboardKey.arrowLeft;
  const right = LogicalKeyboardKey.arrowRight;

  MediaKind? room(WidgetTester tester) {
    final found = find.byType(RoomScreen);
    return found.evaluate().isEmpty ? null : tester.widget<RoomScreen>(found).kind;
  }

  testWidgets('home and settings show the library and version without a wordmark', (tester) async {
    final brand = find.textContaining(RegExp('Haven|OpenFileBot', caseSensitive: false));
    await tester.pumpWidget(const Directionality(
      textDirection: TextDirection.ltr,
      child: Stage(child: UnlitPlan()),
    ));
    expect(brand, findsNothing);
    await start(tester);
    expect(brand, findsNothing);
    final search = find.ancestor(of: find.text('Search'), matching: find.byType(Selectable));
    expect(tester.getTopLeft(search).dx, Space.side);
    await tester.tap(find.text('Settings'));
    await tester.pumpAndSettle();
    await press(tester, down, 4);
    final version = find.text('Version ${AppConfig.version}');
    expect(version, findsOneWidget);
    expect(tester.getBottomLeft(version).dy, lessThanOrEqualTo(Stage.size.height - Space.edge));
    expect(brand, findsNothing);
    await press(tester, back);
    expect(find.byType(PlanScreen), findsOneWidget);
  });

  testWidgets('short audio shelves stay centred and preview hovered spines horizontally', (tester) async {
    const long = 'Beneath the sky: a long recording from the northern coast, part two';
    await start(tester, rows: [indexRow('A song', 4), indexRow(long, 4)]);
    await tester.tap(find.text('Audio'));
    await tester.pumpAndSettle();
    Finder card(String title) => find.ancestor(of: find.text(title), matching: find.byType(CursorItem));
    final first = card('A song');
    final second = find.text(long);
    expect(tester.getCenter(first).dx, closeTo(Stage.size.width / 2, 1));
    final pointer = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(pointer.removePointer);
    await pointer.addPointer(location: const Offset(4, 4));
    await pointer.moveTo(tester.getCenter(second));
    await tester.pumpAndSettle();
    expect(second, findsNWidgets(2));
    expect(tester.getSize(second.last).width, greaterThan(tester.getSize(second.last).height));
    await pointer.moveTo(const Offset(4, 4));
    await tester.pumpAndSettle();
    expect(second, findsOneWidget);
    await press(tester, right);
    expect(tester.getCenter(card(long)).dx, closeTo(Stage.size.width / 2, 1));
    await press(tester, left);
    expect(tester.getCenter(first).dx, closeTo(Stage.size.width / 2, 1));
    await press(tester, back);
    expect(find.byType(PlanScreen), findsOneWidget);
  });

  testWidgets('bookmarks follow selection and respect the saved places setting', (tester) async {
    final services = await start(tester);
    for (final kind in [MediaKind.video, MediaKind.audio]) {
      await services.places.save(services.library.room(kind).first.id,
          const Duration(minutes: 12), const Duration(hours: 1));
    }
    const label = 'Saved at 12:00   ·   48:00 left';
    await press(tester, ok);
    expect(find.text(label), findsOneWidget);
    final print = find.byType(RoomPrint);
    expect(tester.getBottomLeft(print).dy, lessThan(tester.getTopLeft(find.text(label)).dy));
    final pointer = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await pointer.addPointer(location: const Offset(4, 4));
    await pointer.moveTo(tester.getCenter(find.text(services.library.room(MediaKind.video)[1].title)));
    await tester.pumpAndSettle();
    expect(find.text(label), findsNothing);
    await pointer.moveTo(const Offset(4, 4));
    await tester.pumpAndSettle();
    expect(find.text(label), findsOneWidget);
    await pointer.removePointer();
    await press(tester, down);
    expect(find.text(label), findsNothing);
    await press(tester, up);
    expect(find.text(label), findsOneWidget);
    await services.settings.setRemembersPlaces(false);
    await tester.pumpAndSettle();
    expect(find.text(label), findsNothing);
    await services.settings.setRemembersPlaces(true);
    await press(tester, back);
    for (final key in [down, down, left, left, ok]) {
      await press(tester, key);
    }
    expect(room(tester), MediaKind.audio);
    expect(find.text(label), findsOneWidget);
    await services.places.forgetAll();
    await tester.pumpAndSettle();
    expect(find.text(label), findsNothing);
  });

  testWidgets('every room is reached with the arrows and left with Back', (tester) async {
    await start(tester);
    expect(find.byType(RoomPrint), findsNWidgets(5));
    expect(find.byType(Selectable), findsNWidgets(9));
    for (final (kind, path) in [
      (MediaKind.video, <LogicalKeyboardKey>[]),
      (MediaKind.image, [right]),
      // Through the hall, then as far left as it goes, so that text widths do not matter.
      (MediaKind.audio, [down, down, left, left]),
      (MediaKind.document, [right]),
      (MediaKind.other, [right]),
    ]) {
      for (final key in path) {
        await press(tester, key);
      }
      await press(tester, ok);
      expect(room(tester), kind);
      await press(tester, back);
      expect(room(tester), isNull);
      expect(find.byType(PlanScreen), findsOneWidget);
    }
    expect(system, isNot(contains('SystemNavigator.pop')));
  });

  testWidgets('on the main screen Back goes to the TV, once, however it arrives', (tester) async {
    await start(tester);
    await tester.sendKeyEvent(back);
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(system.where((call) => call == 'SystemNavigator.pop'), hasLength(1));
    await tester.pump(const Duration(milliseconds: 300));
  });

  testWidgets('a room remembers its place, and stops at its ends', (tester) async {
    await start(tester);
    await press(tester, ok);
    expect(find.text('1 of 9'), findsOneWidget);
    await press(tester, down, 20);
    expect(find.text('9 of 9'), findsOneWidget);
    await press(tester, up, 2);
    expect(find.text('7 of 9'), findsOneWidget);
  });

  Future<void> openNote(WidgetTester tester, String text) async {
    final services = await start(tester);
    (services.content as FakeContent).document = text;
    final documents = find.ancestor(
        of: find.text(roomName(MediaKind.document)), matching: find.byType(Selectable));
    await tester.tap(documents);
    await tester.pumpAndSettle();
    await press(tester, down);
    expect(find.text('2 of 2'), findsOneWidget);
    // Not `press`: the working light would keep it waiting. The text is read in another isolate,
    // so real time has to pass.
    await tester.sendKeyEvent(ok);
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.runAsync(() => Future<void>.delayed(const Duration(seconds: 1)));
    await tester.pumpAndSettle();
    expect(find.byType(TextViewer), findsOneWidget);
  }

  testWidgets('a fitting note only offers paging when enlarged beyond the viewport', (tester) async {
    await openNote(tester, List.generate(8, (i) => 'Station $i').join('\n\n'));
    final list = find.descendant(of: find.byType(TextViewer), matching: find.byType(ListView));
    final scroll = tester.widget<ListView>(list).controller!;
    expect(scroll.position.maxScrollExtent, 0);
    expect(find.textContaining('CH±'), findsNothing);
    await press(tester, ok);
    expect(scroll.position.maxScrollExtent, greaterThan(0));
    expect(find.textContaining('CH±'), findsOneWidget);
    await tester.tap(find.text('Text size: Large'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(find.text('Text size: Small'), findsOneWidget);
    expect(scroll.position.maxScrollExtent, 0);
    await press(tester, back);
    expect(find.text('2 of 2'), findsOneWidget);
  });

  testWidgets('an empty note offers Back rather than resizing absent text', (tester) async {
    await openNote(tester, '');
    expect(find.text('This document is empty.'), findsOneWidget);
    expect(find.textContaining('Text size:'), findsNothing);
    await press(tester, ok);
    expect(find.text('2 of 2'), findsOneWidget);
  });

  testWidgets('a document opens and Back returns to it', (tester) async {
    await openNote(tester, 'Once upon a time.\n\n${List.generate(80, (i) => 'Line $i').join('\n\n')}');
    expect(find.textContaining('Once upon a time.', findRichText: true), findsOneWidget);
    final list = find.descendant(of: find.byType(TextViewer), matching: find.byType(ListView));
    final scroll = tester.widget<ListView>(list).controller!;
    await press(tester, LogicalKeyboardKey.pageUp);
    expect(scroll.offset, 0);
    await press(tester, LogicalKeyboardKey.pageDown);
    expect(scroll.offset, greaterThan(0));
    final firstTurn = scroll.offset;
    expect(find.textContaining('%'), findsOneWidget);
    await press(tester, LogicalKeyboardKey.channelUp);
    expect(scroll.offset, 0);
    expect(find.text('Start of document'), findsOneWidget);
    await press(tester, LogicalKeyboardKey.channelDown);
    expect(scroll.offset, closeTo(firstTurn, 1));
    await press(tester, LogicalKeyboardKey.end);
    expect(scroll.offset, greaterThan(firstTurn));
    await press(tester, LogicalKeyboardKey.channelDown);
    expect(find.text('End of document'), findsOneWidget);
    await press(tester, LogicalKeyboardKey.home);
    expect(scroll.offset, 0);
    await press(tester, right);
    expect(scroll.offset, closeTo(firstTurn, 1));
    expect(find.text('Text size: Medium'), findsOneWidget);
    await press(tester, ok);
    expect(find.text('Text size: Large'), findsOneWidget);
    expect(find.textContaining('CH±'), findsOneWidget);
    await press(tester, back);
    expect(find.text('2 of 2'), findsOneWidget);
  });

  testWidgets('wall paging follows the column and stops inside a partial row', (tester) async {
    await start(tester, rows: [for (var i = 0; i < 14; i++) indexRow('Frame $i', 8)]);
    await tester.tap(find.text(roomName(MediaKind.image)));
    await tester.pumpAndSettle();
    final cursor = tester.widget<CursorPane>(find.byType(CursorPane)).cursor;
    await press(tester, right, 3);
    await press(tester, LogicalKeyboardKey.pageDown);
    expect(cursor.index, 11);
    await press(tester, LogicalKeyboardKey.channelDown, 2);
    expect(cursor.index, 13);
    await press(tester, LogicalKeyboardKey.channelUp);
    expect(cursor.index, 5);
    await press(tester, LogicalKeyboardKey.home);
    expect(cursor.index, 0);
    await press(tester, LogicalKeyboardKey.end);
    expect(cursor.index, 13);
    await press(tester, left);
    expect(cursor.index, 12);
  });

  testWidgets('page keys move through results without editing or opening a title', (tester) async {
    await start(tester, rows: [for (var i = 0; i < 18; i++) indexRow('Film $i', 1)]);
    await tester.tap(find.text('Search'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF, character: 'f');
    await tester.pumpAndSettle();
    await press(tester, right, 6);
    final cursor = tester.widget<CursorPane>(find.byType(CursorPane)).cursor;
    await press(tester, LogicalKeyboardKey.pageDown);
    expect(cursor.index, 8);
    await press(tester, LogicalKeyboardKey.pageUp, 2);
    expect(cursor.index, 0);
    await press(tester, down);
    expect(cursor.index, 1);
    expect(find.text('18 results'), findsOneWidget);
  });

  testWidgets('picture browsing uses only previews already in memory', (tester) async {
    final services = await start(tester);
    await press(tester, right);
    await press(tester, ok);
    await press(tester, down);
    expect(find.text('5 of 7'), findsOneWidget);
    final pointer = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(pointer.removePointer);
    await pointer.addPointer(location: const Offset(4, 4));
    await pointer.moveTo(tester.getCenter(find.text('Photo 2')));
    await tester.pumpAndSettle();
    expect(find.byType(RawImage), findsNothing);
    final id = services.library.room(MediaKind.image).first.id;
    final bytes = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAAC0AAAAPCAIAAAD/HNHwAAAANUlEQVQ4y2P8/59hMACWt98G2gkQd7z7PtBOGHUHNne8HSTuGCzhMeqOwemO0XQ66o4h4A4AQlYcujfBenEAAAAASUVORK5CYII=');
    await tester.runAsync(() => services.pictures.add(id, bytes));
    await tester.pumpAndSettle();
    expect(tester.widget<RawImage>(find.byType(RawImage)).fit, BoxFit.contain);
    services.pictures.forgetAll();
    await tester.pumpAndSettle();
    expect(find.byType(RawImage), findsNothing);
    expect(find.text('Photo 1'), findsOneWidget);
    expect((services.content as FakeContent).opened, isEmpty);
    await press(tester, back);
    expect(find.byType(PlanScreen), findsOneWidget);
  });

  for (final portrait in [true, false]) {
    final shape = portrait ? 'portrait' : 'panorama';
    testWidgets('pan stays on the fitted $shape', (tester) async {
      final services = await start(tester, rows: [
        for (var i = 1; i <= 4; i++) indexRow('Study $i', 8),
      ]);
      // Synthetic 15x45 and 45x15 gradient PNGs, not network images.
      final bytes = base64Decode(portrait
          ? 'iVBORw0KGgoAAAANSUhEUgAAAA8AAAAtCAIAAAD+0KYgAAAAPElEQVRIx2NkYPjPQDRgYWX4RYJqtkGjmpXh9yBxyagvR3056stRXw4Fd4/6chD7kvEnAysJqkmo5RkYAEkjLacCg/aSAAAAAElFTkSuQmCC'
          : 'iVBORw0KGgoAAAANSUhEUgAAAC0AAAAPCAIAAAD/HNHwAAAANUlEQVQ4y2P8/59hMACWt98G2gkQd7z7PtBOGHUHNne8HSTuGCzhMeqOwemO0XQ66o4h4A4AQlYcujfBenEAAAAASUVORK5CYII=');
      (services.content as FakeContent).document = String.fromCharCodes(bytes);
      await press(tester, right);
      await press(tester, ok);
      await press(tester, ok);
      final picture = find.byType(RawImage);
      for (var i = 0; i < 20; i++) {
        if (picture.evaluate().isNotEmpty && tester.widget<RawImage>(picture).image != null) break;
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump();
      }
      expect(tester.widget<RawImage>(picture).image, isNotNull);
      expect(find.textContaining('OK to zoom'), findsOneWidget);
      final viewport = find.byKey(const ValueKey('picture-viewport'));
      expect(viewport, findsNothing);
      await tester.tap(find.bySemanticsLabel('Zoom'), kind: PointerDeviceKind.mouse);
      await tester.pumpAndSettle();
      final initial = tester.getRect(viewport);
      expect(initial.width, closeTo(portrait ? 160 : 80, 0.1));
      await tester.pump(const Duration(seconds: 5));
      expect(viewport, findsNothing);
      await press(tester, right, 7);
      await press(tester, down, 5);
      final moved = tester.getRect(viewport);
      expect(moved.left - initial.left, closeTo(portrait ? 0 : 40, 0.1));
      expect(moved.top, greaterThan(initial.top));
      expect(find.textContaining('Back to fit'), findsNothing);
      await tester.pump(const Duration(seconds: 3));
      expect(viewport, findsNothing);
      final center = tester.getCenter(picture);
      // Portrait at 2x is still narrower than the TV. The panorama at 2x
      // is only 200 pixels taller, so it has 100 pixels of vertical travel.
      expect(center.dx, closeTo(portrait ? 960 : 0, 1));
      expect(center.dy, closeTo(portrait ? 0 : 440, 1));
      await press(tester, ok);
      expect(tester.getSize(viewport).height, lessThan(initial.height));
      await press(tester, back);
      expect(viewport, findsNothing);
      expect(find.textContaining('OK to zoom'), findsOneWidget);
      await press(tester, ok);
      await press(tester, LogicalKeyboardKey.channelDown);
      expect(find.text('2 of 4'), findsOneWidget);
      expect(find.textContaining('Back to fit'), findsNothing);
      await press(tester, LogicalKeyboardKey.end);
      await press(tester, LogicalKeyboardKey.pageDown);
      expect(find.text('4 of 4'), findsOneWidget);
      await press(tester, LogicalKeyboardKey.channelUp);
      expect(find.text('3 of 4'), findsOneWidget);
      await press(tester, LogicalKeyboardKey.home);
      await press(tester, LogicalKeyboardKey.pageUp);
      expect(find.text('1 of 4'), findsOneWidget);
      await press(tester, back);
    });
  }

  testWidgets('Back fits a magnified picture before leaving the viewer', (tester) async {
    await start(tester, rows: [indexRow('Photo', 8)]);
    await press(tester, right);
    await press(tester, ok);
    await press(tester, ok);
    await press(tester, ok);
    expect(find.textContaining('2×'), findsOneWidget);
    await press(tester, ok);
    await press(tester, right);
    expect(find.textContaining('4×'), findsOneWidget);
    await press(tester, back);
    expect(find.textContaining('Back to fit'), findsNothing);
    expect(find.text('1 of 1'), findsOneWidget);
    await press(tester, back);
    expect(room(tester), MediaKind.image);
  });

  testWidgets('the pointer takes the light and a click opens', (tester) async {
    await start(tester);
    final pointer = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(pointer.removePointer);
    await pointer.addPointer(location: const Offset(4, 4));
    final pictures = roomPlaces[MediaKind.image]!.center;
    await pointer.moveTo(pictures);
    await tester.pumpAndSettle();
    await pointer.down(pictures);
    await pointer.up();
    await tester.pumpAndSettle();
    expect(room(tester), MediaKind.image);
  });

  testWidgets('the wheel moves in its own direction', (tester) async {
    await start(tester);
    await press(tester, ok);
    final pointer = TestPointer(1, PointerDeviceKind.mouse)..hover(const Offset(600, 600));
    await tester.sendEventToBinding(pointer.scroll(const Offset(0, 100)));
    await tester.pumpAndSettle();
    expect(find.text('2 of 9'), findsOneWidget);
    await tester.sendEventToBinding(pointer.scroll(const Offset(0, -100)));
    await tester.pumpAndSettle();
    expect(find.text('1 of 9'), findsOneWidget);
  });

  testWidgets('keys the app does not use do nothing', (tester) async {
    await start(tester);
    for (final key in [
      LogicalKeyboardKey.f1,
      LogicalKeyboardKey.home,
      LogicalKeyboardKey.keyQ,
      LogicalKeyboardKey.digit5,
    ]) {
      await press(tester, key);
    }
    expect(find.byType(PlanScreen), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('search says when there is nothing, and finds things by keyboard', (tester) async {
    await start(tester);
    await press(tester, down);
    final search =
        find.ancestor(of: find.text('Search'), matching: find.byType(Selectable));
    await tester.tap(search);
    await tester.pumpAndSettle();
    expect(find.byType(SearchScreen), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyQ, character: 'q');
    await tester.pumpAndSettle();
    expect(find.textContaining('Nothing found'), findsOneWidget);
    await press(tester, LogicalKeyboardKey.backspace);
    for (final (key, letter) in [
      (LogicalKeyboardKey.keyS, 's'),
      (LogicalKeyboardKey.keyO, 'o'),
      (LogicalKeyboardKey.keyN, 'n'),
    ]) {
      await tester.sendKeyEvent(key, character: letter);
    }
    await tester.pumpAndSettle();
    expect(find.text('Song'), findsOneWidget);
  });

  testWidgets('a miss while browsing keeps the pad ready to correct the query', (tester) async {
    await start(tester, rows: [indexRow('Film', 1)]);
    await tester.tap(find.text('Search'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF, character: 'f');
    await tester.pumpAndSettle();
    await press(tester, right, 6);
    expect(tester.widget<CursorPane>(find.byType(CursorPane)).focusNode!.hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyQ, character: 'q');
    await tester.pumpAndSettle();
    expect(find.textContaining('Nothing found'), findsOneWidget);
    await press(tester, LogicalKeyboardKey.backspace);
    expect(find.text('Film'), findsOneWidget);
    // Continue from F at the right edge of the pad, not a reset to A.
    await press(tester, right);
    expect(tester.widget<CursorPane>(find.byType(CursorPane)).focusNode!.hasFocus, isTrue);
  });

  testWidgets('Tab skips the letter grid in either direction without opening a title', (tester) async {
    await start(tester, rows: [indexRow('Film A', 1), indexRow('Film B', 1)]);
    await tester.tap(find.text('Search'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF, character: 'f');
    await tester.pumpAndSettle();
    final pane = tester.widget<CursorPane>(find.byType(CursorPane));
    await press(tester, LogicalKeyboardKey.tab);
    expect(pane.focusNode!.hasFocus, isTrue);
    await press(tester, down);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await press(tester, LogicalKeyboardKey.tab);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    expect(pane.focusNode!.hasFocus, isFalse);
    await press(tester, LogicalKeyboardKey.tab);
    expect(pane.focusNode!.hasFocus, isTrue);
    expect(pane.cursor.index, 1);
  });

  testWidgets('search follows the chosen title across refresh, but not a new query', (tester) async {
    final rows = [indexRow('Film B', 1), indexRow('Film C', 1)];
    final services = await start(tester, rows: rows);
    await tester.tap(find.text('Search'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyF, character: 'f');
    await tester.pumpAndSettle();
    expect(find.text('2 results'), findsOneWidget);
    await press(tester, right, 6);
    await press(tester, down);
    CursorPane pane() => tester.widget<CursorPane>(find.byType(CursorPane));
    expect(pane().cursor.index, 1);
    final chosen = pane().labelOf(1);
    rows.insert(0, indexRow('Film A', 1));
    await services.library.load(fresh: true);
    await tester.pumpAndSettle();
    expect(find.text('3 results'), findsOneWidget);
    expect(pane().labelOf(pane().cursor.index), chosen);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyI, character: 'i');
    await tester.pumpAndSettle();
    expect(pane().cursor.index, 0);
  });

  testWidgets('search retries in place and moves from retry to the recovered title', (tester) async {
    final index = FakeArkiv([indexRow('Film A', 1)]);
    final services = await start(tester, index: index);
    await tester.tap(find.text('Search'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS, character: 's');
    index.offline = true;
    await services.library.load(fresh: true);
    await tester.pumpAndSettle();
    expect(find.textContaining('Choose Try again'), findsOneWidget);
    expect(find.text('s'), findsOneWidget);
    final retry = find.widgetWithText(TvButton, 'Try again');
    expect(tester.getRect(retry).right, lessThanOrEqualTo(1900));
    await press(tester, up);
    await press(tester, right);
    expect(tester.widget<TvButton>(retry).focusNode!.hasFocus, isTrue);
    await press(tester, ok);
    await tester.pumpAndSettle();
    expect(find.text('Try again'), findsOneWidget);
    index.rows.add(indexRow('Sample', 1));
    index.offline = false;
    await press(tester, ok);
    expect(find.text('Sample'), findsOneWidget);
    expect(find.text('s'), findsOneWidget);
    expect(find.text('Try again'), findsNothing);
    expect(tester.widget<CursorPane>(find.byType(CursorPane)).focusNode!.hasFocus, isTrue);
  });

  testWidgets('search distinguishes an empty library from a miss', (tester) async {
    await start(tester, rows: []);
    await tester.tap(find.text('Search'));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyQ, character: 'q');
    await tester.pumpAndSettle();
    expect(find.textContaining('The library is empty'), findsOneWidget);
    expect(find.textContaining('Nothing found'), findsNothing);
  });

  testWidgets('PIN setup shows the step and only announces a masked count', (tester) async {
    await start(tester);
    final navigator = Navigator.of(tester.element(find.byType(PlanScreen)));
    final result = navigator.push(PageRouteBuilder<String>(
      pageBuilder: (_, _, _) => const PinScreen.choose(),
    ));
    await tester.pumpAndSettle();
    expect(find.textContaining('Step 1 of 2'), findsOneWidget);
    await press(tester, right);
    await press(tester, ok);
    expect(find.bySemanticsLabel('1 of 4 digits entered'), findsOneWidget);
    await tester.tap(find.text('Erase'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(find.bySemanticsLabel('0 of 4 digits entered'), findsOneWidget);
    await press(tester, LogicalKeyboardKey.digit3, 3);
    expect(find.bySemanticsLabel('3 of 4 digits entered'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('333')), findsNothing);
    expect(find.text('333'), findsNothing);
    await press(tester, LogicalKeyboardKey.digit3);
    await tester.pumpAndSettle();
    expect(find.textContaining('Step 2 of 2'), findsOneWidget);
    expect(find.text('Repeat the PIN'), findsOneWidget);
    await press(tester, LogicalKeyboardKey.digit8, 4);
    await tester.pumpAndSettle();
    expect(find.text('Those were different. Start again.'), findsOneWidget);
    expect(find.textContaining('Step 1 of 2'), findsOneWidget);
    expect(find.bySemanticsLabel('0 of 4 digits entered'), findsOneWidget);
    await press(tester, back);
    expect(find.byType(PinScreen), findsNothing);
    expect(await result, isNull);
  });

  testWidgets('a PIN covers everything until it is entered', (tester) async {
    final store = MemoryStore();
    final before = fakeServices(store: store);
    await before.settings.setPin('2580');
    await start(tester, store: store);
    expect(find.byType(PinScreen), findsOneWidget);
    await press(tester, back);
    expect(find.byType(PinScreen), findsOneWidget);
    expect(system, contains('SystemNavigator.pop'));
    for (final digit in [
      LogicalKeyboardKey.digit2,
      LogicalKeyboardKey.digit5,
      LogicalKeyboardKey.digit8,
      LogicalKeyboardKey.digit0,
    ]) {
      await press(tester, digit);
    }
    await tester.pumpAndSettle();
    expect(find.byType(PinScreen), findsNothing);
  });

  testWidgets('room filter shows both choices and stays one remote stop', (tester) async {
    await start(tester, rows: [sealedRow('Private film')]);
    await press(tester, ok);
    await press(tester, up);
    await press(tester, right);
    await press(tester, ok);
    final empty = find.text(emptyRoom(MediaKind.video, filtered: true));
    expect(empty, findsOneWidget);
    await tester.tap(find.text('Open to me'));
    await tester.pumpAndSettle();
    expect(empty, findsOneWidget);
    await tester.tap(find.text('Everything'));
    await tester.pumpAndSettle();
    expect(find.text('Private film'), findsOneWidget);
    await press(tester, back);
    expect(find.byType(PlanScreen), findsOneWidget);
  });

  testWidgets('a failed first load is not an empty room', (tester) async {
    final index = FakeArkiv([])..offline = true;
    final services = await start(tester, index: index);
    await press(tester, ok);
    expect(find.textContaining('Could not load the library'), findsOneWidget);
    index.offline = false;
    index.pending = Completer<void>();
    final refresh = services.library.load(fresh: true);
    await tester.pump();
    expect(find.text('Loading the library…'), findsOneWidget);
    index.pending!.complete();
    await refresh;
    await tester.pumpAndSettle();
    expect(find.text(emptyRoom(MediaKind.video, filtered: false)), findsOneWidget);
  });

  testWidgets('search keeps numbered archive endings visible beside access labels', (tester) async {
    String name(int i) => 'Northern coast survey - annual field recordings - volume $i.zip';
    final services = await start(tester, rows: [
      for (final i in [23, 24]) indexRow(name(i), 99, group: 'haven.file.full'),
    ]);
    await tester.tap(find.text('Search'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyN, character: 'n');
    await press(tester, LogicalKeyboardKey.tab);
    await press(tester, down);
    for (final i in [23, 24]) {
      final tail = find.textContaining('$i.zip').hitTestable();
      expect(tail, findsOneWidget);
      expect(tester.renderObject<RenderParagraph>(tail).didExceedMaxLines, isFalse);
    }
    await press(tester, ok);
    expect(find.text(name(24)), findsOneWidget);
    expect((services.content as FakeContent).opened, isEmpty);
    await press(tester, back);
    expect(tester.widget<CursorPane>(find.byType(CursorPane)).cursor.index, 1);
  });

  testWidgets('Other files distinguishes numbered archives and returns to the chosen row',
      (tester) async {
    String name(int i) => 'Northern coast survey - annual field recordings - volume $i.zip';
    final services = await start(tester, rows: [
      for (var i = 10; i < 25; i++) indexRow(name(i), 99, group: 'haven.file.full'),
    ]);
    await tester.tap(find.text('Other files'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    await press(tester, LogicalKeyboardKey.end);
    await press(tester, up);
    for (final i in [23, 24]) {
      final tail = find.textContaining('$i.zip').hitTestable();
      expect(tail, findsOneWidget);
      expect(tester.widget<Text>(tail).data, isNot(name(i)));
    }
    await press(tester, ok);
    expect(find.text(name(23)), findsOneWidget);
    expect((services.content as FakeContent).opened, isEmpty);
    await press(tester, back);
    expect(find.text('14 of 15'), findsOneWidget);
    await press(tester, down);
    expect(find.text('15 of 15'), findsOneWidget);
  });

  testWidgets('item details keep the title, retry and resume controls visible', (tester) async {
    final title = 'W' * 128;
    final services = await start(tester, rows: [indexRow(title, 1)]);
    final content = services.content as FakeContent;
    content.failure = const HavenException(HavenErrorCode.network, 'synthetic');
    await press(tester, ok);
    await press(tester, ok);
    expect(find.text('No connection'), findsOneWidget);
    expect(find.byType(RoomPrint), findsOneWidget);
    expect(tester.widget<Text>(find.text(title)).maxLines, isNull);
    expect(tester.getBottomRight(find.text('Try again')).dy, lessThan(Stage.size.height - Space.edge));
    content.failure = null;
    await services.places.save(services.library.room(MediaKind.video).first.id,
        const Duration(minutes: 12), const Duration(hours: 1));
    await tester.tap(find.text('Try again'));
    await tester.pumpAndSettle();
    expect(find.textContaining('48:00 left'), findsOneWidget);
    expect(find.text('Carry on from 12:00'), findsOneWidget);
    await press(tester, right, 2);
    await press(tester, ok);
    expect(room(tester), MediaKind.video);
    await press(tester, back);
    expect(find.byType(PlanScreen), findsOneWidget);
  });

  testWidgets('a members-only item offers sign-in without opening the file', (tester) async {
    final services = await start(tester, rows: [sealedRow('After the storm')]);
    await press(tester, ok);
    await press(tester, ok);
    expect(find.text('Only members can open this'), findsOneWidget);
    expect(find.text('Sign in'), findsOneWidget);
    expect((services.content as FakeContent).opened, isEmpty);
    await press(tester, back);
    expect(room(tester), MediaKind.video);
  });

  testWidgets('an empty library is explained', (tester) async {
    await start(tester, rows: const []);
    expect(find.text('Nothing here yet'), findsNWidgets(5));
    await press(tester, ok);
    expect(find.text(emptyRoom(MediaKind.video, filtered: false)), findsOneWidget);
    expect(find.byType(RoomPrint), findsOneWidget);
    await press(tester, ok); // Back is selected, as there is nothing else.
    expect(find.byType(PlanScreen), findsOneWidget);
  });

  testWidgets('LG sizes: targets of 75 px, text of 20 px, clear of the edges', (tester) async {
    await start(tester);
    void check() {
      for (final element in find.byType(Selectable).evaluate()) {
        final area = tester.getRect(find.byWidget(element.widget));
        expect(area.shortestSide, greaterThanOrEqualTo(75), reason: '${element.widget}');
        expect(const Rect.fromLTRB(20, 20, 1900, 1060).expandToInclude(area),
            const Rect.fromLTRB(20, 20, 1900, 1060));
      }
      for (final text in tester.widgetList<RichText>(find.byType(RichText))) {
        expect(text.text.style?.fontSize ?? 0, greaterThanOrEqualTo(28));
      }
    }

    check();
    await press(tester, ok);
    check();
    await press(tester, back);
    await press(tester, right);
    await press(tester, ok);
    check();
    await press(tester, left);
    check();
  });

  testWidgets('the token picker scrolls to the last community and keeps its recipient distinct',
      (tester) async {
    final services = await start(tester, rows: [
      for (var i = 1; i <= 12; i++)
        sealedRow('Sample $i', contract: '0x${i.toString().padLeft(40, '0')}'),
    ]);
    final wallet = services.wallet as FakeWallet;
    wallet.address = member;
    final last = services.library.communities.last;
    final nav = Navigator.of(tester.element(find.byType(PlanScreen)));
    unawaited(nav.push(PageRouteBuilder<void>(
      pageBuilder: (_, _, _) => ServicesScope(services: services, child: const AddTokensScreen()),
    )));
    await tester.pumpAndSettle();
    expect(find.text('12 communities'), findsOneWidget);
    await press(tester, down, 11);
    expect(find.textContaining(last.gate.contract).hitTestable(), findsOneWidget);
    await tester.sendKeyEvent(ok);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.widget<QrPicture>(find.byType(QrPicture)).data, last.depositLink(member));
    expect(find.text('Send to, on Ethereum only'), findsOneWidget);
    expect(find.text('Token contract · Do not send here'), findsOneWidget);
    await tester.tap(find.text('Another community'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(find.text('Which community?'), findsOneWidget);
    await press(tester, back);
    expect(find.byType(PlanScreen), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
  });

  testWidgets('creating a TV wallet shows 12 recovery words once, then its deposit QR',
      (tester) async {
    final gateKey = gateRecord().gate.key;
    final evm = FakeEvm({gateKey: BigInt.zero});
    await start(tester, evm: evm, rows: [
      indexRow('Open film', 1),
      sealedRow('Members film'),
    ]);
    final signIn =
        find.ancestor(of: find.text('Sign in'), matching: find.byType(Selectable));
    await tester.tap(signIn);
    await tester.pumpAndSettle();

    final useTv =
        find.ancestor(of: find.text('Use this TV'), matching: find.byType(Selectable));
    expect(useTv, findsOneWidget);
    await tester.tap(useTv);
    await tester.pumpAndSettle();

    expect(find.text('Write down these 12 words'), findsOneWidget);
    expect(find.text('about'), findsOneWidget);

    final wroteDown =
        find.ancestor(of: find.text('I wrote them down'), matching: find.byType(Selectable));
    await tester.tap(wroteDown);
    await tester.pumpAndSettle();

    // Onboarding: which community, then its deposit code.
    expect(find.text('Which community?'), findsOneWidget);
    final pick = find.ancestor(
        of: find.textContaining(community.substring(0, 10)),
        matching: find.byType(Selectable));
    await tester.tap(pick);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.textContaining('Hold 2 NIGHT on Ethereum.'), findsOneWidget);
    expect(find.textContaining('Have 0 of 2 NIGHT on Ethereum.'), findsOneWidget);
    expect(find.textContaining('Send to, on Ethereum only'), findsOneWidget);
    expect(find.byType(QrPicture), findsOneWidget);

    // The deposit landing flips the community open by itself.
    evm.held[gateKey] = BigInt.parse('2000000000000000000');
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(find.text('You’re in'), findsOneWidget);

    final done =
        find.ancestor(of: find.text('Done'), matching: find.byType(Selectable));
    await tester.tap(done);
    await tester.pumpAndSettle();
    expect(find.text('Signed in · This TV'), findsOneWidget);

    await press(tester, back);
    expect(find.byType(PlanScreen), findsOneWidget);
    expect(find.text('This TV'), findsOneWidget);
  });

  test('every text colour has enough contrast, and so has the light', () {
    double light(Color color) => color.computeLuminance();
    double contrast(Color a, Color b) {
      final (x, y) = (light(a), light(b));
      return ((x > y ? x : y) + 0.05) / ((x > y ? y : x) + 0.05);
    }

    for (final wall in [
      for (final kind in MediaKind.values) ...[paintOf(kind).full, paintOf(kind).night],
      Palette.soot,
    ]) {
      expect(contrast(Palette.chalk, wall), greaterThan(4.5));
      expect(contrast(Palette.dust, wall), greaterThan(4.5));
      expect(contrast(Palette.glow, wall), greaterThan(3));
    }
    expect(contrast(Palette.ink, Palette.glow), greaterThan(4.5));
    expect(contrast(Palette.inkSoft, Palette.glow), greaterThan(4.5));
  });
}
