import 'dart:async';

import 'package:flutter/widgets.dart';

import '../app/services.dart';
import '../domain/media_kind.dart';
import '../ui/copy.dart';
import '../ui/glyphs.dart';
import '../ui/look.dart';
import '../ui/room_print.dart';
import '../ui/selectable.dart';
import '../ui/signs.dart';
import 'account_screen.dart';
import 'room_screen.dart';
import 'search_screen.dart';
import 'settings_screen.dart';

export '../ui/room_print.dart' show roomPlaces;

const _hall = Rect.fromLTWH(96, 578, 1728, 112);

/// The main screen: the house from above, with every media type in view.
class PlanScreen extends StatelessWidget {
  const PlanScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final services = ServicesScope.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge([services.library, services.membership, services.wallet]),
      builder: (context, _) => Stack(
        children: [
          const Positioned.fill(child: ColoredBox(color: Palette.soot)),
          for (final MapEntry(key: kind, value: place) in roomPlaces.entries)
            Positioned.fromRect(
              rect: place,
              child: _Room(kind: kind, place: place),
            ),
          Positioned.fromRect(rect: _hall, child: const _Hall()),
        ],
      ),
    );
  }
}

/// The plan before anything is known: the same shapes, unlit. Follows the splash without a jump.
class UnlitPlan extends StatelessWidget {
  const UnlitPlan({super.key});

  @override
  Widget build(BuildContext context) => Stack(
    children: [
      const Positioned.fill(child: ColoredBox(color: Palette.soot)),
      for (final MapEntry(key: kind, value: place) in roomPlaces.entries)
        Positioned.fromRect(
          rect: place,
          child: RoomPrint(kind: kind),
        ),
      Positioned.fromRect(
        rect: _hall,
        child: const Align(alignment: Alignment.centerRight, child: PassingLight(width: 300)),
      ),
    ],
  );
}

class _Room extends StatelessWidget {
  const _Room({required this.kind, required this.place});

  final MediaKind kind;
  final Rect place;

  @override
  Widget build(BuildContext context) {
    final services = ServicesScope.of(context);
    final items = services.library.room(kind);
    final count = services.library.hasLoaded
        ? roomCount(kind, items.length, items.where(services.membership.opens).length)
        : services.library.isLoading
        ? 'Looking…'
        : 'Not known yet';
    final isLarge = place.height > 400;
    return Selectable(
      label: '${roomName(kind)}. $count',
      autofocus: kind == MediaKind.video,
      onPressed: () => Navigator.of(context).push(
        GrowRoute<void>(
          from: place,
          builder: (_) => RoomScreen(kind: kind),
        ),
      ),
      builder: (context, light) {
        final lit = light != Light.off;
        return AnimatedScale(
          scale: light == Light.pressed ? 0.985 : (lit ? 1.018 : 1),
          curve: Curves.easeOutCubic,
          duration: Motion.of(context, Motion.selection),
          child: Stack(
            fit: StackFit.expand,
            children: [
              RoomPrint(kind: kind),
              Positioned(
                left: isLarge ? 44 : 34,
                right: 30,
                bottom: isLarge ? 38 : 30,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        roomName(kind),
                        maxLines: 1,
                        style: isLarge ? Lettering.title : Lettering.heading,
                      ),
                    ),
                    const SizedBox(height: 6),
                    FittedBox(
                      fit: BoxFit.scaleDown,
                      child: Text(
                        count,
                        maxLines: 1,
                        style: Lettering.small.copyWith(color: const Color(0xffe1e6eb)),
                      ),
                    ),
                  ],
                ),
              ),
              if (lit)
                IgnorePointer(
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      borderRadius: RoomPrint.corners,
                      border: Border.all(color: Palette.glow, width: 7),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    );
  }
}

class _Hall extends StatelessWidget {
  const _Hall();

  @override
  Widget build(BuildContext context) {
    final services = ServicesScope.of(context);
    // Listens itself: as a const widget it is not rebuilt when the plan around it is.
    return ListenableBuilder(
      listenable: services.wallet,
      builder: (context, _) {
        final walletName = services.wallet.walletName;
        void go(Widget screen) =>
            Navigator.of(context).push(FadeRoute<void>(builder: (_) => screen));
        return Row(
          children: [
            TvButton(
              quiet: true,
              label: 'Search',
              glyph: Glyph.search,
              onPressed: () => go(const SearchScreen()),
            ),
            const SizedBox(width: 2 * Space.unit),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 380),
              child: TvButton(
                quiet: true,
                label: walletName ?? 'Sign in',
                glyph: Glyph.person,
                onPressed: () => go(const AccountScreen()),
              ),
            ),
            const SizedBox(width: 2 * Space.unit),
            TvButton(
              quiet: true,
              label: 'Settings',
              glyph: Glyph.settings,
              onPressed: () => go(const SettingsScreen()),
            ),
            const SizedBox(width: 2 * Space.unit),
            TvButton(
              quiet: true,
              label: 'Refresh',
              glyph: Glyph.refresh,
              // Stays selectable while loading, so the light never vanishes from under someone.
              onPressed: () => unawaited(services.refresh(fresh: true)),
            ),
            const SizedBox(width: 3 * Space.unit),
            const Expanded(
              child: Align(alignment: Alignment.centerRight, child: _Status()),
            ),
          ],
        );
      },
    );
  }
}

/// The hall's far end: whether the library is loading, or why it could not.
class _Status extends StatelessWidget {
  const _Status();

  @override
  Widget build(BuildContext context) {
    final services = ServicesScope.of(context);
    // Listens itself: as a const widget it is not rebuilt when the plan around it is.
    return ListenableBuilder(
      listenable: Listenable.merge([services.library, services.membership, services.wallet]),
      builder: (context, _) => _status(services),
    );
  }

  Widget _status(Services services) {
    if (services.library.isLoading || services.membership.isChecking) {
      return const PassingLight(width: 300);
    }
    final error = services.library.error;
    if (error != null) {
      final words = errorWords(error);
      return Text(
        '${words.heading}. ${services.library.hasLoaded ? 'Showing what was here.' : 'Choose Refresh to try again.'}',
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        textAlign: TextAlign.right,
        style: Lettering.small.copyWith(color: Palette.chalk),
      );
    }
    if (services.wallet.endedByPhone) {
      return const Text(
        'Your phone ended the connection. Sign in again to open more.',
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        textAlign: TextAlign.right,
        style: Lettering.small,
      );
    }
    return const SizedBox.shrink();
  }
}
