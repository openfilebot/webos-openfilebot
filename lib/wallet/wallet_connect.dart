import 'dart:async';
import 'dart:typed_data';

import 'package:haven_native/haven_native.dart';

import '../app/config.dart';
import '../core/bytes.dart';
import '../core/errors.dart';
import '../domain/chain.dart';
import 'wallet_session.dart';
import 'wc_codec.dart';
import 'wc_relay.dart';

/// A code to show as a QR, and the session that follows if someone approves it.
final class PairingOffer {
  const PairingOffer({
    required this.uri,
    required this.expiresAt,
    required this.phoneConnected,
    required this.session,
    required this.cancel,
  });

  final String uri;
  final DateTime expiresAt;

  /// Completes when the wallet has accepted and the session is being set up.
  final Future<void> phoneConnected;
  final Future<WalletSession> session;
  final void Function() cancel;
}

enum WalletEvent { updated, ended }

/// The app side of WalletConnect v2: pair, sign, disconnect.
///
/// Written from knowledge of the public protocol; the source folder contains no copy of the
/// specification. It needs checking against a real wallet before release.
final class WalletConnect {
  WalletConnect(this._relay) {
    _incoming = _relay.messages.listen(_onMessage);
  }

  final WcRelay _relay;
  late final StreamSubscription<RelayMessage> _incoming;

  final _events = StreamController<(WalletEvent, WalletSession)>.broadcast();
  final _keys = <String, Uint8List>{};
  final _replies = <int, Completer<Object?>>{};
  final _settling = <String, Completer<Map<String, Object?>>>{};
  final _sessions = <String, WalletSession>{};

  static const _pairingLife = Duration(minutes: 5);
  static const _day = Duration(days: 1);
  static const _methods = [
    'eth_sendTransaction',
    'personal_sign',
    'eth_sign',
    'eth_signTypedData',
    'eth_signTypedData_v4',
  ];

  Stream<(WalletEvent, WalletSession)> get events => _events.stream;

  Future<PairingOffer> offerPairing() async {
    final native = HavenNative.instance;
    final pairingKey = randomBytes(32);
    final pairingTopic = WcCodec.topicOf(pairingKey);
    final secret = randomBytes(32);
    final expiresAt = DateTime.now().add(_pairingLife);

    _keys[pairingTopic] = pairingKey;
    await _relay.subscribe(pairingTopic);

    final id = _relay.nextId();
    final approval = Completer<Object?>();
    _replies[id] = approval;
    await _send(
      pairingTopic,
      {
        'id': id,
        'jsonrpc': '2.0',
        'method': 'wc_sessionPropose',
        'params': {
          'requiredNamespaces': <String, Object?>{},
          'optionalNamespaces': {
            'eip155': {
              'chains': [for (final chain in HavenChain.values) chain.caip2],
              'methods': _methods,
              'events': ['chainChanged', 'accountsChanged'],
            },
          },
          'relays': [
            {'protocol': 'irn'},
          ],
          'pairingTopic': pairingTopic,
          'expiryTimestamp': expiresAt.millisecondsSinceEpoch ~/ 1000,
          'proposer': {
            'publicKey': toHex(native.x25519Public(secret)),
            'metadata': {
              'name': 'Haven for LG TV',
              'description': 'Sign in to your library on this TV.',
              'url': AppConfig.walletAppUrl,
              'icons': <String>[],
            },
          },
        },
      },
      tag: 1100,
      ttl: _pairingLife,
    );

    final connected = Completer<void>();
    final session = _finishPairing(approval.future, secret, connected)
        .timeout(expiresAt.difference(DateTime.now()),
            onTimeout: () => throw const HavenException(
                HavenErrorCode.signingTimedOut, 'The sign-in code expired'))
        .whenComplete(() {
      _replies.remove(id);
      _forget(pairingTopic);
      wipe(secret);
    });
    // Whoever shows the code listens to `session`; these keep an unwatched failure from
    // surfacing as an unhandled error.
    connected.future.ignore();
    session.ignore();

    return PairingOffer(
      uri: WcCodec.pairingUri(pairingKey, expiresAt),
      expiresAt: expiresAt,
      phoneConnected: connected.future,
      session: session,
      cancel: () {
        if (!approval.isCompleted) {
          approval.completeError(
              const HavenException(HavenErrorCode.cancelled, 'Sign-in was cancelled'));
        }
      },
    );
  }

  Future<WalletSession> _finishPairing(
      Future<Object?> approval, Uint8List secret, Completer<void> connected) async {
    final answer = await approval;
    final peer = switch (answer) {
      {'responderPublicKey': final String key} => tryFromHex(key),
      _ => null,
    };
    if (peer == null || peer.length != 32) {
      throw const HavenException(HavenErrorCode.badResponse, 'The wallet sent no public key');
    }
    final symKey = WcCodec.sessionKey(secret, peer);
    final topic = WcCodec.topicOf(symKey);
    final settled = Completer<Map<String, Object?>>();
    _settling[topic] = settled;
    _keys[topic] = symKey;
    try {
      await _relay.subscribe(topic);
      connected.complete();
      final params = await settled.future;
      final session = _sessionFrom(params, topic, symKey, toHex(peer));
      _sessions[topic] = session;
      return session;
    } on Object {
      _forget(topic);
      rethrow;
    } finally {
      _settling.remove(topic);
    }
  }

  static WalletSession _sessionFrom(
      Map<String, Object?> params, String topic, Uint8List symKey, String peerKey) {
    final controller = params['controller'];
    if (controller is! Map || controller['publicKey'] != peerKey) {
      throw const HavenException(HavenErrorCode.badResponse, 'The wallet changed during sign-in');
    }
    final namespace = _namespace(params);
    final expiry = params['expiry'];
    if (namespace == null || expiry is! int) {
      throw const HavenException(HavenErrorCode.badResponse, 'The wallet shared no account');
    }
    final name = switch (controller['metadata']) {
      {'name': final String name} when name.trim().isNotEmpty => name.trim(),
      _ => 'Wallet',
    };
    return WalletSession(
      topic: topic,
      symKey: symKey,
      accounts: namespace.accounts,
      methods: namespace.methods,
      expiresAt: DateTime.fromMillisecondsSinceEpoch(expiry * 1000),
      walletName: name.length > 40 ? name.substring(0, 40) : name,
    );
  }

  static ({List<String> accounts, List<String> methods})? _namespace(Map<String, Object?> params) {
    final accounts = <Object?>[];
    final methods = <String>{};
    if (params['namespaces'] case final Map<String, Object?> namespaces) {
      // Wallets may use `eip155` or one entry per chain, such as `eip155:1`.
      namespaces.forEach((key, value) {
        if (key.split(':').first != 'eip155' || value is! Map) return;
        if (value['accounts'] case final List<Object?> list) accounts.addAll(list);
        if (value['methods'] case final List<Object?> list) methods.addAll(list.whereType());
      });
    }
    final valid = WalletSession.validAccounts(accounts);
    return valid.isEmpty ? null : (accounts: valid, methods: methods.toList());
  }

  /// Listens again to a session saved by an earlier run.
  Future<void> resume(WalletSession session) async {
    _keys[session.topic] = session.symKey;
    _sessions[session.topic] = session;
    await _relay.subscribe(session.topic);
  }

  /// Asks the phone to do something and waits for the person holding it.
  Future<Object?> request(
    WalletSession session,
    HavenChain chain,
    String method,
    List<Object?> params, {
    Duration timeout = const Duration(minutes: 2),
    Future<void>? cancelled,
  }) async {
    if (session.isExpired || !_sessions.containsKey(session.topic)) {
      throw const HavenException(HavenErrorCode.walletNotConnected, 'The wallet session ended');
    }
    final id = _relay.nextId();
    final reply = Completer<Object?>();
    _replies[id] = reply;
    unawaited(cancelled?.then((_) {
      if (!reply.isCompleted) {
        reply.completeError(const HavenException(HavenErrorCode.cancelled, 'Cancelled on the TV'));
      }
    }));
    try {
      // WalletConnect rejects lifetimes under five minutes, so the TV may give up first.
      const life = Duration(minutes: 5);
      await _send(
        session.topic,
        {
          'id': id,
          'jsonrpc': '2.0',
          'method': 'wc_sessionRequest',
          'params': {
            'chainId': chain.caip2,
            'request': {
              'method': method,
              'params': params,
              'expiryTimestamp': DateTime.now().add(life).millisecondsSinceEpoch ~/ 1000,
            },
          },
        },
        tag: 1108,
        ttl: life,
        prompt: true,
      );
      return await reply.future.timeout(timeout,
          onTimeout: () => throw const HavenException(
              HavenErrorCode.signingTimedOut, 'The phone did not answer in time'));
    } finally {
      _replies.remove(id);
      reply.future.ignore();
    }
  }

  Future<void> disconnect(WalletSession session) async {
    if (_sessions.remove(session.topic) == null) return;
    try {
      await _send(
        session.topic,
        {
          'id': _relay.nextId(),
          'jsonrpc': '2.0',
          'method': 'wc_sessionDelete',
          'params': {'code': 6000, 'message': 'User disconnected.'},
        },
        tag: 1112,
        ttl: _day,
      );
    } on HavenException {
      // Signing out must work offline too; the session then simply expires on the phone.
    } finally {
      _forget(session.topic);
    }
  }

  void _forget(String topic) {
    _keys.remove(topic);
    unawaited(_relay.unsubscribe(topic).catchError((Object _) {}));
  }

  Future<void> _send(String topic, Map<String, Object?> message,
      {required int tag, required Duration ttl, bool prompt = false}) {
    final key = _keys[topic];
    if (key == null) {
      throw const HavenException(HavenErrorCode.walletNotConnected, 'No key for this session');
    }
    return _relay.publish(topic, WcCodec.seal(key, message), tag: tag, ttl: ttl, prompt: prompt);
  }

  void _acknowledge(String topic, Object? id, {required int tag, Duration ttl = _day}) {
    if (id is! int) return;
    unawaited(_send(topic, {'id': id, 'jsonrpc': '2.0', 'result': true}, tag: tag, ttl: ttl)
        .catchError((Object _) {}));
  }

  void _onMessage(RelayMessage incoming) {
    final topic = incoming.topic;
    final key = _keys[topic];
    if (key == null) return;
    final Map<String, Object?> message;
    try {
      message = WcCodec.open(key, incoming.message);
    } on Exception {
      return; // Not from our wallet, or damaged.
    }

    final id = message['id'];
    final method = message['method'];
    if (method == null) {
      _onReply(id, message);
      return;
    }
    final params = message['params'];
    final body = params is Map<String, Object?> ? params : const <String, Object?>{};
    final session = _sessions[topic];

    switch (method) {
      case 'wc_sessionSettle':
        final waiting = _settling[topic];
        if (waiting == null || waiting.isCompleted) return;
        _acknowledge(topic, id, tag: 1103, ttl: const Duration(minutes: 5));
        waiting.complete(body);
      case 'wc_sessionUpdate' when session != null:
        final namespace = _namespace(body);
        if (namespace == null) return;
        _acknowledge(topic, id, tag: 1105);
        _update(session.copyWith(accounts: namespace.accounts, methods: namespace.methods));
      case 'wc_sessionExtend' when session != null:
        _acknowledge(topic, id, tag: 1107);
        final expiry = body['expiry'];
        _update(session.copyWith(
          expiresAt: expiry is int
              ? DateTime.fromMillisecondsSinceEpoch(expiry * 1000)
              : DateTime.now().add(const Duration(days: 7)),
        ));
      case 'wc_sessionEvent':
        // Account changes also arrive as wc_sessionUpdate, which carries the full list.
        _acknowledge(topic, id, tag: 1111, ttl: const Duration(minutes: 5));
      case 'wc_sessionPing':
        _acknowledge(topic, id, tag: 1115, ttl: const Duration(seconds: 30));
      case 'wc_sessionDelete' when session != null:
        _acknowledge(topic, id, tag: 1113);
        _sessions.remove(topic);
        _forget(topic);
        _events.add((WalletEvent.ended, session));
    }
  }

  void _update(WalletSession session) {
    _sessions[session.topic] = session;
    _events.add((WalletEvent.updated, session));
  }

  void _onReply(Object? id, Map<String, Object?> message) {
    final waiting = _replies[id];
    if (waiting == null || waiting.isCompleted) return;
    if (message['error'] case final Map<String, Object?> error) {
      // 4001 is EIP-1193 "user rejected"; 5000-5999 are WalletConnect rejections.
      final code = error['code'];
      final rejected = code is int && (code == 4001 || (code >= 5000 && code < 6000));
      waiting.completeError(HavenException(
        rejected ? HavenErrorCode.signingRejected : HavenErrorCode.badResponse,
        rejected ? 'Declined on the phone' : 'The wallet reported an error ($code)',
      ));
    } else {
      waiting.complete(message['result']);
    }
  }

  Future<void> close() async {
    await _incoming.cancel();
    await _relay.close();
    await _events.close();
  }
}
