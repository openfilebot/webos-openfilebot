import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:haven_native/haven_native.dart';

import '../access/evm.dart';
import '../access/key_service.dart';
import '../arkiv/arkiv_client.dart';
import '../content/content_service.dart';
import '../content/storage_hosts.dart';
import '../core/errors.dart';
import '../core/http.dart';
import '../domain/media_item.dart';
import '../ic/ic_agent.dart';
import '../state/library.dart';
import '../state/membership.dart';
import '../state/opening.dart';
import '../state/seen_pictures.dart';
import '../state/settings.dart';
import '../state/wallet.dart';
import '../storage/app_paths.dart';
import '../storage/sealed_store.dart';
import 'config.dart';

/// Everything the screens use, made once when the app starts.
final class Services {
  Services({
    required this.settings,
    required this.places,
    required this.wallet,
    required this.library,
    required this.membership,
    required this.keys,
    required this.content,
    required this.evm,
  }) {
    wallet.addListener(_walletChanged);
  }

  final Settings settings;
  final SavedPlaces places;
  final Wallet wallet;
  final Library library;
  final Membership membership;
  final KeyService keys;
  final ContentService content;
  final Evm evm;
  final pictures = SeenPictures();

  String? _checkedFor;

  /// Reads what this TV has stored. Throws when storage or the native library is unusable.
  static Future<Services> start() async {
    if (!HavenNative.isAvailable) {
      throw const HavenException(
          HavenErrorCode.nativeLibraryMissing, 'libhaven_native.so is missing from this build');
    }
    final store = await SealedStore.open(await AppPaths.root());
    final http = Http();
    final evm = Evm(http);
    final keys = KeyService(
      agent: IcAgent(http: http, host: AppConfig.icHost, canisterId: AppConfig.canisterId),
      store: store,
    );
    final settings = Settings(store);
    final services = Services(
      settings: settings,
      places: SavedPlaces(store, settings),
      wallet: Wallet(store: store, keys: keys),
      library: Library(ArkivClient(
          http: http, endpoint: AppConfig.arkivEndpoint, apiKey: AppConfig.arkivApiKey)),
      membership: Membership(evm),
      keys: keys,
      content: ContentService(StorageHosts(evm)),
      evm: evm,
    );
    await settings.load();
    await services.places.load();
    await services.wallet.restore();
    return services;
  }

  /// Loads the index, then finds out what this wallet can open. Called when the app starts and when
  /// someone asks for it.
  Future<void> refresh({bool fresh = false}) async {
    await library.load(fresh: fresh);
    if (library.error != null) return;
    unawaited(membership.learnNames(library.gates));
    await _check();
  }

  void _walletChanged() {
    final address = wallet.address?.toLowerCase();
    if (address == _checkedFor) return;
    pictures.forgetAll();
    unawaited(_check());
  }

  Future<void> _check() {
    _checkedFor = wallet.address?.toLowerCase();
    return membership.check(wallet.address, library.gates);
  }

  Opening opening(MediaItem item) => Opening(
        item: item,
        wallet: wallet,
        membership: membership,
        keys: keys,
        content: content,
        places: places,
      );
}

/// Gives screens the [Services].
class ServicesScope extends InheritedWidget {
  const ServicesScope({super.key, required this.services, required super.child});

  /// Null while the app is starting. No screen that needs them is shown before then.
  final Services? services;

  static Services of(BuildContext context) =>
      context.getInheritedWidgetOfExactType<ServicesScope>()!.services!;

  @override
  bool updateShouldNotify(ServicesScope oldWidget) => services != oldWidget.services;
}
