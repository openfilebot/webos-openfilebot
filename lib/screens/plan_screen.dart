import 'dart:async';

import 'package:flutter/widgets.dart';

import '../app/services.dart';
import '../domain/media_kind.dart';
import '../ui/copy.dart';
import '../ui/glyphs.dart';
import '../ui/look.dart';
import '../ui/selectable.dart';
import '../ui/signs.dart';
import 'account_screen.dart';
import 'room_screen.dart';
import 'search_screen.dart';
import 'settings_screen.dart';

/// Where each room lies on the plan. The splash image uses the same places.
const roomPlaces = {
  MediaKind.video: Rect.fromLTWH(96, 54, 1056, 500),
  MediaKind.image: Rect.fromLTWH(1176, 54, 648, 500),
  MediaKind.audio: Rect.fromLTWH(96, 714, 696, 312),
  MediaKind.document: Rect.fromLTWH(816, 714, 600, 312),
  MediaKind.other: Rect.fromLTWH(1440, 714, 384, 312),
};

const _hall = Rect.fromLTWH(96, 578, 1728, 112);

/// The gap in the wall between a room and the hall.
Rect _doorway(Rect room) => Rect.fromLTWH(
    room.center.dx - 60, room.bottom < _hall.top ? room.bottom : _hall.bottom, 120, 24);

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
          for (final MapEntry(key: kind, value: place) in roomPlaces.entries)
            Positioned.fromRect(
                rect: _doorway(place), child: ColoredBox(color: paintOf(kind).night)),
          for (final MapEntry(key: kind, value: place) in roomPlaces.entries)
            Positioned.fromRect(rect: place, child: _Room(kind: kind, place: place)),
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
          for (final MapEntry(key: kind, value: place) in roomPlaces.entries)
            Positioned.fromRect(
                rect: _doorway(place), child: ColoredBox(color: paintOf(kind).night)),
          for (final MapEntry(key: kind, value: place) in roomPlaces.entries)
            Positioned.fromRect(rect: place, child: ColoredBox(color: paintOf(kind).night)),
          Positioned.fromRect(
            rect: _hall,
            child: const Row(
              children: [
                Text('Haven', style: Lettering.heading),
                Spacer(),
                PassingLight(),
              ],
            ),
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
    final opens = [for (final item in items) services.membership.opens(item)];
    final count = services.library.hasLoaded
        ? roomCount(kind, items.length, opens.where((open) => open).length)
        : services.library.isLoading
            ? 'Looking…'
            : 'Not known yet';
    final isLarge = place.height > 400;
    final paint = paintOf(kind);
    return Selectable(
      label: '${roomName(kind)}. $count',
      autofocus: kind == MediaKind.video,
      onPressed: () => Navigator.of(context)
          .push(GrowRoute<void>(from: place, builder: (_) => RoomScreen(kind: kind))),
      builder: (context, light) {
        final lit = light != Light.off;
        return AnimatedContainer(
          duration: Motion.of(context, Motion.selection),
          color: lit ? paint.full : paint.night,
          // In front, so that the frame changing thickness never moves what is inside.
          foregroundDecoration: BoxDecoration(
            border: Border.all(
              width: light == Light.pressed ? 20 : 12,
              color: Palette.glow.withValues(alpha: lit ? 1 : 0),
            ),
          ),
          padding: const EdgeInsets.fromLTRB(44, 36, 44, 40),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(roomName(kind),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: isLarge ? Lettering.title : Lettering.heading),
              const SizedBox(height: 6),
              Text(count,
                  maxLines: 2, overflow: TextOverflow.ellipsis, style: Lettering.small),
              SizedBox(height: isLarge ? 44 : 24),
              Expanded(
                child: Furniture(
                    kind: kind, opens: opens, color: lit ? Palette.chalk : Palette.dust),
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
            const Text('Haven', style: Lettering.heading),
            const SizedBox(width: 4 * Space.unit),
            TvButton(
                label: 'Search', glyph: Glyph.search, onPressed: () => go(const SearchScreen())),
            const SizedBox(width: 2 * Space.unit),
            ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 380),
              child: TvButton(
                  label: walletName ?? 'Sign in',
                  glyph: Glyph.person,
                  onPressed: () => go(const AccountScreen())),
            ),
            const SizedBox(width: 2 * Space.unit),
            TvButton(
                label: 'Settings',
                glyph: Glyph.settings,
                onPressed: () => go(const SettingsScreen())),
            const SizedBox(width: 2 * Space.unit),
            TvButton(
              label: 'Refresh',
              glyph: Glyph.refresh,
              // Stays selectable while loading, so the light never vanishes from under someone.
              onPressed: () => unawaited(services.refresh(fresh: true)),
            ),
            const SizedBox(width: 3 * Space.unit),
            const Expanded(
                child: Align(alignment: Alignment.centerRight, child: _Status())),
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
      listenable: Listenable.merge(
          [services.library, services.membership, services.wallet]),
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
      return Text('${words.heading}. ${services.library.hasLoaded ? 'Showing what was here.' : 'Choose Refresh to try again.'}',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.right,
          style: Lettering.small.copyWith(color: Palette.chalk));
    }
    if (services.wallet.endedByPhone) {
      return const Text('Your phone ended the connection. Sign in again to open more.',
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          textAlign: TextAlign.right,
          style: Lettering.small);
    }
    return const SizedBox.shrink();
  }
}
