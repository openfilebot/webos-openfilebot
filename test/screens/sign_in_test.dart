import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:haven_lgtv_openfilebot/app/config.dart';
import 'package:haven_lgtv_openfilebot/app/services.dart';
import 'package:haven_lgtv_openfilebot/core/errors.dart';
import 'package:haven_lgtv_openfilebot/screens/account_screen.dart';
import 'package:haven_lgtv_openfilebot/state/wallet.dart';
import 'package:haven_lgtv_openfilebot/ui/qr_code.dart';
import 'package:haven_lgtv_openfilebot/wallet/wallet_connect.dart';
import 'package:haven_lgtv_openfilebot/wallet/wallet_session.dart';

import '../support/fakes.dart';

class _Phone extends ChangeNotifier implements Wallet {
  final connected = Completer<void>();
  final approval = Completer<WalletSession>();

  @override
  bool get isDevice => false;
  @override
  bool get hasDeviceWallet => false;
  @override
  WalletSession? session;
  @override
  Future<PairingOffer> offer() async => PairingOffer(
    uri: 'synthetic non-pairing display fixture',
    expiresAt: DateTime.now().add(const Duration(minutes: 5)),
    phoneConnected: connected.future,
    session: approval.future,
    cancel: () {},
  );

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets('recovery entries read down each column and Back does not acknowledge them',
      (tester) async {
    tester.view
      ..physicalSize = const Size(1920, 1080)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final labels = List.generate(12, (i) => i == 10 ? 'WIDE-SAMPLE-011' : 'TEST-${i + 1}');
    final wallet = FakeWallet(member, true)..words = labels;
    final services = fakeServices(wallet: wallet);
    final nav = GlobalKey<NavigatorState>();
    await tester.pumpWidget(WidgetsApp(
      color: const Color(0xff101318),
      navigatorKey: nav,
      home: const SizedBox(),
      pageRouteBuilder: <T>(settings, builder) => PageRouteBuilder<T>(
        settings: settings,
        pageBuilder: (context, _, _) => builder(context),
      ),
    ));
    unawaited(nav.currentState!.push(PageRouteBuilder<void>(
      pageBuilder: (_, _, _) => ServicesScope(services: services, child: const AccountScreen()),
    )));
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Recovery words'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(find.textContaining('webOS has no hardware key store'), findsOneWidget);
    expect(find.byType(QrPicture), findsNothing);
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'I wrote them down');
    final first = tester.getTopLeft(find.text(labels.first));
    for (final (i, label) in labels.indexed) {
      final entry = find.text(label);
      expect(tester.widget<Text>(entry).overflow, isNot(TextOverflow.ellipsis));
      final number = tester.getCenter(find.text('${i + 1}'));
      expect(tester.getCenter(entry).dy, closeTo(number.dy, 1));
      expect(tester.getTopLeft(entry).dx, greaterThan(number.dx));
      if (i % 4 == 0) {
        expect(tester.getTopLeft(entry).dy, closeTo(first.dy, 1));
      } else {
        final previous = tester.getCenter(find.text('$i'));
        expect(number.dx, previous.dx);
        expect(number.dy, greaterThan(previous.dy));
      }
    }
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(AccountScreen), findsNothing);
    expect(wallet.isDeviceBackedUp, isFalse);
  });

  for (final device in [false, true]) {
    testWidgets('signed-in ${device ? "TV" : "phone"} keeps identity and warnings visible',
        (tester) async {
      tester.view
        ..physicalSize = const Size(1920, 1080)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      const name = 'Northern Coast Family Membership Wallet';
      final phone = _Phone()
        ..session = WalletSession(
          topic: 'fixture',
          symKey: Uint8List(0),
          accounts: const ['eip155:1:$member'],
          methods: const [],
          expiresAt: DateTime.utc(2040),
          walletName: name,
        );
      final services = fakeServices(wallet: device ? FakeWallet(member, true) : phone);
      final nav = GlobalKey<NavigatorState>();
      await tester.pumpWidget(WidgetsApp(
        color: const Color(0xff101318),
        navigatorKey: nav,
        home: const SizedBox(),
        pageRouteBuilder: <T>(settings, builder) => PageRouteBuilder<T>(
          settings: settings,
          pageBuilder: (context, _, _) => builder(context),
        ),
      ));
      unawaited(nav.currentState!.push(PageRouteBuilder<void>(
        pageBuilder: (_, _, _) => ServicesScope(services: services, child: const AccountScreen()),
      )));
      await tester.pumpAndSettle();
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'Back');
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(FocusManager.instance.primaryFocus?.debugLabel, device ? 'Check balances' : 'Add tokens');
      if (device) {
        expect(find.text('Signed in · This TV'), findsOneWidget);
        expect(find.textContaining('no hardware key store'), findsOneWidget);
        expect(tester.getSize(find.byType(QrPicture)), const Size.square(520));
        await tester.tap(find.text('Remove TV wallet'), kind: PointerDeviceKind.mouse);
        await tester.pumpAndSettle();
        expect(find.textContaining('cannot be reached again'), findsOneWidget);
        await tester.tap(find.text('Keep wallet'), kind: PointerDeviceKind.mouse);
        await tester.pumpAndSettle();
        expect(find.text('Check balances'), findsOneWidget);
        expect(services.wallet.isDevice, isTrue);
      } else {
        expect(find.text('Signed in · Phone'), findsOneWidget);
        expect(tester.widget<Text>(find.text(name)).maxLines, 2);
        expect(find.textContaining('Signing out removes every key'), findsOneWidget);
        expect(find.textContaining(member), findsNothing);
        expect(find.byType(QrPicture), findsNothing);
      }
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(AccountScreen), findsNothing);
    });
  }

  testWidgets('sign-in keeps a way back with or without phone support', (tester) async {
    tester.view
      ..physicalSize = const Size(1920, 1080)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final phone = _Phone();
    final services = fakeServices(wallet: phone);
    final nav = GlobalKey<NavigatorState>();
    await tester.pumpWidget(WidgetsApp(
      color: const Color(0xff101318),
      navigatorKey: nav,
      home: const SizedBox(),
      pageRouteBuilder: <T>(settings, builder) => PageRouteBuilder<T>(
        settings: settings,
        pageBuilder: (context, _, _) => builder(context),
      ),
    ));
    unawaited(nav.currentState!.push(PageRouteBuilder<void>(
      pageBuilder: (_, _, _) => ServicesScope(services: services, child: const AccountScreen()),
    )));
    await tester.pumpAndSettle();
    expect(find.text('Use this TV'), findsOneWidget);
    if (AppConfig.canSignIn) {
      expect(tester.getSize(find.byType(QrPicture)), const Size.square(640));
      phone.connected.complete();
      await tester.pump();
      await tester.pump();
      expect(find.text('Approve on your phone'), findsOneWidget);
      expect(find.bySemanticsLabel('Code to scan with your phone'), findsOneWidget);
      phone.approval.completeError(const HavenException(HavenErrorCode.signingTimedOut, 'fixture'));
      await tester.pumpAndSettle();
      expect(find.byType(QrPicture), findsNothing);
      expect(find.text('New code'), findsOneWidget);
      expect(find.text('No active code'), findsOneWidget);
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'new code');
    } else {
      expect(find.byType(QrPicture), findsNothing);
      expect(find.textContaining('automatically, without asking you each time.'), findsOneWidget);
      expect(find.textContaining('Choose Back'), findsOneWidget);
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    if (!AppConfig.canSignIn) {
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'Use this TV');
    }
    await tester.tap(find.text('Back'), kind: PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
    expect(find.byType(AccountScreen), findsNothing);
  });
}
