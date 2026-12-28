import 'package:flutter/foundation.dart';

import '../arkiv/arkiv_client.dart';
import '../arkiv/catalogue.dart';
import '../core/errors.dart';
import '../domain/arrange.dart';
import '../domain/gate.dart';
import '../domain/media_item.dart';
import '../domain/media_kind.dart';
import 'deposit.dart';

/// Everything the index lists, sorted into rooms. Loaded when the app opens and when someone asks,
/// never on a timer: how often a TV asks would say when somebody is watching.
final class Library extends ChangeNotifier {
  Library(this._client);

  final ArkivClient _client;

  List<MediaItem> _items = const [];
  Map<MediaKind, List<MediaItem>> _rooms = const {};
  final _lastChosen = <MediaKind, String>{};

  /// What was opened last. A viewer can move on to the next picture or part, and the room behind it
  /// follows.
  final lastOpened = ValueNotifier<MediaItem?>(null);
  bool _loading = false;
  bool _loaded = false;
  HavenException? _error;

  List<MediaItem> get items => _items;
  bool get isLoading => _loading;

  /// False until the index has answered once, so an empty room is not mistaken for an empty library.
  bool get hasLoaded => _loaded;

  /// Why the last attempt failed. Earlier results stay on screen.
  HavenException? get error => _error;

  List<MediaItem> room(MediaKind kind) => _rooms[kind] ?? const [];

  /// Every distinct community the library mentions.
  List<MembershipGate> get gates => {
        for (final item in _items)
          ?(item.record?.gate ?? item.gate)?.key: ?(item.record?.gate ?? item.gate),
      }.values.toList();

  /// Every community a sealed item answers to, with how many items holding its token opens.
  /// Biggest first; a community is its token and network, however many periods it has run.
  List<Community> get communities => communitiesOf(_items);

  Future<void> load({bool fresh = false}) async {
    if (_loading) return;
    _loading = true;
    _error = null;
    notifyListeners();
    try {
      final items = await loadCatalogue(_client, fresh: fresh);
      _items = items;
      _rooms = {for (final kind in MediaKind.values) kind: arrange(items, kind)};
      _loaded = true;
    } on HavenException catch (error) {
      _error = error;
    } on Object catch (error) {
      _error = HavenException(HavenErrorCode.badResponse, 'Could not read the index',
          cause: error);
    } finally {
      _loading = false;
      notifyListeners();
    }
  }

  /// Each room opens where it was left (until the app closes).
  void remember(MediaItem item) {
    _lastChosen[item.kind] = item.id;
    lastOpened.value = item;
  }

  String? lastChosen(MediaKind kind) => _lastChosen[kind];

  /// The next part of a premiere, if the index lists it.
  MediaItem? nextPart(MediaItem item) {
    final drip = item.drip;
    if (drip == null) return null;
    for (final other in _items) {
      if (other.drip?.seriesId == drip.seriesId && other.drip?.index == drip.index + 1) {
        return other;
      }
    }
    return null;
  }
}
