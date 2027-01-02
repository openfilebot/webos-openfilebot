import 'dart:async';

import 'package:flutter/widgets.dart';

import '../app/services.dart';
import '../core/format.dart';
import '../domain/gate.dart';
import '../domain/media_item.dart';
import '../domain/media_kind.dart';
import '../state/opening.dart';
import '../ui/copy.dart';
import '../ui/facts.dart';
import '../ui/glyphs.dart';
import '../ui/look.dart';
import '../ui/room_print.dart';
import '../ui/selectable.dart';
import '../ui/signs.dart';
import 'account_screen.dart';
import 'add_tokens_screen.dart';
import 'rooms/saved_progress.dart';
import 'viewers/viewer.dart';

/// Stands between choosing something and seeing it. Opens at once when nothing needs saying.
class DoorScreen extends StatefulWidget {
  const DoorScreen({super.key, required this.item, this.quiet = false});

  final MediaItem item;

  /// Going from one part or picture to the next: stay dark while working, and only show the door if
  /// there is something to ask.
  final bool quiet;

  @override
  State<DoorScreen> createState() => _DoorScreenState();
}

class _DoorScreenState extends State<DoorScreen> {
  late final Services _services = ServicesScope.of(context);
  late final Opening _opening = _services.opening(widget.item);
  final _first = FocusNode(debugLabel: 'door');

  @override
  void initState() {
    super.initState();
    _opening.addListener(_changed);
    unawaited(_opening.begin());
  }

  @override
  void dispose() {
    _opening.dispose();
    _first.dispose();
    super.dispose();
  }

  void _changed() {
    if (_opening.state case DoorOpen(:final file, :final startAt)) {
      // Back may have been pressed while the last step finished.
      if (!mounted || !(ModalRoute.of(context)?.isCurrent ?? false)) {
        file.close();
        return;
      }
      unawaited(Navigator.of(context).pushReplacement(
          FadeRoute<void>(builder: (_) => viewerFor(file, startAt: startAt))));
      return;
    }
    setState(() {});
    // The buttons have changed, so the light goes to the new first one.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _first.requestFocus();
    });
  }

  Future<void> _signIn() async {
    await Navigator.of(context)
        .push(FadeRoute<void>(builder: (_) => const AccountScreen(leavesWhenDone: true)));
    if (mounted && _services.wallet.isSignedIn) unawaited(_opening.begin());
  }

  /// Sends the wallet's missing tokens: the deposit screen opens on this item's community.
  Future<void> _addTokens(MembershipGate? gate) async {
    await Navigator.of(context)
        .push(FadeRoute<void>(builder: (_) => AddTokensScreen(gate: gate)));
    if (mounted && _services.wallet.isSignedIn) unawaited(_opening.begin());
  }

  void _back() => unawaited(Navigator.of(context).maybePop());

  @override
  Widget build(BuildContext context) {
    final state = _opening.state;
    final paint = paintOf(widget.item.kind);
    if (widget.quiet && (state is DoorWorking || state is DoorOpen)) {
      return ColoredBox(
        color: Palette.soot,
        child: Focus(
          focusNode: _first,
          autofocus: true,
          child: const Center(child: PassingLight()),
        ),
      );
    }
    final gate = widget.item.record?.gate ?? widget.item.gate;
    final community = gate == null ? null : _services.membership.nameOf(gate);
    final (DoorWords? words, List<Widget> buttons) = switch (state) {
      DoorWorking() => (
          null,
          [_button('Back', _back, first: true)],
        ),
      DoorShut(:final reason) => (
          shutWords(reason,
              community: community,
              pdf: widget.item.documentFormat == DocumentFormat.pdf,
              isDeviceWallet: _services.wallet.isDevice),
          [
            if (reason == ShutReason.signIn) _button('Sign in', _signIn, first: true),
            if (reason == ShutReason.notMember && _services.wallet.isSignedIn) ...[
              _button('Add tokens', () => unawaited(_addTokens(gate)), first: true),
              _button('Check again', _opening.begin),
            ],
            if (reason == ShutReason.couldNotCheck)
              _button('Try again', _opening.begin, first: true),
            _button('Back', _back,
                first: reason != ShutReason.signIn &&
                    reason != ShutReason.couldNotCheck &&
                    !(reason == ShutReason.notMember && _services.wallet.isSignedIn)),
          ],
        ),
      DoorFailed(:final error) => (
          errorWords(error),
          [_button('Try again', _opening.begin, first: true), _button('Back', _back)],
        ),
      DoorAskPhone() => (
          askPhoneWords,
          [_button('Ask my phone', _opening.askPhone, first: true), _button('Not now', _back)],
        ),
      DoorWaitingForPhone() => (
          waitingWords,
          [_button('Cancel', _opening.stopWaiting, first: true)],
        ),
      DoorCarryOn(:final at) => (
          (heading: 'Carry on?', text: 'You stopped at ${clock(at)}.'),
          [
            _button('Carry on from ${clock(at)}', _opening.carryOn, first: true),
            _button('Start again', _opening.startAgain),
            _button('Back', _back),
          ],
        ),
      DoorOpen() => (null, const <Widget>[]),
    };

    final title = widget.item.title;
    return ColoredBox(
      color: paint.full,
      child: SafeFrame(
        child: Row(
          children: [
            Container(
              width: 420,
              padding: const EdgeInsets.all(2 * Space.unit),
              decoration: BoxDecoration(color: paint.night, borderRadius: RoomPrint.corners),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  ExcludeSemantics(
                    child: FittedBox(
                      child: SizedBox.fromSize(
                        size: roomPlaces[widget.item.kind]!.size,
                        child: RoomPrint(kind: widget.item.kind),
                      ),
                    ),
                  ),
                  if (state is DoorCarryOn) SavedProgress(id: widget.item.id),
                  const SizedBox(height: 2 * Space.unit),
                  Text(roomName(widget.item.kind), style: Lettering.body),
                  const SizedBox(height: Space.unit),
                  ListenableBuilder(
                    listenable: _services.membership,
                    builder: (context, _) => Text(
                      factsOf(widget.item, _services.membership).join('\n'),
                      maxLines: 10,
                      overflow: TextOverflow.ellipsis,
                      style: Lettering.small,
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(width: 5 * Space.unit),
            Expanded(
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // The one place a title is always complete.
                  Text(title, style: title.length > 56 ? Lettering.heading : Lettering.title),
                  const SizedBox(height: 3 * Space.unit),
                  ColoredBox(
                    color: Palette.dust.withValues(alpha: 0.25),
                    child: const SizedBox(width: double.infinity, height: 2),
                  ),
                  const SizedBox(height: 3 * Space.unit),
                  Semantics(
                    liveRegion: true,
                    child: words == null
                        ? _Working(state)
                        : Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(words.heading, style: Lettering.heading),
                              const SizedBox(height: Space.unit),
                              Text(words.text, style: Lettering.body),
                              if (state is DoorWaitingForPhone) ...[
                                const SizedBox(height: 3 * Space.unit),
                                const PassingLight(),
                              ],
                            ],
                          ),
                  ),
                  const SizedBox(height: 4 * Space.unit),
                  Wrap(spacing: 2 * Space.unit, runSpacing: 2 * Space.unit, children: buttons),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _button(String label, VoidCallback onPressed, {bool first = false}) => TvButton(
        label: label,
        glyph: label == 'Back' ? Glyph.back : null,
        focusNode: first ? _first : null,
        autofocus: first,
        onPressed: onPressed,
      );
}

class _Working extends StatelessWidget {
  const _Working(this.state);

  final DoorState state;

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
              switch (state) {
                DoorWorking(:final task) => taskWords(task),
                _ => taskWords(DoorTask.unlocking),
              },
              style: Lettering.body),
          const SizedBox(height: 2 * Space.unit),
          const PassingLight(),
        ],
      );
}
