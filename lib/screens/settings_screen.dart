import 'dart:async';

import 'package:flutter/widgets.dart';

import '../app/config.dart';
import '../app/services.dart';
import '../ui/copy.dart';
import '../ui/look.dart';
import '../ui/selectable.dart';
import 'pin_screen.dart';

/// Choices on the left, what each one means on the right.
class SettingsScreen extends StatefulWidget {
  const SettingsScreen({super.key});

  @override
  State<SettingsScreen> createState() => _SettingsScreenState();
}

enum _Setting { pin, remember, forget, textSize, privacy }

class _SettingsScreenState extends State<SettingsScreen> {
  late final _services = ServicesScope.of(context);
  _Setting _chosen = _Setting.pin;

  static const _sizes = ['Small', 'Medium', 'Large'];

  Future<void> _changePin() async {
    final settings = _services.settings;
    if (settings.hasPin) {
      await settings.setPin(null);
      return;
    }
    final digits = await Navigator.of(context)
        .push(FadeRoute<String>(builder: (_) => const PinScreen.choose()));
    if (digits != null) await settings.setPin(digits);
  }

  @override
  Widget build(BuildContext context) {
    final settings = _services.settings;
    final places = _services.places;
    return ColoredBox(
      color: Palette.soot,
      child: SafeFrame(
        child: ListenableBuilder(
          listenable: Listenable.merge([settings, places]),
          builder: (context, _) => Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Row(
                children: [
                  BackButtonLine(),
                  SizedBox(width: 3 * Space.unit),
                  Text('Settings', style: Lettering.heading),
                ],
              ),
              const SizedBox(height: 5 * Space.unit),
              Expanded(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: 820,
                      child: Column(
                        children: [
                          _row(_Setting.pin, 'PIN lock',
                              value: settings.hasPin ? 'On' : 'Off',
                              isOn: settings.hasPin,
                              onPressed: () => unawaited(_changePin())),
                          _row(_Setting.remember, 'Remember where I stopped',
                              value: settings.remembersPlaces ? 'On' : 'Off',
                              isOn: settings.remembersPlaces,
                              onPressed: () => unawaited(
                                  settings.setRemembersPlaces(!settings.remembersPlaces))),
                          _row(_Setting.forget, 'Forget saved places',
                              value: places.isEmpty ? 'None saved' : '',
                              onPressed: () => unawaited(places.forgetAll())),
                          _row(_Setting.textSize, 'Text size in documents',
                              value: _sizes[settings.textSize],
                              onPressed: () =>
                                  unawaited(settings.setTextSize(settings.textSize + 1))),
                          _row(_Setting.privacy, 'Privacy and version', onPressed: () {}),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8 * Space.unit),
                    Expanded(child: _Explained(_chosen)),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _row(_Setting setting, String label,
          {String value = '', bool? isOn, required VoidCallback onPressed}) =>
      Selectable(
        label: value.isEmpty ? label : '$label, $value',
        autofocus: setting == _Setting.pin,
        isOn: isOn,
        onLit: () => setState(() => _chosen = setting),
        onPressed: onPressed,
        builder: (context, light) {
          final lit = light != Light.off;
          return AnimatedContainer(
            duration: Motion.of(context, Motion.selection),
            height: 100,
            padding: const EdgeInsets.symmetric(horizontal: 2.5 * Space.unit),
            decoration: BoxDecoration(
              color: switch (light) {
                Light.off => Palette.glow.withValues(alpha: 0),
                Light.lit => Palette.glow,
                Light.pressed => Palette.glowPressed,
              },
              border: Border(
                  bottom: BorderSide(width: 2, color: Palette.dust.withValues(alpha: 0.35))),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: Lettering.body
                          .copyWith(color: lit ? Palette.ink : Palette.chalk)),
                ),
                Text(value,
                    style: Lettering.small.copyWith(
                        color: lit ? Palette.inkSoft : Palette.dust,
                        fontWeight: FontWeight.w700)),
              ],
            ),
          );
        },
      );
}

class _Explained extends StatelessWidget {
  const _Explained(this.setting);

  final _Setting setting;

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final paragraph in switch (setting) {
            _Setting.pin => const [
                'Asks for four digits when the app opens or comes back. Publishers do not mark '
                    'what is for adults, so the lock covers everything.',
                'If you forget the PIN, remove the app and install it again. That clears '
                    'everything it kept on this TV.',
              ],
            _Setting.remember => const [
                'Offers to carry on where you stopped a video or a recording. This is kept on this '
                    'TV only, encrypted, and is never sent anywhere.',
              ],
            _Setting.forget => const ['Removes every saved place from this TV, at once.'],
            _Setting.textSize => const [
                'Press OK to change it. You can also change it while reading.',
              ],
            _Setting.privacy => privacyText,
          })
            Padding(
              padding: const EdgeInsets.only(bottom: 2 * Space.unit),
              child: Text(paragraph,
                  style: setting == _Setting.privacy
                      ? Lettering.small.copyWith(color: Palette.chalk)
                      : Lettering.body),
            ),
          if (setting == _Setting.privacy)
            const Text('Haven for LG TV, version ${AppConfig.version}', style: Lettering.small),
        ],
      );
}
