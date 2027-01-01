import 'package:flutter/widgets.dart';

import '../../app/services.dart';
import '../../core/format.dart';
import '../../ui/look.dart';

/// A bookmark, not an access promise. Only the selected item needs a listener.
class SavedProgress extends StatelessWidget {
  const SavedProgress({super.key, required this.id});

  final String id;

  @override
  Widget build(BuildContext context) {
    final services = ServicesScope.of(context);
    return ListenableBuilder(
      listenable: Listenable.merge([services.places, services.settings]),
      builder: (context, _) {
        final place = services.places.of(id);
        if (place == null || place.at <= Duration.zero || place.at >= place.length) {
          return const SizedBox.shrink();
        }
        final at = clock(place.at);
        final left = clock(place.length - place.at);
        return Semantics(
          label: 'Saved at $at, $left left',
          excludeSemantics: true,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const SizedBox(height: Space.unit),
              SizedBox(
                height: 8,
                width: double.infinity,
                child: ColoredBox(
                  color: Palette.dust.withValues(alpha: 0.26),
                  child: FractionallySizedBox(
                    alignment: Alignment.centerLeft,
                    widthFactor: place.at.inMicroseconds / place.length.inMicroseconds,
                    child: const ColoredBox(color: Palette.chalk),
                  ),
                ),
              ),
              const SizedBox(height: Space.unit),
              FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  'Saved at $at   ·   $left left',
                  style: Lettering.small.copyWith(
                    color: Palette.chalk,
                    fontFeatures: Lettering.steady,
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
