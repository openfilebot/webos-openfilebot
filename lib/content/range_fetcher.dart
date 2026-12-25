import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../core/errors.dart';
import 'byte_source.dart';

/// Reads a remote file in blocks, from whichever of several hosts will serve it.
///
/// Blocks are kept in a small ring, the next two are fetched ahead, and a block being fetched is
/// shared by everyone who wants it.
final class RangeFetcher implements ByteSource {
  RangeFetcher(this._client, this._urls);

  final HttpClient _client;
  final List<Uri> _urls;

  static const blockSize = 512 * 1024;
  static const _maxBlocks = 24;
  static const _maxWhole = 64 * 1024 * 1024;

  /// How long a host may say nothing. A slow one that keeps sending is never cut off: at 512 Kbps,
  /// which LG tests with, one block and its read-ahead take about 25 seconds.
  static const _patience = Duration(seconds: 20);

  final _blocks = LinkedHashMap<int, Future<Uint8List>>();
  int? _length;
  int _preferred = 0;
  Uint8List? _whole;
  bool _closed = false;

  @override
  Future<int> length() async {
    if (_length == null) await _block(0);
    return _length!;
  }

  @override
  Future<Uint8List> read(int offset, int count) async {
    checkRange(offset, count, await length());
    if (count == 0) return Uint8List(0);
    final whole = _whole;
    if (whole != null) return Uint8List.sublistView(whole, offset, offset + count);

    final first = offset ~/ blockSize;
    final last = (offset + count - 1) ~/ blockSize;
    final out = Uint8List(count);
    for (var index = first; index <= last; index++) {
      final block = await _block(index);
      final start = index * blockSize;
      final from = max(offset, start);
      final to = min(offset + count, start + block.length);
      out.setRange(from - offset, to - offset, block, from - start);
    }
    for (var ahead = last + 1; ahead <= last + 2 && ahead * blockSize < _length!; ahead++) {
      _block(ahead).ignore();
    }
    return out;
  }

  Future<Uint8List> _block(int index) {
    final known = _blocks.remove(index);
    if (known != null) return _blocks[index] = known; // Moves it to the newest end.
    final fetching = _fetch(index);
    _blocks[index] = fetching;
    // A failure must not be remembered: the next read should try again.
    fetching.then((_) {}, onError: (Object _) {
      if (identical(_blocks[index], fetching)) _blocks.remove(index);
    });
    while (_blocks.length > _maxBlocks) {
      _blocks.remove(_blocks.keys.first);
    }
    return fetching;
  }

  Future<Uint8List> _fetch(int index) async {
    if (_urls.isEmpty) {
      throw const HavenException(HavenErrorCode.pieceUnavailable, 'No host is known for this file');
    }
    var offline = true;
    for (var round = 0; round < 2; round++) {
      if (round > 0) await Future<void>.delayed(const Duration(seconds: 1));
      for (var i = 0; i < _urls.length; i++) {
        if (_closed) throw const HavenException(HavenErrorCode.cancelled, 'Closed');
        final candidate = (_preferred + i) % _urls.length;
        try {
          final block = await _try(_urls[candidate], index);
          if (block != null) {
            _preferred = candidate;
            return block;
          }
          offline = false; // It answered; it just does not have the file.
        } on TimeoutException {
          offline = false;
        } on IOException {
          // Next host.
        }
      }
      if (!offline && _length == null) break;
    }
    throw offline
        ? const HavenException(HavenErrorCode.network, 'No storage host could be reached')
        : const HavenException(
            HavenErrorCode.pieceUnavailable, 'No storage host is serving this file right now');
  }

  Future<Uint8List?> _try(Uri url, int index) async {
    final start = index * blockSize;
    final request = await _client.getUrl(url).timeout(_patience);
    request.headers
      ..set(HttpHeaders.rangeHeader, 'bytes=$start-${start + blockSize - 1}')
      ..set(HttpHeaders.acceptEncodingHeader, 'identity');
    final response = await request.close().timeout(_patience);

    if (response.statusCode == HttpStatus.partialContent) {
      final range = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$')
          .firstMatch(response.headers.value(HttpHeaders.contentRangeHeader) ?? '');
      final total = range == null ? null : int.tryParse(range.group(3)!);
      if (total == null || int.parse(range!.group(1)!) != start) return _discard(response);
      if (_length != null && _length != total) return _discard(response); // A different file.
      final expected = min(blockSize, total - start);
      final body = await _collect(response, expected);
      if (body == null || body.length != expected) return null;
      _length = total;
      return body;
    }

    if (response.statusCode == HttpStatus.ok && index == 0) {
      // The host ignores ranges. That is workable only for a file small enough to hold.
      if (response.contentLength > _maxWhole) return _discard(response);
      final body = await _collect(response, _maxWhole);
      if (body == null || body.isEmpty) return null;
      if (_length != null && _length != body.length) return null;
      _whole = body;
      _length = body.length;
      return Uint8List.sublistView(body, 0, min(blockSize, body.length));
    }
    return _discard(response);
  }

  static Future<Uint8List?> _collect(HttpClientResponse response, int limit) async {
    final out = BytesBuilder(copy: false);
    await for (final part in response.timeout(_patience)) {
      out.add(part);
      if (out.length > limit) return null; // Leaving the loop drops the connection.
    }
    return out.takeBytes();
  }

  static Future<Uint8List?> _discard(HttpClientResponse response) async {
    unawaited(response.listen((_) {}).cancel());
    return null;
  }

  @override
  void close() {
    _closed = true;
    _blocks.clear();
    _whole = null;
  }
}
