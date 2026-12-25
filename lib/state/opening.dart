import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:haven_native/pdfium.dart' show PdfDocument;

import '../access/key_service.dart';
import '../content/content_service.dart';
import '../core/bytes.dart';
import '../core/errors.dart';
import '../domain/gate.dart';
import '../domain/media_item.dart';
import '../domain/media_kind.dart';
import 'membership.dart';
import 'settings.dart';
import 'wallet.dart';

/// Why a door stays shut when nothing has gone wrong.
enum ShutReason { signIn, notMember, notYetOpen, couldNotCheck, newerVersion, notForTv }

enum DoorTask { checking, finding, unlocking }

sealed class DoorState {
  const DoorState();
}

final class DoorWorking extends DoorState {
  const DoorWorking(this.task);
  final DoorTask task;
}

final class DoorShut extends DoorState {
  const DoorShut(this.reason);
  final ShutReason reason;
}

final class DoorFailed extends DoorState {
  const DoorFailed(this.error);
  final HavenException error;
}

/// Ready to ask the phone, once the person agrees.
final class DoorAskPhone extends DoorState {
  const DoorAskPhone();
}

final class DoorWaitingForPhone extends DoorState {
  const DoorWaitingForPhone();
}

/// Open, but it was left part-way last time.
final class DoorCarryOn extends DoorState {
  const DoorCarryOn(this.at);
  final Duration at;
}

/// Open. The viewer takes over [file] and closes it.
final class DoorOpen extends DoorState {
  const DoorOpen(this.file, this.startAt);
  final ContentFile file;
  final Duration startAt;
}

/// Works out whether an item can be opened, asks for what is missing, and opens it.
///
/// The order matters. Free checks come first and the phone last, so nobody signs for something that
/// was never going to open.
final class Opening extends ChangeNotifier {
  Opening({
    required this.item,
    required this.wallet,
    required this.membership,
    required this.keys,
    required this.content,
    required this.places,
  });

  final MediaItem item;
  final Wallet wallet;
  final Membership membership;
  final KeyService keys;
  final ContentService content;
  final SavedPlaces places;

  DoorState _state = const DoorWorking(DoorTask.checking);
  ContentFile? _file;
  Completer<void> _cancelled = Completer();
  int _attempt = 0;
  bool _gone = false;

  DoorState get state => _state;

  /// What this TV has a viewer for. PDF pages need a library that not every build includes.
  static bool canShow(MediaItem item) => switch (item.kind) {
        MediaKind.video || MediaKind.audio || MediaKind.image => true,
        MediaKind.document =>
          item.documentFormat != DocumentFormat.pdf || PdfDocument.isBundled,
        MediaKind.other => false,
      };

  /// Starts, or starts again after a failure or a sign-in.
  Future<void> begin() => _guarded((attempt) async {
        _releaseFile();
        final shut = await _refusal(attempt);
        if (_stale(attempt)) return;
        if (shut != null) {
          _show(DoorShut(shut));
          return;
        }
        _show(const DoorWorking(DoorTask.finding));
        final file = await content.prepare(item);
        if (_stale(attempt)) {
          file.close();
          return;
        }
        _file = file;
        if (!file.needsKey) {
          _opened();
        } else if (!wallet.isDevice && await keys.needsSignature(item.record!, wallet.address!)) {
          if (!_stale(attempt)) _show(const DoorAskPhone());
        } else {
          await _unlock(attempt);
        }
      });

  /// The person agreed: ask the phone.
  Future<void> askPhone() => _guarded(_unlock);

  /// Stops waiting for the phone and returns to the question.
  void stopWaiting() {
    if (_state is! DoorWaitingForPhone) return;
    _attempt++;
    if (!_cancelled.isCompleted) _cancelled.complete();
    _show(const DoorAskPhone());
  }

  void carryOn() {
    if (_state case DoorCarryOn(:final at)) _handOver(at);
  }

  void startAgain() => _handOver(Duration.zero);

  /// The reason [item] cannot be opened, or null when it is worth trying.
  Future<ShutReason?> _refusal(int attempt) async {
    if (!canShow(item)) return ShutReason.notForTv;
    if (!item.isSealed) return null;
    final record = item.record;
    if (record == null) return ShutReason.newerVersion;
    if (!wallet.isSignedIn) return ShutReason.signIn;

    _show(const DoorWorking(DoorTask.checking));
    // Asked afresh unless it is a clear yes: membership may have changed since the app opened.
    if (membership.accessOf(item) != Access.member) await membership.recheck(record.gate);
    if (_stale(attempt)) return null;
    switch (membership.accessOf(item)) {
      case Access.notMember:
        return ShutReason.notMember;
      case Access.unknown:
        return ShutReason.couldNotCheck;
      case Access.open || Access.member || Access.notYetOpen:
        break;
    }
    final growth = await keys.marketCap(record);
    if (growth != null && growth.actual < growth.required) {
      membership.markNotYetOpen(item);
      return ShutReason.notYetOpen;
    }
    return null;
  }

  Future<void> _unlock(int attempt) async {
    final file = _file;
    final record = item.record;
    final address = wallet.address;
    if (file == null || record == null || address == null) {
      _show(const DoorShut(ShutReason.signIn));
      return;
    }
    final cancelled = _cancelled = Completer();
    _show(const DoorWorking(DoorTask.unlocking));

    Future<String> sign(MembershipGate gate, Map<String, Object?> typedData) async {
      if (!wallet.isDevice && !_stale(attempt)) _show(const DoorWaitingForPhone());
      final signature = await wallet.sign(gate, typedData, cancelled: cancelled.future);
      if (!_stale(attempt)) _show(const DoorWorking(DoorTask.unlocking));
      return signature;
    }

    final key = await keys.contentKey(record,
        wallet: address, sign: sign, isCancelled: () => _stale(attempt));
    try {
      if (_stale(attempt)) return;
      await file.unlock(key);
    } finally {
      wipe(key);
    }
    if (!_stale(attempt)) _opened();
  }

  void _opened() {
    final place = switch (item.kind) {
      MediaKind.video || MediaKind.audio => places.of(item.id),
      _ => null,
    };
    place == null ? _handOver(Duration.zero) : _show(DoorCarryOn(place.at));
  }

  void _handOver(Duration startAt) {
    final file = _file;
    if (file == null) return;
    _file = null; // The viewer's to close from here.
    _show(DoorOpen(file, startAt));
  }

  Future<void> _guarded(Future<void> Function(int attempt) work) async {
    final attempt = ++_attempt;
    try {
      await work(attempt);
    } on HavenException catch (error) {
      if (_stale(attempt)) return;
      switch (error.code) {
        // The key service is the authority. Its answer replaces ours.
        case HavenErrorCode.notAMember:
          _show(const DoorShut(ShutReason.notMember));
        case HavenErrorCode.marketCapNotReached:
          membership.markNotYetOpen(item);
          _show(const DoorShut(ShutReason.notYetOpen));
        case HavenErrorCode.membershipUnknown:
          _show(const DoorShut(ShutReason.couldNotCheck));
        case HavenErrorCode.walletNotConnected:
          _show(const DoorShut(ShutReason.signIn));
        case HavenErrorCode.cancelled:
          break;
        default:
          _show(DoorFailed(error));
      }
    } on Object catch (error) {
      // Nothing may leave the screen saying "one moment" for ever.
      if (_stale(attempt)) return;
      _show(DoorFailed(HavenException(
          HavenErrorCode.badResponse, 'Unexpected ${error.runtimeType}', cause: error)));
    }
  }

  bool _stale(int attempt) => _gone || attempt != _attempt;

  void _show(DoorState state) {
    if (_gone) return;
    _state = state;
    notifyListeners();
  }

  void _releaseFile() {
    _file?.close();
    _file = null;
  }

  @override
  void dispose() {
    _gone = true;
    if (!_cancelled.isCompleted) _cancelled.complete();
    _releaseFile();
    super.dispose();
  }
}
