import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;

import '../core/bytes.dart';
import '../core/cbor.dart';
import '../core/errors.dart';
import '../core/http.dart';
import 'principal.dart';

/// Anonymous update calls to one Internet Computer canister.
///
/// The reply's certificate is parsed but its BLS signature is not checked. For key requests that is
/// safe: the returned key is itself verified against the derivation input when it is opened, so a
/// forged reply fails to open and reveals nothing. Do not reuse this for replies that are trusted
/// as they stand.
final class IcAgent {
  IcAgent({required this.http, required String host, required String canisterId})
      : _host = Uri.parse(host),
        _canisterText = canisterId,
        _canister = principalBytes(canisterId);

  final Http http;
  final Uri _host;
  final String _canisterText;
  final Uint8List _canister;

  static final _anonymous = Uint8List.fromList(const [4]);
  static const _life = Duration(minutes: 5);

  /// Key requests check a balance on another chain first, so ten seconds or more is normal.
  Future<Uint8List> call(String method, Uint8List arg, {bool Function()? isCancelled}) async {
    final expiry = DateTime.now().add(_life).microsecondsSinceEpoch * 1000;
    final content = <String, Object?>{
      'request_type': 'call',
      'canister_id': _canister,
      'method_name': method,
      'arg': arg,
      'sender': _anonymous,
      'ingress_expiry': expiry,
      'nonce': randomBytes(16),
    };
    final requestId = requestIdOf(content);

    final first = await _post('v3', 'call', content);
    if (first != null) {
      final reply = _replyFrom(first, requestId);
      if (reply != null) return reply;
    }

    final deadline = DateTime.now().add(_life);
    var wait = const Duration(seconds: 1);
    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(wait);
      if (isCancelled?.call() ?? false) {
        throw const HavenException(HavenErrorCode.cancelled, 'Cancelled on the TV');
      }
      final state = await _post('v2', 'read_state', {
        'request_type': 'read_state',
        'sender': _anonymous,
        'ingress_expiry': DateTime.now().add(_life).microsecondsSinceEpoch * 1000,
        'paths': [
          [utf8Bytes('request_status'), requestId],
        ],
      });
      final reply = state == null ? null : _replyFrom(state, requestId);
      if (reply != null) return reply;
      wait = wait * 2 > const Duration(seconds: 30) ? const Duration(seconds: 30) : wait * 2;
    }
    throw const HavenException(HavenErrorCode.keyServiceFailed, 'The key service took too long');
  }

  /// Returns null for 202, which means "accepted, ask again later".
  Future<CborMap?> _post(String version, String action, Map<String, Object?> content) async {
    final url = _host.replace(path: '/api/$version/canister/$_canisterText/$action');
    final body = cborEncode(CborTag(CborDecoder.selfDescribeTag, {'content': content}));
    final reply = await http.post(url, body,
        contentType: 'application/cbor', timeout: const Duration(seconds: 90));
    if (reply.status == 202) return null;
    if (!reply.ok) {
      throw HavenException(
          HavenErrorCode.keyServiceFailed, 'The key service answered HTTP ${reply.status}');
    }
    try {
      return _map(CborDecoder.decodeAll(reply.body));
    } on FormatException catch (error) {
      throw HavenException(HavenErrorCode.keyServiceFailed, 'Unreadable key service reply',
          cause: error);
    }
  }

  static CborMap _map(Object? value) {
    final inner = value is CborTag && value.tag == CborDecoder.selfDescribeTag ? value.value : value;
    return inner is CborMap ? inner : throw const FormatException('Expected a CBOR map');
  }

  Uint8List? _replyFrom(CborMap response, Uint8List requestId) {
    final certificate = response['certificate'];
    if (certificate is! Uint8List) {
      // A replica may reject before certifying anything.
      final reason = response['reject_message'];
      if (reason is String) {
        throw HavenException(HavenErrorCode.keyServiceFailed, 'Key service refused: $reason');
      }
      throw const HavenException(HavenErrorCode.keyServiceFailed, 'No certificate in the reply');
    }
    final Object? tree;
    try {
      tree = _map(CborDecoder.decodeAll(certificate))['tree'];
    } on FormatException catch (error) {
      throw HavenException(HavenErrorCode.keyServiceFailed, 'Unreadable certificate', cause: error);
    }
    Uint8List? find(String label) =>
        lookupTree(tree, [utf8Bytes('request_status'), requestId, utf8Bytes(label)]);

    final status = find('status');
    switch (status == null ? null : utf8.decode(status, allowMalformed: true)) {
      case 'replied':
        return find('reply') ??
            (throw const HavenException(HavenErrorCode.keyServiceFailed, 'The reply was missing'));
      case 'rejected':
        final message = find('reject_message');
        throw HavenException(
            HavenErrorCode.keyServiceFailed,
            'Key service refused: '
            '${message == null ? 'no reason' : utf8.decode(message, allowMalformed: true)}');
      case 'done':
        throw const HavenException(
            HavenErrorCode.keyServiceFailed, 'The key service already dropped the reply');
      default:
        return null; // received, processing, or not visible yet
    }
  }

  /// Walks a hash tree: 0 empty, 1 fork, 2 labeled, 3 leaf, 4 pruned.
  static Uint8List? lookupTree(Object? node, List<Uint8List> path) {
    if (node is! List || node.isEmpty) return null;
    if (path.isEmpty) {
      return node[0] == 3 && node.length == 2 && node[1] is Uint8List
          ? node[1] as Uint8List
          : null;
    }
    switch (node[0]) {
      case 1 when node.length == 3:
        return lookupTree(node[1], path) ?? lookupTree(node[2], path);
      case 2 when node.length == 3:
        final label = node[1];
        return label is Uint8List && bytesEqual(label, path.first)
            ? lookupTree(node[2], path.sublist(1))
            : null;
      default:
        return null;
    }
  }

  /// The platform's representation-independent hash of a request.
  static Uint8List requestIdOf(Map<String, Object?> content) {
    final pairs = [
      for (final MapEntry(:key, :value) in content.entries)
        concatBytes([sha256.convert(utf8.encode(key)).bytes, _hashOf(value)]),
    ]..sort(_compareBytes);
    return Uint8List.fromList(sha256.convert(concatBytes(pairs)).bytes);
  }

  static List<int> _hashOf(Object? value) => switch (value) {
        final Uint8List bytes => sha256.convert(bytes).bytes,
        final String text => sha256.convert(utf8.encode(text)).bytes,
        final int number => sha256.convert(_leb128(number)).bytes,
        final List<Object?> items =>
          sha256.convert(concatBytes([for (final item in items) _hashOf(item)])).bytes,
        _ => throw ArgumentError.value(value, 'value', 'Cannot be hashed'),
      };

  static List<int> _leb128(int value) {
    final out = <int>[];
    var rest = value;
    do {
      final low = rest & 0x7f;
      rest >>= 7;
      out.add(rest == 0 ? low : low | 0x80);
    } while (rest != 0);
    return out;
  }

  static int _compareBytes(Uint8List a, Uint8List b) {
    for (var i = 0; i < a.length && i < b.length; i++) {
      if (a[i] != b[i]) return a[i] - b[i];
    }
    return a.length - b.length;
  }
}
