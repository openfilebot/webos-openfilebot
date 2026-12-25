import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../core/errors.dart';
import 'wc_codec.dart';

typedef RelayMessage = ({String topic, String message});

/// The WalletConnect relay: a mailbox by topic. It sees only encrypted envelopes.
final class WcRelay {
  WcRelay({required this.projectId, required this.seed});

  final String projectId;
  final Uint8List seed;

  static final _url = Uri.parse('wss://relay.walletconnect.com');

  final _messages = StreamController<RelayMessage>.broadcast();
  final _online = StreamController<bool>.broadcast();
  final _topics = <String>{};
  final _subscriptionIds = <String, String>{};
  final _pending = <int, Completer<Object?>>{};
  final _random = Random();

  WebSocket? _socket;
  Future<void>? _connecting;
  Timer? _retry;
  int _failures = 0;
  int _lastId = 0;
  bool _closed = false;

  Stream<RelayMessage> get messages => _messages.stream;
  Stream<bool> get online => _online.stream;

  Future<void> connect() {
    if (_closed) throw StateError('Relay is closed');
    if (_socket != null) return Future.value();
    return _connecting ??= _open().whenComplete(() => _connecting = null);
  }

  Future<void> _open() async {
    _retry?.cancel();
    final url = _url.replace(path: '/', queryParameters: {
      'auth': WcCodec.relayAuth(seed, _url, DateTime.now()),
      'projectId': projectId,
      'ua': 'wc-2/haven-lgtv-1.0/linux',
    });
    final WebSocket socket;
    try {
      socket = await WebSocket.connect(url.toString()).timeout(const Duration(seconds: 15));
    } on Exception catch (error) {
      // The URL carries the project id and a signed proof, so the original text is not repeated.
      _scheduleRetry();
      throw HavenException(HavenErrorCode.network, 'Could not reach the wallet relay',
          cause: error.runtimeType);
    }
    if (_closed) {
      unawaited(socket.close());
      return;
    }
    socket.pingInterval = const Duration(seconds: 25);
    _socket = socket;
    _failures = 0;
    socket.listen(_onData, onDone: _onClosed, onError: (Object _) => _onClosed());
    _online.add(true);
    for (final topic in _topics.toList()) {
      unawaited(_subscribeNow(topic).catchError((Object _) {}));
    }
  }

  void _onClosed() {
    if (_socket == null) return;
    _socket = null;
    _subscriptionIds.clear();
    final waiting = _pending.values.toList();
    _pending.clear();
    for (final completer in waiting) {
      completer.completeError(
          const HavenException(HavenErrorCode.network, 'The wallet relay disconnected'));
    }
    if (_closed) return;
    _online.add(false);
    _scheduleRetry();
  }

  /// Reconnects only while something is being listened for.
  void _scheduleRetry() {
    if (_closed || _topics.isEmpty) return;
    _retry?.cancel();
    final seconds = min(60, 1 << min(_failures++, 6));
    _retry = Timer(Duration(seconds: seconds), () {
      unawaited(connect().catchError((Object _) {}));
    });
  }

  Future<void> subscribe(String topic) async {
    _topics.add(topic);
    if (_socket == null) {
      // Opening subscribes to every known topic, this one included.
      await connect();
      return;
    }
    await _subscribeNow(topic);
  }

  Future<void> _subscribeNow(String topic) async {
    final id = await _call('irn_subscribe', {'topic': topic});
    if (id is String) _subscriptionIds[topic] = id;
  }

  Future<void> unsubscribe(String topic) async {
    _topics.remove(topic);
    final id = _subscriptionIds.remove(topic);
    if (id == null || _socket == null) return;
    await _call('irn_unsubscribe', {'topic': topic, 'id': id});
  }

  Future<void> publish(
    String topic,
    String message, {
    required int tag,
    required Duration ttl,
    bool prompt = false,
  }) async {
    await connect();
    await _call('irn_publish', {
      'topic': topic,
      'message': message,
      'ttl': ttl.inSeconds,
      'tag': tag,
      'prompt': prompt,
    });
  }

  Future<Object?> _call(String method, Map<String, Object?> params) {
    final socket = _socket;
    if (socket == null) {
      throw const HavenException(HavenErrorCode.network, 'The wallet relay is offline');
    }
    final id = nextId();
    final completer = Completer<Object?>();
    _pending[id] = completer;
    socket.add(jsonEncode({'id': id, 'jsonrpc': '2.0', 'method': method, 'params': params}));
    return completer.future.timeout(const Duration(seconds: 20), onTimeout: () {
      _pending.remove(id);
      throw const HavenException(HavenErrorCode.network, 'The wallet relay did not answer');
    });
  }

  void _onData(Object? data) {
    if (data is! String) return;
    final Object? decoded;
    try {
      decoded = jsonDecode(data);
    } on FormatException {
      return;
    }
    if (decoded is! Map<String, Object?>) return;
    final id = decoded['id'];

    if (decoded['method'] == 'irn_subscription') {
      _socket?.add(jsonEncode({'id': id, 'jsonrpc': '2.0', 'result': true}));
      if (decoded['params'] case {'data': {'topic': final String topic, 'message': final String message}}) {
        _messages.add((topic: topic, message: message));
      }
      return;
    }

    final completer = id is int ? _pending.remove(id) : null;
    if (completer == null) return;
    if (decoded['error'] case final Map<String, Object?> error) {
      completer.completeError(HavenException(
          HavenErrorCode.badResponse, 'Wallet relay refused: ${error['message'] ?? 'no reason'}'));
    } else {
      completer.complete(decoded['result']);
    }
  }

  /// Unique, increasing, and small enough for a JavaScript peer to read exactly.
  int nextId() {
    final candidate = DateTime.now().millisecondsSinceEpoch * 1000 + _random.nextInt(1000);
    return _lastId = max(candidate, _lastId + 1);
  }

  Future<void> close() async {
    _closed = true;
    _retry?.cancel();
    _topics.clear();
    final socket = _socket;
    _onClosed();
    await socket?.close();
    await _messages.close();
    await _online.close();
  }
}
