import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:haven_lgtv_openfilebot/content/content_service.dart';
import 'package:haven_lgtv_openfilebot/domain/media_kind.dart';
import 'package:haven_lgtv_openfilebot/screens/viewers/pdf_viewer.dart';
import 'package:haven_lgtv_openfilebot/ui/look.dart';
import 'package:haven_native/pdfium.dart';

import '../support/fakes.dart' as fixtures;

class _Pages implements ContentFile {
  @override
  final item = fixtures.item('Panorama', kind: MediaKind.document, mime: 'application/pdf');

  @override
  Future<List<PdfPageSize>> openPdf({required int limit}) async =>
      List.filled(45, (width: 300.0, height: 100.0));

  @override
  Future<PdfBitmap> drawPdfPage(int page, {required int width}) async =>
      (width: 3, height: 1, bgra: Uint8List(12)..fillRange(0, 12, 255));

  @override
  void close() {}

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets('wide pages fit and number entry only turns on confirmation', (tester) async {
    final nav = GlobalKey<NavigatorState>();
    await tester.pumpWidget(WidgetsApp(
      color: Palette.soot,
      navigatorKey: nav,
      onGenerateRoute: (_) => PageRouteBuilder<void>(
        pageBuilder: (_, _, _) => Stage(child: PdfViewer(file: _Pages())),
      ),
    ));
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump();
    Future<void> press(LogicalKeyboardKey key) async {
      await tester.sendKeyEvent(key);
      await tester.pump();
    }

    expect(find.text('Page 1 of 45'), findsOneWidget);
    await press(LogicalKeyboardKey.enter);
    expect(find.text('Column width'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await press(LogicalKeyboardKey.channelDown);
    expect(find.text('Page 2 of 45'), findsOneWidget);
    await press(LogicalKeyboardKey.pageUp);
    await press(LogicalKeyboardKey.channelUp);
    expect(find.text('Page 1 of 45'), findsOneWidget);
    await press(LogicalKeyboardKey.digit3);
    await press(LogicalKeyboardKey.numpad2);
    expect(find.textContaining('Page 32 '), findsOneWidget);
    expect(find.text('Page 1 of 45'), findsOneWidget);
    await press(LogicalKeyboardKey.enter);
    expect(find.text('Page 32 of 45'), findsOneWidget);
    await press(LogicalKeyboardKey.digit9);
    await press(LogicalKeyboardKey.digit8);
    await press(LogicalKeyboardKey.enter);
    expect(find.textContaining('enter 1 to 45'), findsOneWidget);
    await press(LogicalKeyboardKey.backspace);
    expect(find.textContaining('Page 9 '), findsOneWidget);
    await nav.currentState!.maybePop();
    await tester.pump();
    expect(find.textContaining('Back to cancel'), findsNothing);
    expect(find.text('Page 32 of 45'), findsOneWidget);
    await press(LogicalKeyboardKey.digit2);
    await tester.pump(const Duration(seconds: 7));
    expect(find.textContaining('Back to cancel'), findsNothing);
    await press(LogicalKeyboardKey.end);
    await press(LogicalKeyboardKey.pageDown);
    expect(find.text('Page 45 of 45'), findsOneWidget);
    await press(LogicalKeyboardKey.home);
    expect(find.text('Page 1 of 45'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
