import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:haven_lgtv_openfilebot/screens/viewers/time_line.dart';
import 'package:haven_lgtv_openfilebot/ui/selectable.dart';

class _Track extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {}
  @override
  bool shouldRepaint(_Track oldDelegate) => false;
}

void main() {
  final seeks = <Duration>[];
  var toggles = 0;
  setUp(() {
    seeks.clear();
    toggles = 0;
  });

  Widget bar({Duration length = const Duration(hours: 2), Duration? target}) => Directionality(
    textDirection: TextDirection.ltr,
    child: Center(
      child: SizedBox(
        width: 600,
        child: Selectable(
          label: 'Time',
          onPressed: () => toggles++,
          builder: (_, light) =>
              SeekBar(length: length, target: target, onSeek: seeks.add, painter: _Track()),
        ),
      ),
    ),
  );

  testWidgets('hover previews locally, exit clears, click seeks without pausing', (tester) async {
    await tester.pumpWidget(bar());
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    await mouse.moveTo(const Offset(400, 300));
    await tester.pump();
    expect(find.text('1:00:00'), findsOneWidget);
    await mouse.moveTo(Offset.zero);
    await tester.pump();
    expect(find.text('1:00:00'), findsNothing);
    expect(seeks, isEmpty);
    await mouse.removePointer();
    await tester.tapAt(const Offset(250, 300));
    expect(seeks, [const Duration(minutes: 30)]);
    expect(toggles, 0);
  });

  testWidgets('drag past the end commits once, never marks playback complete', (tester) async {
    await tester.pumpWidget(bar());
    final drag = await tester.startGesture(const Offset(200, 300));
    await drag.moveTo(const Offset(350, 300));
    await drag.moveTo(const Offset(760, 300));
    await tester.pump();
    expect(find.text('1:59:58'), findsOneWidget);
    expect(tester.getRect(find.text('1:59:58')).right, lessThanOrEqualTo(700));
    expect(seeks, isEmpty);
    await drag.up();
    expect(seeks, [const Duration(seconds: 7198)]);
    expect(toggles, 0);
  });

  testWidgets('cancel discards the preview; remote destination and unknown length', (tester) async {
    await tester.pumpWidget(bar());
    final drag = await tester.startGesture(const Offset(450, 300));
    await drag.moveTo(const Offset(250, 300));
    await drag.moveTo(const Offset(50, 300));
    await tester.pump();
    expect(find.text('0:00:00'), findsOneWidget);
    await drag.cancel();
    await tester.pump();
    expect(find.text('0:00:00'), findsNothing);
    await tester.pumpWidget(bar(target: const Duration(seconds: 65)));
    expect(find.text('0:01:05'), findsOneWidget);
    await tester.pumpWidget(bar(length: Duration.zero));
    await tester.tapAt(const Offset(400, 300));
    expect(seeks, isEmpty);
    expect(toggles, 0);
  });
}
