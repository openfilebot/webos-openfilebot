import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:haven_lgtv_openfilebot/app/services.dart';
import 'package:haven_lgtv_openfilebot/screens/viewers/playback.dart';
import 'package:haven_lgtv_openfilebot/screens/viewers/time_line.dart';
import 'package:haven_lgtv_openfilebot/screens/viewers/video_viewer.dart';
import 'package:haven_lgtv_openfilebot/state/settings.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

import '../support/fakes.dart';

class _Player extends VideoPlayerPlatform {
  @override
  Widget buildViewWithOptions(VideoViewOptions options) => const SizedBox.expand();

  final events = <StreamController<VideoEvent>>[];
  final seeks = <Duration>[];
  final opened = List.generate(3, (_) => Completer<void>());

  @override
  Future<void> init() async {}
  @override
  Future<int> createWithOptions(VideoCreationOptions options) async {
    events.add(StreamController<VideoEvent>());
    return events.length - 1;
  }

  @override
  Stream<VideoEvent> videoEventsFor(int playerId) {
    opened[playerId].complete();
    return events[playerId].stream;
  }

  @override
  Future<void> dispose(int playerId) async {
    unawaited(events[playerId].close());
  }

  @override
  Future<void> play(int playerId) async {}
  @override
  Future<void> pause(int playerId) async {}
  @override
  Future<void> setVolume(int playerId, double volume) async {}
  @override
  Future<void> setLooping(int playerId, bool looping) async {}
  @override
  Future<void> setPlaybackSpeed(int playerId, double speed) async {}
  @override
  Future<Duration> getPosition(int playerId) async => Duration.zero;
  @override
  Future<void> seekTo(int playerId, Duration position) async => seeks.add(position);

  void ready() => events.last.add(
    VideoEvent(
      eventType: VideoEventType.initialized,
      duration: const Duration(minutes: 30),
      size: const Size(640, 360),
    ),
  );
  void disconnect() => events.last.addError(PlatformException(code: 'offline', message: 'offline'));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('long video titles leave time and the primary action visible', (tester) async {
    tester.view
      ..physicalSize = const Size(1920, 1080)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final original = VideoPlayerPlatform.instance;
    final platform = _Player();
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = original);
    final title = 'Long synthetic title ' * 12;
    await tester.pumpWidget(
      WidgetsApp(
        color: const Color(0xff000000),
        builder: (_, _) => ServicesScope(
          services: fakeServices(),
          child: VideoViewer(file: FakeFile(item(title)), startAt: Duration.zero),
        ),
      ),
    );
    await tester.pump();
    expect(find.text('Opening…'), findsOneWidget);
    platform.ready();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(
      tester.getRect(find.text(title)).right,
      lessThan(tester.getRect(find.text('30:00 left')).left),
    );
    expect(find.text('Pause'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    expect(find.text('Play'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(Duration.zero);
  });

  testWidgets('video controls distinguish hover, seek and Back', (tester) async {
    tester.view
      ..physicalSize = const Size(1920, 1080)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final original = VideoPlayerPlatform.instance;
    final player = _Player();
    VideoPlayerPlatform.instance = player;
    addTearDown(() => VideoPlayerPlatform.instance = original);
    final services = fakeServices();
    await tester.pumpWidget(WidgetsApp(
      color: const Color(0xff000000),
      home: ServicesScope(
        services: services,
        child: VideoViewer(file: FakeFile(item('Coastal light')), startAt: Duration.zero),
      ),
      pageRouteBuilder: <T>(settings, builder) => PageRouteBuilder<T>(
        settings: settings,
        pageBuilder: (context, _, _) => builder(context),
      ),
    ));
    await tester.pump();
    player.ready();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Back 10s'), findsOneWidget);
    expect(find.text('Ahead 10s'), findsOneWidget);
    expect(find.bySemanticsLabel('Forward 10 seconds'), findsOneWidget);
    expect(find.text('Back hides controls'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
    await tester.pump();
    expect(find.textContaining('0–90%'), findsOneWidget);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer(location: const Offset(4, 4));
    await mouse.moveTo(tester.getCenter(find.byType(SeekBar)));
    await tester.pump();
    expect(find.text('15:00'), findsOneWidget);
    expect(player.seeks, isEmpty);
    await tester.binding.handlePopRoute();
    await tester.pump();
    expect(find.byType(SeekBar), findsNothing);
    expect(find.byType(VideoViewer), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(Duration.zero);
  });

  test('failed reopen retries and uses the last seek without losing pause', () async {
    final original = VideoPlayerPlatform.instance;
    final platform = _Player();
    VideoPlayerPlatform.instance = platform;
    addTearDown(() => VideoPlayerPlatform.instance = original);
    final store = MemoryStore();
    final playback = Playback(
      file: FakeFile(item('Sample')),
      places: SavedPlaces(store, Settings(store)),
      startAt: Duration.zero,
    );
    addTearDown(() async {
      playback.dispose();
      await Future<void>.delayed(Duration.zero);
    });
    await platform.opened[0].future;
    expect(playback.waitingLabel, 'Opening…');
    platform.ready();
    await Future<void>.delayed(Duration.zero);
    expect(playback.isReady, isTrue);
    playback.seekBy(const Duration(seconds: 10));
    expect(playback.waitingLabel, 'Seeking…');
    platform.disconnect();
    await Future<void>.delayed(Duration.zero);
    expect(playback.isReady, isFalse);
    expect(playback.waitingLabel, 'Reconnecting…');
    playback.pause();
    await platform.opened[1].future.timeout(const Duration(seconds: 5));
    expect(platform.events, hasLength(2));
    platform.disconnect();
    await platform.opened[2].future.timeout(const Duration(seconds: 8));
    expect(platform.events, hasLength(3));
    playback.seekBy(const Duration(seconds: 10));
    platform.ready();
    await Future<void>.delayed(Duration.zero);
    expect(platform.seeks, [const Duration(seconds: 20)]);
    expect(playback.seekTarget, isNull);
    expect(playback.isWaiting, isFalse);
    expect(playback.isPlaying, isFalse);
  });
}
