import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:haven_native/haven_native.dart';

import '../access/key_service.dart';
import '../app/config.dart';
import '../core/bytes.dart';
import '../core/errors.dart';
import '../domain/gate.dart';
import '../storage/sealed_store.dart';
import '../wallet/wallet_connect.dart';
import '../wallet/wallet_session.dart';
import '../wallet/wc_relay.dart';

/// Who is signed in on this TV.
interface class Wallet extends ChangeNotifier {
  Wallet({required this.store, required this.keys});

  final DocumentStore store;
  final KeyService keys;

  static const _sessionDocument = 'session';
  static const _relayDocument = 'relay';
  static const _deviceDocument = 'device_wallet';
  static const deviceWalletName = 'This TV';

  WalletConnect? _connect;
  WalletSession? _session;
  String? _deviceAddress;
  bool _deviceActive = false;
  bool _deviceBackedUp = false;

  /// Set when the phone ended the connection, so the sign-in screen can say so.
  bool endedByPhone = false;

  WalletSession? get session => _session;
  bool get isDevice => _deviceActive && _deviceAddress != null;
  bool get hasDeviceWallet => _deviceAddress != null;
  bool get isDeviceBackedUp => _deviceBackedUp;
  String? get address => isDevice ? _deviceAddress : _session?.address;
  String? get walletName => isDevice ? deviceWalletName : _session?.walletName;
  bool get isSignedIn => isDevice || _session != null;

  /// Picks up the session from the last run. Works offline: the relay reconnects by itself.
  Future<void> restore() async {
    final device = await _readDevice();
    if (device != null) {
      try {
        _deviceAddress = HavenNative.instance.deviceWalletAddress(device.entropy);
        _deviceBackedUp = device.backedUp;
        if (device.active) {
          _deviceActive = true;
          notifyListeners();
          return;
        }
      } on NativeFailure {
        // Damaged entropy; ignore and fall through to phone session if any.
      } finally {
        wipe(device.entropy);
      }
    }

    if (!AppConfig.canSignIn) return;
    final saved = WalletSession.fromJson(await store.read(_sessionDocument));
    if (saved == null) return;
    if (saved.isExpired) {
      await _clear(saved);
      return;
    }
    _session = saved;
    notifyListeners();
    final connect = await _open();
    unawaited(connect.resume(saved).catchError((Object _) {}));
  }

  /// Starts signing in with a phone. The caller shows the code and hands the session to [accept].
  Future<PairingOffer> offer() async {
    if (!AppConfig.canSignIn) {
      throw const HavenException(HavenErrorCode.walletNotConnected,
          'This build has no WalletConnect project id');
    }
    return (await _open()).offerPairing();
  }

  Future<void> accept(WalletSession session) async {
    final previous = _session;
    if (previous != null && previous.topic != session.topic) await _end(previous);
    if (_deviceActive) {
      _deviceActive = false;
      await _setDeviceActive(false);
    }
    endedByPhone = false;
    _session = session;
    notifyListeners();
    await _save(session);
  }

  /// Creates this TV's own wallet if absent, or signs back into the existing one.
  /// Returns `created: true` on first creation so the screen can show the 12 recovery words once.
  Future<({String address, bool created})> useDevice() async {
    final previous = _session;
    if (previous != null) {
      _session = null;
      await _end(previous);
    }
    endedByPhone = false;

    final existing = await _readDevice();
    if (existing != null) {
      try {
        final address = HavenNative.instance.deviceWalletAddress(existing.entropy);
        _deviceAddress = address;
        _deviceActive = true;
        _deviceBackedUp = existing.backedUp;
        await _writeDevice(existing.entropy, active: true, backedUp: existing.backedUp);
        notifyListeners();
        return (address: address, created: false);
      } finally {
        wipe(existing.entropy);
      }
    }

    final created = HavenNative.instance.deviceWalletCreate();
    try {
      await _writeDevice(created.entropy, active: true, backedUp: false);
      _deviceAddress = created.address;
      _deviceActive = true;
      _deviceBackedUp = false;
      notifyListeners();
      return (address: created.address, created: true);
    } finally {
      wipe(created.entropy);
    }
  }

  /// The 12 BIP-39 recovery words for this TV's wallet.
  Future<List<String>> deviceRecoveryWords() async {
    final device = await _readDevice();
    if (device == null) {
      throw const HavenException(
          HavenErrorCode.walletNotConnected, 'No TV wallet exists on this device');
    }
    try {
      return HavenNative.instance.deviceWalletWords(device.entropy);
    } on NativeFailure catch (error) {
      throw HavenException(HavenErrorCode.badResponse, 'Could not read recovery words',
          cause: error);
    } finally {
      wipe(device.entropy);
    }
  }

  /// Records that the 12 recovery words were shown and acknowledged.
  Future<void> markDeviceBackedUp() async {
    final device = await _readDevice();
    if (device == null) return;
    try {
      _deviceBackedUp = true;
      notifyListeners();
      await _quietly(() => _writeDevice(device.entropy, active: _deviceActive, backedUp: true));
    } finally {
      wipe(device.entropy);
    }
  }

  /// Ends a session that was approved but never used.
  Future<void> discard(WalletSession session) async => _connect?.disconnect(session);

  /// Ends the active session and removes every content key it unlocked.
  ///
  /// For the TV's own wallet, its entropy stays sealed on the TV so choosing "Use this TV" again
  /// returns to the same address (and any tokens sent to it); [removeDeviceWallet] deletes it.
  Future<void> signOut() async {
    if (isDevice) {
      final address = _deviceAddress!;
      _deviceActive = false;
      notifyListeners();
      await _setDeviceActive(false);
      await _quietly(() => keys.forget(address));
      return;
    }
    final session = _session;
    if (session == null) return;
    _session = null;
    notifyListeners();
    await _end(session);
  }

  /// Permanently deletes this TV's own wallet key and unlocked grants from storage.
  Future<void> removeDeviceWallet() async {
    final address = _deviceAddress;
    _deviceAddress = null;
    _deviceActive = false;
    _deviceBackedUp = false;
    notifyListeners();
    await _quietly(() => store.delete(_deviceDocument));
    if (address != null) await _quietly(() => keys.forget(address));
  }

  Future<String> sign(MembershipGate gate, Map<String, Object?> typedData,
      {Future<void>? cancelled}) async {
    if (isDevice) {
      final device = await _readDevice();
      if (device == null) {
        throw const HavenException(HavenErrorCode.walletNotConnected, 'Nobody is signed in');
      }
      try {
        final sig = HavenNative.instance.deviceWalletSignTypedData(
          entropy: device.entropy,
          chainId: gate.chain.id,
          typedDataJson: jsonEncode(typedData),
        );
        return '0x${toHex(sig)}';
      } on NativeFailure catch (error) {
        throw HavenException(HavenErrorCode.keyRejected, 'This TV refused to sign the request',
            cause: error);
      } finally {
        wipe(device.entropy);
      }
    }

    final session = _session;
    final connect = _connect;
    if (session == null || connect == null) {
      throw const HavenException(HavenErrorCode.walletNotConnected, 'Nobody is signed in');
    }
    if (!session.supports(gate.chain)) {
      throw HavenException(HavenErrorCode.walletLacksNetwork, gate.chain.label);
    }
    final reply = await connect.request(
      session,
      gate.chain,
      'eth_signTypedData_v4',
      [session.address, jsonEncode(typedData)],
      cancelled: cancelled,
    );
    if (reply is String) return reply;
    throw const HavenException(HavenErrorCode.badResponse, 'The wallet sent no signature');
  }

  Future<({Uint8List entropy, bool active, bool backedUp})?> _readDevice() async {
    if (await store.read(_deviceDocument)
        case {'entropy': final String hex, 'active': final bool active, 'backedUp': final Object? backed}) {
      final entropy = tryFromHex(hex);
      if (entropy != null && entropy.length == 16) {
        return (entropy: entropy, active: active, backedUp: backed == true);
      }
    }
    return null;
  }

  Future<void> _writeDevice(Uint8List entropy, {required bool active, required bool backedUp}) =>
      store.write(_deviceDocument, {
        'entropy': toHex(entropy),
        'active': active,
        'backedUp': backedUp,
      });

  Future<void> _setDeviceActive(bool active) async {
    final device = await _readDevice();
    if (device == null) return;
    try {
      await _quietly(
          () => _writeDevice(device.entropy, active: active, backedUp: device.backedUp));
    } finally {
      wipe(device.entropy);
    }
  }

  Future<WalletConnect> _open() async {
    final open = _connect;
    if (open != null) return open;
    final relay = WcRelay(projectId: AppConfig.walletProjectId, seed: await _relaySeed());
    // Another caller may have finished while the seed was being read.
    return _connect ??= WalletConnect(relay)..events.listen(_onEvent);
  }

  /// Identifies this TV to the relay. It is not a wallet key and can open nothing.
  Future<Uint8List> _relaySeed() async {
    if (await store.read(_relayDocument) case final String saved) {
      final seed = tryFromHex(saved);
      if (seed != null && seed.length == 32) return seed;
    }
    final seed = randomBytes(32);
    await _quietly(() => store.write(_relayDocument, toHex(seed)));
    return seed;
  }

  void _onEvent((WalletEvent, WalletSession) event) {
    final (kind, session) = event;
    if (session.topic != _session?.topic) return;
    switch (kind) {
      case WalletEvent.updated:
        final before = _session!.address.toLowerCase();
        _session = session;
        notifyListeners();
        unawaited(_save(session));
        if (session.address.toLowerCase() != before) {
          unawaited(_quietly(() => keys.forget(before)));
        }
      case WalletEvent.ended:
        endedByPhone = true;
        _session = null;
        notifyListeners();
        unawaited(_clear(session));
    }
  }

  Future<void> _end(WalletSession session) async {
    await _clear(session);
    await _connect?.disconnect(session);
  }

  Future<void> _clear(WalletSession session) async {
    await _quietly(() => store.delete(_sessionDocument));
    await _quietly(() => keys.forget(session.address));
  }

  Future<void> _save(WalletSession session) =>
      _quietly(() => store.write(_sessionDocument, session.toJson()));

  /// Storage trouble must not undo a sign-in or block a sign-out.
  static Future<void> _quietly(Future<void> Function() work) async {
    try {
      await work();
    } on HavenException {
      // Signed in until the app closes instead.
    }
  }
}
