import 'dart:async';

import 'package:flutter/widgets.dart';

import '../app/services.dart';
import '../core/errors.dart';
import '../core/format.dart';
import '../domain/gate.dart';
import '../state/deposit.dart';
import '../ui/copy.dart';
import '../ui/look.dart';
import '../ui/qr_code.dart';
import '../ui/selectable.dart';
import '../ui/signs.dart';
import 'account_screen.dart';

/// Send a community its token: pick one, scan the code, watch until it arrives.
///
/// The code a wallet app opens already knows the token, the network, this TV's address and how
/// much is still missing.
class AddTokensScreen extends StatefulWidget {
  const AddTokensScreen({super.key, this.gate});

  /// Opens straight on the community this gate belongs to, when the library lists it.
  final MembershipGate? gate;

  @override
  State<AddTokensScreen> createState() => _AddTokensScreenState();
}

class _AddTokensScreenState extends State<AddTokensScreen> {
  Community? _chosen;
  bool _browsing = false;

  Community? _preselected(Services services) {
    final wanted = widget.gate?.key;
    if (wanted == null) return null;
    for (final community in services.library.communities) {
      if (community.gate.key == wanted) return community;
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final services = ServicesScope.of(context);
    return ColoredBox(
      color: Palette.soot,
      child: SafeFrame(
        child: ListenableBuilder(
          listenable: Listenable.merge([services.library, services.wallet]),
          builder: (context, _) {
            if (!services.wallet.isSignedIn) return const _SignInFirst();
            if (!services.library.hasLoaded) {
              final error = services.library.error;
              return error == null
                  ? const Center(child: PassingLight())
                  : _IndexFailed(error: error);
            }
            final shown = _browsing ? null : (_chosen ?? _preselected(services));
            if (shown != null) {
              return _DepositView(
                key: ValueKey('${shown.gate.key}:${services.wallet.address}'),
                community: shown,
                onChooseAnother: () => setState(() {
                  _chosen = null;
                  _browsing = true;
                }),
              );
            }
            return _Choose(
              communities: services.library.communities,
              loading: services.library.isLoading,
              onPick: (community) => setState(() {
                _chosen = community;
                _browsing = false;
              }),
            );
          },
        ),
      ),
    );
  }
}

class _IndexFailed extends StatelessWidget {
  const _IndexFailed({required this.error});

  final HavenException error;

  @override
  Widget build(BuildContext context) {
    final services = ServicesScope.of(context);
    final words = errorWords(error);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const BackButtonLine(autofocus: true),
        const Spacer(),
        Text(words.heading, style: Lettering.title),
        const SizedBox(height: 2 * Space.unit),
        SizedBox(width: 1280, child: Text(words.text, style: Lettering.body)),
        const SizedBox(height: 4 * Space.unit),
        TvButton(
          label: 'Try again',
          onPressed: () => unawaited(services.library.load(fresh: true)),
        ),
        const Spacer(),
      ],
    );
  }
}

class _SignInFirst extends StatelessWidget {
  const _SignInFirst();

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const BackButtonLine(autofocus: true),
          const Spacer(),
          const Text('Sign in first', style: Lettering.title),
          const SizedBox(height: 2 * Space.unit),
          const SizedBox(
            width: 1280,
            child: Text(
                'Tokens go to the wallet signed in here, so there has to be one. A phone or this '
                'TV’s own wallet both work.',
                style: Lettering.body),
          ),
          const SizedBox(height: 4 * Space.unit),
          TvButton(
            label: 'Sign in',
            onPressed: () => unawaited(Navigator.of(context).push(FadeRoute<void>(
                builder: (_) => const AccountScreen(leavesWhenDone: true)))),
          ),
          const Spacer(),
        ],
      );
}

class _Choose extends StatelessWidget {
  const _Choose({
    required this.communities,
    required this.loading,
    required this.onPick,
  });

  final List<Community> communities;
  final bool loading;
  final ValueChanged<Community> onPick;

  @override
  Widget build(BuildContext context) {
    final services = ServicesScope.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            BackButtonLine(autofocus: communities.isEmpty),
            const SizedBox(width: 3 * Space.unit),
            const Expanded(child: Text('Which community?', style: Lettering.heading)),
            if (communities.isNotEmpty)
              Text(counted(communities.length, 'community', 'communities'), style: Lettering.small),
          ],
        ),
        const SizedBox(height: 2 * Space.unit),
        const Text('Each one asks for its own token.', style: Lettering.body),
        const SizedBox(height: 2 * Space.unit),
        if (communities.isEmpty)
          Expanded(
            child: Center(
              child: loading
                  ? const PassingLight()
                  : const Text('No communities yet. They appear once something sealed is '
                      'listed.', style: Lettering.body),
            ),
          )
        else
          Expanded(
            child: ListView.builder(
              padding: EdgeInsets.zero,
              itemExtent: 120,
              itemCount: communities.length,
              itemBuilder: (_, index) => _row(communities[index], services, first: index == 0),
            ),
          ),
      ],
    );
  }

  Widget _row(Community community, Services services, {required bool first}) {
    final gate = community.gate;
    final name = services.membership.nameOf(gate) ?? shortAddress(gate.contract);
    return Selectable(
      label: '$name, ${counted(community.items, 'item', 'items')}, ${gate.chain.label}',
      autofocus: first,
      onLit: () => unawaited(services.membership.learnNames([gate])),
      onPressed: () => onPick(community),
      builder: (context, light) {
        final lit = light != Light.off;
        return AnimatedContainer(
          duration: Motion.of(context, Motion.selection),
          margin: const EdgeInsets.only(bottom: Space.unit),
          padding: const EdgeInsets.symmetric(horizontal: 2.5 * Space.unit),
          decoration: BoxDecoration(
            color: switch (light) {
              Light.off => Palette.panel,
              Light.lit => Palette.glow,
              Light.pressed => Palette.glowPressed,
            },
            borderRadius: Space.controlCorners,
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: Lettering.body
                            .copyWith(color: lit ? Palette.ink : Palette.chalk)),
                    const SizedBox(height: 4),
                    Text(
                      '${counted(community.items, 'item', 'items')} · ${gate.chain.label} · '
                      '${gate.contract}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Lettering.small.copyWith(
                          color: lit ? Palette.inkSoft : Palette.dust,
                          fontFeatures: Lettering.steady),
                    ),
                  ],
                ),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _DepositView extends StatefulWidget {
  const _DepositView({super.key, required this.community, required this.onChooseAnother});

  final Community community;
  final VoidCallback onChooseAnother;

  @override
  State<_DepositView> createState() => _DepositViewState();
}

class _DepositViewState extends State<_DepositView> {
  late final Services _services = ServicesScope.of(context);
  late final Deposit _deposit = Deposit(
    community: widget.community,
    owner: _services.wallet.address!,
    evm: _services.evm,
    membership: _services.membership,
  );

  @override
  void initState() {
    super.initState();
    unawaited(_services.membership.learnNames([widget.community.gate]));
    _deposit.start();
  }

  @override
  void dispose() {
    _deposit.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final community = widget.community;
    return ListenableBuilder(
      listenable: Listenable.merge([_deposit, _services.membership]),
      builder: (context, _) {
        if (_deposit.arrived) return _Arrived(community: community);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                BackButtonLine(autofocus: true),
                SizedBox(width: 3 * Space.unit),
                Text('Add tokens', style: Lettering.heading),
              ],
            ),
            const SizedBox(height: 2 * Space.unit),
            Expanded(
              child: Row(
                children: [
                  SizedBox.square(dimension: 520, child: QrPicture(data: _deposit.link, size: 520)),
                  const SizedBox(width: 5 * Space.unit),
                  Expanded(child: _facts(community)),
                ],
              ),
            ),
            const SizedBox(height: 3 * Space.unit),
            Wrap(
              spacing: 2 * Space.unit,
              runSpacing: 2 * Space.unit,
              children: [
                TvButton(label: 'Another community', onPressed: widget.onChooseAnother),
              ],
            ),
          ],
        );
      },
    );
  }

  Widget _facts(Community community) {
    final gate = community.gate;
    final reading = _deposit.reading;
    final decimals = reading?.decimals;
    final symbol = reading?.symbol;
    final name = _services.membership.nameOf(gate) ?? shortAddress(gate.contract);
    final places = decimals ?? 0;
    final held = reading?.held;
    final have = tokenAmount(_deposit.held, places);
    final need = tokenAmount(community.needed, places);
    final String progress;
    if (held == null) {
      progress = _deposit.trouble
          ? 'Cannot reach ${gate.chain.label}. Still trying.'
          : 'Looking at this wallet';
    } else if (held == BigInt.zero && decimals == null) {
      progress = 'Nothing here yet. Watching ${gate.chain.label}.';
    } else {
      final of = symbol == null ? need : '$need $symbol';
      progress = 'Have $have of $of on ${gate.chain.label}. Watching.';
    }
    return Column(
      mainAxisAlignment: MainAxisAlignment.center,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(name, maxLines: 2, overflow: TextOverflow.ellipsis, style: Lettering.heading),
        const SizedBox(height: Space.unit),
        Text(
          decimals == null
              ? 'Hold enough of its token on ${gate.chain.label}.'
              : 'Hold $need ${symbol ?? 'of its token'} on ${gate.chain.label}.',
          style: Lettering.body,
        ),
        const SizedBox(height: 2 * Space.unit),
        Row(
          children: [
            const PassingLight(width: 168),
            const SizedBox(width: 2 * Space.unit),
            Flexible(child: Text(progress, style: Lettering.small)),
          ],
        ),
        const SizedBox(height: 3 * Space.unit),
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(horizontal: 24, vertical: 16),
          decoration: BoxDecoration(color: Palette.moss.night, borderRadius: Space.controlCorners),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('Send to, on ${gate.chain.label} only',
                  style: Lettering.small.copyWith(color: const Color(0xff9ac8af))),
              const SizedBox(height: 4),
              Text(
                '${_deposit.owner.substring(0, 20)}\n${_deposit.owner.substring(20)}',
                style: Lettering.body.copyWith(fontFeatures: Lettering.steady),
              ),
            ],
          ),
        ),
        const SizedBox(height: 2 * Space.unit),
        Text('Token contract · Do not send here',
            style: Lettering.small.copyWith(color: const Color(0xffffbc99))),
        const SizedBox(height: 4),
        Text(
          '${gate.contract.substring(0, 20)}\n${gate.contract.substring(20)}',
          style: Lettering.body.copyWith(fontFeatures: Lettering.steady),
        ),
        if (gate.chain.isTestnet) ...[
          const SizedBox(height: 2 * Space.unit),
          Text('${gate.chain.label} is a test network. Send test tokens only.',
              style: Lettering.small.copyWith(color: const Color(0xffffbc99))),
        ],
      ],
    );
  }
}

class _Arrived extends StatelessWidget {
  const _Arrived({required this.community});

  final Community community;

  @override
  Widget build(BuildContext context) {
    final services = ServicesScope.of(context);
    final name = services.membership.nameOf(community.gate) ??
        shortAddress(community.gate.contract);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const BackButtonLine(),
        const Spacer(),
        Semantics(
          liveRegion: true,
          child: Text('You’re in', style: Lettering.title.copyWith(color: const Color(0xff9ac8af))),
        ),
        const SizedBox(height: 2 * Space.unit),
        SizedBox(
          width: 1400,
          child: Text(
            '$name opens for you now: ${counted(community.items, 'item', 'items')}.',
            style: Lettering.body,
          ),
        ),
        const SizedBox(height: 4 * Space.unit),
        TvButton(
          label: 'Done',
          autofocus: true,
          onPressed: () => unawaited(Navigator.of(context).maybePop()),
        ),
        const Spacer(),
      ],
    );
  }
}
