import 'dart:async';
import 'dart:convert';

import '../core/errors.dart';
import '../core/http.dart';

typedef ArkivPage = ({List<Map<String, Object?>> rows, int? headBlock});

/// Reads from the public index.
///
/// Anonymous readers get roughly a hundred queries an hour, so this never retries, shares identical
/// requests, keeps answers for a minute, and stops asking for a while once told to.
interface class ArkivClient {
  ArkivClient({required this.http, required String endpoint, this.apiKey = ''})
      : _endpoint = Uri.parse(endpoint);

  final Http http;
  final String apiKey;
  final Uri _endpoint;

  static const _cacheFor = Duration(minutes: 1);
  static const _defaultCooldown = Duration(minutes: 1);
  static const _maxActive = 2;

  final _cache = <String, (DateTime, ArkivPage)>{};
  final _active = <String, Future<ArkivPage>>{};
  final _waiting = <Completer<void>>[];
  int _running = 0;
  DateTime? _pausedUntil;

  bool get isTestnet => _endpoint.host.contains('testnet');

  Future<ArkivPage> query(String query, {int limit = 100, int offset = 0, bool fresh = false}) {
    final body = jsonEncode(requestBody(query, limit: limit, offset: offset));
    final now = DateTime.now();
    _cache.removeWhere((_, entry) => now.difference(entry.$1) > _cacheFor);
    final cached = _cache[body];
    if (cached != null && !fresh) return Future.value(cached.$2);
    // The cleanup must not return the future itself: whenComplete waits on whatever the callback
    // returns, and _active.remove would hand back this very future — a deadlock.
    return _active[body] ??= _run(body).whenComplete(() {
      _active.remove(body);
    });
  }

  static Map<String, Object?> requestBody(String query, {required int limit, int offset = 0}) => {
        'jsonrpc': '2.0',
        'id': 1,
        'method': 'arkiv_query',
        'params': [
          query,
          {
            'select': {
              'key': true,
              'owner': true,
              'creator': true,
              'createdAt': true,
              'expiresAt': true,
              'attributes': true,
              'updatedAt': false,
              'creationFlags': false,
              'attributeSchema': false,
            },
            'limit': '0x${limit.toRadixString(16)}',
            // Paging by offset, because nodes drop the history a cursor would need.
            if (offset > 0) 'offset': '0x${offset.toRadixString(16)}',
          },
        ],
      };

  Future<ArkivPage> _run(String body) async {
    if (_running >= _maxActive) {
      final turn = Completer<void>();
      _waiting.add(turn);
      await turn.future; // The finishing request hands over its place.
    } else {
      _running++;
    }
    try {
      final paused = _pausedUntil;
      if (paused != null && DateTime.now().isBefore(paused)) throw _limited(paused);
      final reply = await http.post(
        _endpoint,
        utf8.encode(body),
        contentType: 'application/json',
        headers: {if (apiKey.isNotEmpty) 'X-API-KEY': apiKey},
      );
      final page = _read(reply);
      _cache[body] = (DateTime.now(), page);
      return page;
    } finally {
      if (_waiting.isEmpty) {
        _running--;
      } else {
        _waiting.removeAt(0).complete();
      }
    }
  }

  HavenException _limited(DateTime until) => HavenException(
      HavenErrorCode.rateLimited, 'The index is limiting requests',
      retryAt: until);

  ArkivPage _read(HttpReply reply) {
    final text = reply.text;
    if (reply.status == 429 || (!reply.ok && text.contains('ANON_COST_LIMITED'))) {
      final seconds = int.tryParse(reply.headers.value('retry-after') ?? '');
      final until = DateTime.now()
          .add(seconds == null || seconds <= 0 ? _defaultCooldown : Duration(seconds: seconds));
      _pausedUntil = until;
      throw _limited(until);
    }
    final used = double.tryParse(reply.headers.value('arkiv-quota-used-percent') ?? '');
    if (used != null && used >= 95) _pausedUntil = DateTime.now().add(_defaultCooldown);

    if (!reply.ok) {
      throw HavenException(HavenErrorCode.badResponse, 'The index answered HTTP ${reply.status}');
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(text);
    } on FormatException {
      throw const HavenException(HavenErrorCode.badResponse, 'The index sent unreadable data');
    }
    if (decoded case {'error': final Map<String, Object?> error}) {
      final message = '${error['message'] ?? error['code']}';
      if (message.contains('429') || message.contains('ANON_COST_LIMITED')) {
        final until = DateTime.now().add(_defaultCooldown);
        _pausedUntil = until;
        throw _limited(until);
      }
      throw HavenException(HavenErrorCode.badResponse, 'The index refused: $message');
    }
    if (decoded case {'result': final Map<String, Object?> result}) {
      final rows = result['data'];
      return (
        rows: rows is List ? rows.whereType<Map<String, Object?>>().toList() : const [],
        headBlock: rpcInt(result['blockNumber']),
      );
    }
    throw const HavenException(HavenErrorCode.badResponse, 'The index sent no result');
  }
}

/// JSON-RPC integers arrive as numbers, decimal text or `0x` hex.
int? rpcInt(Object? value) {
  if (value is int) return value;
  if (value is! String) return null;
  final text = value.trim();
  return text.startsWith('0x') ? int.tryParse(text.substring(2), radix: 16) : int.tryParse(text);
}
