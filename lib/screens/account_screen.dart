import 'dart:async';

import 'package:flutter/widgets.dart';

import '../app/config.dart';
import '../app/services.dart';
import '../core/errors.dart';
import '../core/format.dart';
import '../ui/copy.dart';
import '../ui/look.dart';
import '../ui/qr_code.dart';
import '../ui/selectable.dart';
import '../ui/signs.dart';
import '../wallet/wallet_connect.dart';
import '../wallet/wallet_session.dart';
import 'add_tokens_screen.dart';
import 'pin_screen.dart';

/// Sign in with a phone or with this TV's own wallet, or see who is signed in.
class AccountScreen extends StatefulWidget {
  const AccountScreen({super.key, this.leavesWhenDone = false});

  /// Opened from a door: go straight back to it after signing in.
  final bool leavesWhenDone;

  @override
  State<AccountScreen> createState() => _AccountScreenState();
}

class _AccountScreenState extends State<AccountScreen> {
  List<String>? _showingWords;
  bool _leaveAfterWords = false;
  bool _createdWallet = false;

  Future<void> _useDevice() async {
    final services = ServicesScope.of(context);
    final navigator = Navigator.of(context);
    final result = await services.wallet.useDevice();
    if (!mounted) return;
    if (result.created) {
      _createdWallet = true;
      final words = await services.wallet.deviceRecoveryWords();
      if (!mounted) return;
      setState(() {
        _showingWords = words;
        _leaveAfterWords = widget.leavesWhenDone;
      });
      return;
    }
    if (widget.leavesWhenDone) unawaited(navigator.maybePop());
  }

  Future<void> _revealWords() async {
    final services = ServicesScope.of(context);
    if (services.settings.hasPin) {
      final confirmed = await Navigator.of(context)
          .push(FadeRoute<bool>(builder: (_) => const PinScreen.confirm()));
      if (confirmed != true || !mounted) return;
    }
    final words = await services.wallet.deviceRecoveryWords();
    if (!mounted) return;
    setState(() {
      _showingWords = words;
      _leaveAfterWords = false;
    });
  }

  Future<void> _dismissWords() async {
    final services = ServicesScope.of(context);
    final navigator = Navigator.of(context);
    final leave = _leaveAfterWords;
    final created = _createdWallet;
    _createdWallet = false;
    await services.wallet.markDeviceBackedUp();
    if (!mounted) return;
    setState(() {
      _showingWords = null;
      _leaveAfterWords = false;
    });
    if (created) {
      // A new wallet has nothing yet: straight on to what it takes to open something.
      unawaited(navigator.push(
          FadeRoute<void>(builder: (_) => const AddTokensScreen())));
    } else if (leave) {
      unawaited(navigator.maybePop());
    }
  }

  @override
  Widget build(BuildContext context) {
    final wallet = ServicesScope.of(context).wallet;
    return ColoredBox(
      color: Palette.soot,
      child: SafeFrame(
        child: ListenableBuilder(
          listenable: wallet,
          builder: (context, _) {
            final words = _showingWords;
            if (words != null && wallet.isDevice) {
              return _RecoveryWords(
                words: words,
                address: wallet.address!,
                onDone: () => unawaited(_dismissWords()),
              );
            }
            if (wallet.isDevice) {
              return _DeviceSignedIn(
                address: wallet.address!,
                onShowWords: () => unawaited(_revealWords()),
              );
            }
            if (wallet.session case final session?) {
              return _SignedIn(session: session);
            }
            if (AppConfig.canSignIn) {
              return _SignIn(
                leavesWhenDone: widget.leavesWhenDone,
                onUseDevice: () => unawaited(_useDevice()),
              );
            }
            return _CannotSignInWithPhone(onUseDevice: () => unawaited(_useDevice()));
          },
        ),
      ),
    );
  }
}

class _AccountHeader extends StatelessWidget {
  const _AccountHeader(this.method);

  final String method;

  @override
  Widget build(BuildContext context) => Row(
        children: [
          const BackButtonLine(autofocus: true),
          const SizedBox(width: 3 * Space.unit),
          Semantics(header: true, child: Text(method, style: Lettering.heading)),
        ],
      );
}

class _SignedIn extends StatelessWidget {
  const _SignedIn({required this.session});

  final WalletSession session;

  @override
  Widget build(BuildContext context) {
    final wallet = ServicesScope.of(context).wallet;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _AccountHeader('Signed in · Phone'),
        Expanded(
          child: Row(
            children: [
              const CustomPaint(size: Size.square(480), painter: _ConnectedPrint()),
              const SizedBox(width: 8 * Space.unit),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(session.walletName,
                        maxLines: 2, overflow: TextOverflow.ellipsis, style: Lettering.title),
                    const SizedBox(height: Space.unit),
                    Text(shortAddress(session.address),
                        style: Lettering.heading.copyWith(color: const Color(0xff9ac8af))),
                    const SizedBox(height: 4 * Space.unit),
                    const Text('Everything your wallet is a member of is open to you on this TV.',
                        style: Lettering.body),
                    const SizedBox(height: 2 * Space.unit),
                    Text('Signing out removes every key this TV holds.',
                        style: Lettering.body.copyWith(color: const Color(0xffffbc99))),
                  ],
                ),
              ),
            ],
          ),
        ),
        Wrap(
          spacing: 2 * Space.unit,
          runSpacing: 2 * Space.unit,
          children: [
            TvButton(
              label: 'Add tokens',
              onPressed: () => unawaited(Navigator.of(context).push(
                  FadeRoute<void>(builder: (_) => const AddTokensScreen()))),
            ),
            TvButton(label: 'Sign out', onPressed: () => unawaited(wallet.signOut())),
          ],
        ),
      ],
    );
  }
}

/// A paired phone and display. No account data is used in the drawing.
class _ConnectedPrint extends CustomPainter {
  const _ConnectedPrint();

  @override
  void paint(Canvas canvas, Size size) {
    final ink = Paint();
    void box(Rect rect, double radius, Color color) => canvas.drawRRect(
        RRect.fromRectAndRadius(rect, Radius.circular(radius)), ink..color = color);
    canvas.drawCircle(const Offset(240, 240), 238, ink..color = Palette.moss.night);
    const mint = Color(0xff9ac8af);
    box(const Rect.fromLTWH(66, 110, 354, 214), 20, mint);
    box(const Rect.fromLTWH(80, 124, 326, 186), 9, Palette.soot);
    box(const Rect.fromLTWH(167, 340, 152, 12), 6, mint);
    box(const Rect.fromLTWH(103, 204, 116, 200), 20, Palette.moss.night);
    box(const Rect.fromLTWH(110, 211, 102, 186), 16, const Color(0xfff7cd8e));
    box(const Rect.fromLTWH(120, 221, 82, 166), 8, Palette.soot);
    box(const Rect.fromLTWH(141, 370, 40, 6), 3, Palette.chalk);
    for (var i = 0; i < 3; i++) {
      canvas.drawCircle(Offset(250 + 35.0 * i, 217), 9, ink..color = mint);
    }
  }

  @override
  bool shouldRepaint(_ConnectedPrint oldDelegate) => false;
}

class _DeviceSignedIn extends StatefulWidget {
  const _DeviceSignedIn({required this.address, required this.onShowWords});

  final String address;
  final VoidCallback onShowWords;

  @override
  State<_DeviceSignedIn> createState() => _DeviceSignedInState();
}

class _DeviceSignedInState extends State<_DeviceSignedIn> {
  bool _confirmingRemove = false;

  Future<void> _remove() async {
    final services = ServicesScope.of(context);
    if (services.settings.hasPin) {
      final confirmed = await Navigator.of(context)
          .push(FadeRoute<bool>(builder: (_) => const PinScreen.confirm()));
      if (confirmed != true || !mounted) return;
    }
    await services.wallet.removeDeviceWallet();
  }

  @override
  Widget build(BuildContext context) {
    final services = ServicesScope.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const _AccountHeader('Signed in · This TV'),
        Expanded(
          child: Row(
            children: [
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  SizedBox.square(
                    dimension: 520,
                    child: QrPicture(data: 'ethereum:${widget.address}', size: 520),
                  ),
                  const SizedBox(height: Space.unit),
                  const Text('TV wallet address', style: Lettering.small),
                ],
              ),
              const SizedBox(width: 4 * Space.unit),
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${widget.address.substring(0, 22)}\n${widget.address.substring(22)}',
                      style: Lettering.body.copyWith(fontFeatures: Lettering.steady),
                    ),
                    const SizedBox(height: 1.5 * Space.unit),
                    const Text(
                      'To open a community’s items here without a phone, send the tokens its '
                      'membership requires to this address on Ethereum, Base, Arbitrum, Optimism '
                      'or Sepolia. Scan the code with any wallet app, then choose Check balances. '
                      'This TV only signs requests to open items. It never sends transactions '
                      'and needs no ETH.',
                      style: Lettering.small,
                    ),
                    const SizedBox(height: Space.unit),
                    Text(
                      'Keep only what you need for watching here: webOS has no hardware key '
                      'store, so anyone with full system access to this TV could extract the key.',
                      style: Lettering.small.copyWith(color: const Color(0xffffbc99)),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 2 * Space.unit),
        if (_confirmingRemove) ...[
          Text(
            'Remove this TV’s wallet key from the TV? Without the 12 recovery words, '
            'any tokens at ${shortAddress(widget.address)} cannot be reached again.',
            style: Lettering.body.copyWith(color: const Color(0xffffbc99)),
          ),
          const SizedBox(height: 2 * Space.unit),
          Wrap(
            spacing: 2 * Space.unit,
            runSpacing: 2 * Space.unit,
            children: [
              TvButton(
                label: 'Keep wallet',
                onPressed: () => setState(() => _confirmingRemove = false),
              ),
              TvButton(
                label: 'Remove key from TV',
                onPressed: () => unawaited(_remove()),
              ),
            ],
          ),
        ] else
          Wrap(
            spacing: 2 * Space.unit,
            runSpacing: 2 * Space.unit,
            children: [
              TvButton(
                label: 'Check balances',
                onPressed: () => unawaited(services.refresh(fresh: true)),
              ),
              TvButton(
                label: 'Add tokens',
                onPressed: () => unawaited(Navigator.of(context).push(
                    FadeRoute<void>(builder: (_) => const AddTokensScreen()))),
              ),
              TvButton(label: 'Recovery words', onPressed: widget.onShowWords),
              TvButton(
                label: 'Sign out',
                onPressed: () => unawaited(services.wallet.signOut()),
              ),
              TvButton(
                label: 'Remove TV wallet',
                onPressed: () => setState(() => _confirmingRemove = true),
              ),
            ],
          ),
      ],
    );
  }
}

class _RecoveryWords extends StatelessWidget {
  const _RecoveryWords({
    required this.words,
    required this.address,
    required this.onDone,
  });

  final List<String> words;
  final String address;
  final VoidCallback onDone;

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('Write down these 12 words', style: Lettering.title),
          const SizedBox(height: 1.5 * Space.unit),
          Text(
            'They recover ${shortAddress(address)} in any Ethereum wallet if this app is removed '
            'or the TV is reset.',
            style: Lettering.body,
          ),
          const SizedBox(height: Space.unit),
          Text(
            'Keep them private: webOS has no hardware key store, so do not '
            'store more on this TV wallet than you need for watching.',
            style: Lettering.body.copyWith(color: const Color(0xffffbc99)),
          ),
          const Spacer(),
          const Text('Read down each column, from left to right.', style: Lettering.small),
          const SizedBox(height: 2 * Space.unit),
          Row(
            children: [
              for (var col = 0; col < 3; col++) ...[
                if (col > 0) const SizedBox(width: 2 * Space.unit),
                Expanded(
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 2 * Space.unit, vertical: Space.unit),
                    decoration: const BoxDecoration(
                      color: Palette.panel,
                      borderRadius: Space.controlCorners,
                    ),
                    child: Column(
                      children: [
                        for (var row = 0; row < 4; row++)
                          _entry(col * 4 + row),
                      ],
                    ),
                  ),
                ),
              ],
            ],
          ),
          const Spacer(),
          TvButton(label: 'I wrote them down', autofocus: true, onPressed: onDone),
        ],
      );

  Widget _entry(int index) => SizedBox(
        height: 76,
        child: Row(
          children: [
            SizedBox(
              width: 96,
              child: Text(
                '${index + 1}',
                style: Lettering.body.copyWith(
                  color: const Color(0xff9ac8af),
                  fontFeatures: Lettering.steady,
                ),
              ),
            ),
            // Never substitute an ellipsis for part of a word.
            Expanded(
              child: FittedBox(
                fit: BoxFit.scaleDown,
                alignment: Alignment.centerLeft,
                child: Text(words[index], maxLines: 1, softWrap: false, style: Lettering.heading),
              ),
            ),
          ],
        ),
      );
}

class _CannotSignInWithPhone extends StatelessWidget {
  const _CannotSignInWithPhone({required this.onUseDevice});

  final VoidCallback onUseDevice;

  @override
  Widget build(BuildContext context) {
    final hasDevice = ServicesScope.of(context).wallet.hasDeviceWallet;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const BackButtonLine(autofocus: true),
        const Spacer(),
        const Text('Phone sign-in is not set up on this TV.', style: Lettering.body),
        const SizedBox(height: 2 * Space.unit),
        const Text('Use a wallet on this TV', style: Lettering.title),
        const SizedBox(height: 2 * Space.unit),
        const SizedBox(
          width: 1280,
          child: Text(
              'Send your membership tokens to the TV wallet’s address. The TV then signs requests to open '
              'items automatically, without asking you each time.',
              style: Lettering.body),
        ),
        const SizedBox(height: 4 * Space.unit),
        TvButton(
          label: hasDevice ? 'Use this TV’s wallet' : 'Use this TV',
          onPressed: onUseDevice,
        ),
        const SizedBox(height: 2 * Space.unit),
        const Text('Choose Back to keep browsing items open to all.', style: Lettering.small),
        const Spacer(),
      ],
    );
  }
}

enum _Step { preparing, scan, approve, expired, failed }

class _SignIn extends StatefulWidget {
  const _SignIn({required this.leavesWhenDone, required this.onUseDevice});

  final bool leavesWhenDone;
  final VoidCallback onUseDevice;

  @override
  State<_SignIn> createState() => _SignInState();
}

class _SignInState extends State<_SignIn> {
  late final _wallet = ServicesScope.of(context).wallet;
  final _button = FocusNode(debugLabel: 'new code');
  PairingOffer? _offer;
  HavenException? _error;
  Timer? _tick;
  _Step _step = _Step.preparing;

  /// Answers to an older code are ignored.
  int _round = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_begin());
  }

  @override
  void dispose() {
    _round++;
    _tick?.cancel();
    _offer?.cancel();
    _button.dispose();
    super.dispose();
  }

  Future<void> _begin() async {
    final round = ++_round;
    _tick?.cancel();
    _offer?.cancel();
    setState(() {
      _offer = null;
      _error = null;
      _step = _Step.preparing;
    });
    try {
      final offer = await _wallet.offer();
      if (round != _round) {
        offer.cancel();
        return;
      }
      setState(() {
        _offer = offer;
        _step = _Step.scan;
      });
      _tick = Timer.periodic(const Duration(seconds: 1), (_) => setState(() {}));
      unawaited(offer.phoneConnected.then((_) {
        if (round == _round) setState(() => _step = _Step.approve);
      }, onError: (Object _) {}));

      final session = await offer.session;
      if (round != _round) {
        // Approved after this screen was left. Nobody here is waiting for it any more.
        unawaited(_wallet.discard(session));
        return;
      }
      _tick?.cancel();
      if (!mounted) {
        unawaited(_wallet.discard(session));
        return;
      }
      // Taken before accepting: this widget is replaced as soon as someone is signed in.
      final navigator = Navigator.of(context);
      final leaves = widget.leavesWhenDone;
      await _wallet.accept(session);
      if (leaves) unawaited(navigator.maybePop());
    } on HavenException catch (error) {
      if (round != _round) return;
      _tick?.cancel();
      setState(() {
        _offer = null;
        _error = error;
        _step = error.code == HavenErrorCode.signingTimedOut ? _Step.expired : _Step.failed;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _button.requestFocus();
      });
    }
  }

  void _useDevice() {
    _round++;
    _tick?.cancel();
    _offer?.cancel();
    widget.onUseDevice();
  }

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const BackButtonLine(autofocus: true),
          Expanded(
            child: Row(
              children: [
                SizedBox.square(dimension: 640, child: _code()),
                const SizedBox(width: 8 * Space.unit),
                Expanded(child: _steps()),
              ],
            ),
          ),
        ],
      );

  Widget _code() {
    final offer = _offer;
    if (offer != null) return QrPicture(data: offer.uri);
    return Container(
      decoration: BoxDecoration(color: Palette.moss.night, borderRadius: Space.controlCorners),
      child: Column(
        mainAxisAlignment: MainAxisAlignment.center,
        children: [
          const CustomPaint(size: Size(360, 360), painter: _PhonePrint()),
          const SizedBox(height: 3 * Space.unit),
          if (_step == _Step.preparing)
            const PassingLight(width: 320)
          else
            const Text('No active code', style: Lettering.body),
        ],
      ),
    );
  }

  Widget _steps() {
    final deviceLabel = _wallet.hasDeviceWallet ? 'Use this TV’s wallet' : 'Use this TV';
    if (_step == _Step.expired || _step == _Step.failed) {
      final words = _step == _Step.expired
          ? (
              heading: 'That code has expired',
              text: 'Codes last five minutes. Get a new one when you have your phone at hand, or '
                  'use a wallet on this TV instead.'
            )
          : errorWords(_error!);
      return Column(
        mainAxisAlignment: MainAxisAlignment.center,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(words.heading, style: Lettering.title),
          const SizedBox(height: 2 * Space.unit),
          Text(words.text, style: Lettering.body),
          const SizedBox(height: 4 * Space.unit),
          Wrap(
            spacing: 2 * Space.unit,
            runSpacing: 2 * Space.unit,
            children: [
              TvButton(
                  label: 'New code', focusNode: _button, onPressed: () => unawaited(_begin())),
              TvButton(label: deviceLabel, onPressed: _useDevice),
            ],
          ),
        ],
      );
    }
    final left = _offer?.expiresAt.difference(DateTime.now()) ?? Duration.zero;
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Semantics(
          liveRegion: true,
          header: true,
          child: Text(switch (_step) {
            _Step.preparing => 'Getting a code',
            _Step.approve => 'Approve on your phone',
            _ => 'Sign in with your phone',
          }, style: Lettering.title),
        ),
        const SizedBox(height: 3 * Space.unit),
        _StepLine(1, 'Open your wallet app',
            isNow: _step == _Step.scan, isDone: _step == _Step.approve),
        _StepLine(2, 'Scan this code with it',
            isNow: _step == _Step.scan, isDone: _step == _Step.approve),
        _StepLine(3, 'Approve the connection', isNow: _step == _Step.approve),
        const SizedBox(height: 2 * Space.unit),
        SizedBox(
          height: 60,
          child: switch (_step) {
            _Step.approve => const Text('Waiting for approval', style: Lettering.body),
            _Step.scan => Text('This code works for ${clock(left)}',
                style: Lettering.body.copyWith(fontFeatures: Lettering.steady)),
            _ => null,
          },
        ),
        const SizedBox(height: 2 * Space.unit),
        const ColoredBox(color: Color(0xff518578), child: SizedBox(height: 3, width: double.infinity)),
        const SizedBox(height: 2 * Space.unit),
        const Text(
            'Your private key stays on your phone. You can also use a wallet on this TV '
            'without a phone app. Send membership tokens to its address.',
            style: Lettering.small),
        const SizedBox(height: 2.5 * Space.unit),
        TvButton(label: deviceLabel, onPressed: _useDevice),
      ],
    );
  }
}

/// A phone and clock, deliberately unlike a scannable code.
class _PhonePrint extends CustomPainter {
  const _PhonePrint();

  @override
  void paint(Canvas canvas, Size size) {
    final ink = Paint();
    void panel(Rect rect, double radius, Color color) => canvas.drawRRect(
        RRect.fromRectAndRadius(rect, Radius.circular(radius)), ink..color = color);
    canvas.drawCircle(const Offset(180, 180), 175, ink..color = const Color(0xff30534c));
    panel(const Rect.fromLTWH(78, 24, 174, 312), 30, const Color(0xff9ac8af));
    panel(const Rect.fromLTWH(90, 36, 150, 288), 20, Palette.soot);
    panel(const Rect.fromLTWH(138, 51, 54, 8), 4, Palette.dust);
    panel(const Rect.fromLTWH(128, 302, 74, 7), 3, Palette.dust);
    canvas.drawCircle(const Offset(242, 211), 85, ink..color = Palette.moss.night);
    canvas.drawCircle(const Offset(242, 211), 74, ink..color = const Color(0xfff7cd8e));
    ink..color = Palette.ink..strokeWidth = 12..strokeCap = StrokeCap.round;
    canvas.drawLine(const Offset(242, 211), const Offset(242, 166), ink);
    canvas.drawLine(const Offset(242, 211), const Offset(274, 230), ink);
  }

  @override
  bool shouldRepaint(_PhonePrint oldDelegate) => false;
}

class _StepLine extends StatelessWidget {
  const _StepLine(this.number, this.text, {required this.isNow, this.isDone = false});

  final int number;
  final String text;
  final bool isNow;
  final bool isDone;

  @override
  Widget build(BuildContext context) {
    final color = isNow ? Palette.chalk : Palette.dust;
    return Padding(
      padding: const EdgeInsets.only(bottom: 2 * Space.unit),
      child: Row(
        children: [
          Container(
            width: 60,
            height: 60,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: isNow ? const Color(0xff9ac8af) : Palette.panel,
              border: isNow || isDone ? null : Border.all(width: 2, color: color),
            ),
            child: Text('$number',
                style: Lettering.body.copyWith(
                    height: 1,
                    color: isNow ? Palette.ink : color,
                    fontWeight: FontWeight.w700)),
          ),
          const SizedBox(width: 2 * Space.unit),
          Expanded(
            child: Text(text,
                style: Lettering.body.copyWith(
                    color: color, fontWeight: isNow ? FontWeight.w700 : FontWeight.w400)),
          ),
        ],
      ),
    );
  }
}
