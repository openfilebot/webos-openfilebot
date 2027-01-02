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
  WalletSession? get session => null;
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
