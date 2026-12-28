import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../core/errors.dart';
import 'byte_source.dart';

/// Reads a remote file in blocks, from whichever of several hosts will serve it.
///
/// Blocks are kept in a bounded ring, queued through a two-lane scheduler so reads at the playhead
/// never wait behind old read-ahead from before a seek, and resumed from the byte where a flaky
/// connection dropped instead of starting the block over.
final class RangeFetcher implements ByteSource {
  RangeFetcher(
    this._client,
    this._urls, {
    this.maxConcurrent = 2,
    this.maxNetworkRounds = 6,
    this.initialRetryDelay = const Duration(milliseconds: 400),
    this.patience = _defaultPatience,
  });

  final HttpClient _client;
  final List<Uri> _urls;
  final int maxConcurrent;
  final int maxNetworkRounds;
  final Duration initialRetryDelay;
  final Duration patience;

  static const blockSize = 512 * 1024;
  static const _maxBlocks = 24;
  static const _maxWhole = 64 * 1024 * 1024;

  /// How long a host may say nothing. A slow one that keeps sending is never cut off: at 512 Kbps,
  /// which LG tests with, two concurrent blocks take about 16 seconds, and each arriving TCP packet
  /// resets the clock.
  static const _defaultPatience = Duration(seconds: 20);
  static const _fallbackHeaderPatience = Duration(seconds: 10);

  final _blocks = <int, Future<Uint8List>>{};
  final _queued = <_BlockJob>[];
  final _inFlight = <int, _BlockJob>{};
  final _random = Random();
  int _active = 0;
  int? _length;
  int _preferred = 0;
  int _focusBlock = 0;
  Uint8List? _whole;
  bool _closed = false;

  @override
  Future<int> length() async {
    if (_length == null) await _block(0, urgent: true);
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
    _retuneFocus(first, last);

    // Enqueue every block spanned by this read up front so the scheduler can pipeline them.
    final needed = [for (var index = first; index <= last; index++) _block(index, urgent: true)];
    final out = Uint8List(count);
    for (var i = 0; i < needed.length; i++) {
      final index = first + i;
      final block = await needed[i];
      final start = index * blockSize;
      final from = max(offset, start);
      final to = min(offset + count, start + block.length);
      out.setRange(from - offset, to - offset, block, from - start);
    }
    for (var ahead = last + 1; ahead <= last + 2 && ahead * blockSize < _length!; ahead++) {
      _block(ahead, urgent: false).ignore();
    }
    return out;
  }

  /// Drops queued low-priority prefetches that were left behind by a seek so they do not compete
  /// for bandwidth on a slow link.
  void _retuneFocus(int first, int last) {
    final jumped = (first - _focusBlock).abs() > 8;
    _focusBlock = last;
    if (!jumped || _queued.isEmpty) return;
    _queued.removeWhere((job) {
      if (job.urgent || (job.index >= first - 2 && job.index <= last + 8)) return false;
      if (identical(_blocks[job.index], job.future)) _blocks.remove(job.index);
      job.cancel();
      return true;
    });
  }

  Future<Uint8List> _block(int index, {required bool urgent}) {
    final known = _blocks.remove(index);
    if (known != null) {
      if (urgent) _promote(index);
      return _blocks[index] = known; // Moves it to the newest end.
    }
    final job = _BlockJob(index, urgent: urgent);
    final fetching = job.future;
    _blocks[index] = fetching;
    // A failure or cancelled prefetch must not be remembered: the next read should try again.
    fetching.then((_) {}, onError: (Object _) {
      if (identical(_blocks[index], fetching)) _blocks.remove(index);
    });
    while (_blocks.length > _maxBlocks) {
      final oldest = _blocks.keys.first;
      if (_inFlight.containsKey(oldest)) break;
      _blocks.remove(oldest);
    }
    _enqueue(job);
    return fetching;
  }

  void _promote(int index) {
    final position = _queued.indexWhere((job) => job.index == index);
    if (position < 0) return;
    final job = _queued[position];
    if (job.urgent) return;
    job.urgent = true;
    _queued.removeAt(position);
    _insert(job);
  }

  void _enqueue(_BlockJob job) {
    _insert(job);
    _pump();
  }

  void _insert(_BlockJob job) {
    if (job.urgent) {
      final at = _queued.indexWhere((queued) => !queued.urgent);
      at < 0 ? _queued.add(job) : _queued.insert(at, job);
    } else {
      _queued.add(job);
    }
  }

  void _pump() {
    while (!_closed && _active < maxConcurrent && _queued.isNotEmpty) {
      final job = _queued.removeAt(0);
      _active++;
      _inFlight[job.index] = job;
      unawaited(_runJob(job));
    }
  }

  Future<void> _runJob(_BlockJob job) async {
    try {
      final bytes = await _fetch(job.index);
      job.complete(bytes);
    } on Object catch (error, stack) {
      job.fail(error, stack);
    } finally {
      _inFlight.remove(job.index);
      _active--;
      _pump();
    }
  }

  Future<Uint8List> _fetch(int index) async {
    if (_urls.isEmpty) {
      throw const HavenException(HavenErrorCode.pieceUnavailable, 'No host is known for this file');
    }
    final partial = BytesBuilder(copy: false);
    var offline = true;
    var transient = false;
    Duration? retryAfter;

    for (var round = 0; round < maxNetworkRounds; round++) {
      if (round > 0) {
        final baseMs = initialRetryDelay.inMilliseconds * (1 << min(round - 1, 4));
        final jitterMs = baseMs <= 0 ? 0 : _random.nextInt((baseMs ~/ 3) + 1);
        var wait = Duration(milliseconds: baseMs + jitterMs);
        if (retryAfter != null && retryAfter > wait) wait = retryAfter;
        retryAfter = null;
        await Future<void>.delayed(wait);
      }
      final startPreferred = _preferred;
      for (var i = 0; i < _urls.length; i++) {
        if (_closed) throw const HavenException(HavenErrorCode.cancelled, 'Closed');
        final candidate = (startPreferred + i) % _urls.length;
        try {
          final outcome = await _try(_urls[candidate], index, partial);
          if (outcome.block != null) {
            _preferred = candidate;
            return outcome.block!;
          }
          offline = false; // It answered; it either lacks the piece or asked us to retry.
          if (outcome.transient) {
            transient = true;
            if (outcome.retryAfter != null) retryAfter = outcome.retryAfter;
            _demote(candidate);
          }
        } on TimeoutException {
          offline = false;
          transient = true;
          _demote(candidate);
        } on IOException {
          transient = true;
          _demote(candidate);
        }
      }
      // If hosts answered cleanly with 404/non-transient status, nobody has the file: stop after
      // two quick rounds rather than making the viewer wait through network backoff.
      if (!offline && !transient && (_length == null || round >= 1)) break;
    }
    throw offline
        ? const HavenException(HavenErrorCode.network, 'No storage host could be reached')
        : transient && (_length != null || partial.isNotEmpty)
            ? const HavenException(HavenErrorCode.network, 'The connection kept dropping')
            : const HavenException(
                HavenErrorCode.pieceUnavailable, 'No storage host is serving this file right now');
  }

  void _demote(int failedCandidate) {
    if (_urls.length > 1 && _preferred == failedCandidate) {
      _preferred = (failedCandidate + 1) % _urls.length;
    }
  }

  /// Fetches the missing remainder of block [index] into [partial]. If the stream drops halfway
  /// through, the bytes already in [partial] are kept and the next attempt resumes from there.
  Future<_TryOutcome> _try(Uri url, int index, BytesBuilder partial) async {
    final blockStart = index * blockSize;
    final resumeFrom = blockStart + partial.length;
    final knownLength = _length;
    if (knownLength != null && resumeFrom >= min(blockStart + blockSize, knownLength)) {
      return _TryOutcome(block: partial.takeBytes());
    }
    final rangeEnd = knownLength == null
        ? blockStart + blockSize - 1
        : min(blockStart + blockSize, knownLength) - 1;

    final headerPatience =
        _urls.length > 1 && patience > _fallbackHeaderPatience ? _fallbackHeaderPatience : patience;
    final request = await _client.getUrl(url).timeout(headerPatience);
    request.headers
      ..set(HttpHeaders.rangeHeader, 'bytes=$resumeFrom-$rangeEnd')
      ..set(HttpHeaders.acceptEncodingHeader, 'identity');
    final response = await request.close().timeout(headerPatience);

    if (response.statusCode == HttpStatus.partialContent) {
      final range = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$')
          .firstMatch(response.headers.value(HttpHeaders.contentRangeHeader) ?? '');
      final total = range == null ? null : int.tryParse(range.group(3)!);
      if (total == null || int.parse(range!.group(1)!) != resumeFrom) return _discard(response);
      if (_length != null && _length != total) return _discard(response); // A different file.
      _length = total;
      final expectedBlock = min(blockSize, total - blockStart);
      final remaining = expectedBlock - partial.length;
      final ok = await _collectInto(response, partial, remaining);
      if (!ok) {
        partial.clear();
        return const _TryOutcome(transient: true);
      }
      return _TryOutcome(block: partial.takeBytes());
    }

    if (response.statusCode == HttpStatus.ok && index == 0 && partial.isEmpty) {
      // The host ignores ranges. That is workable only for a file small enough to hold.
      if (response.contentLength > _maxWhole) return _discard(response);
      final body = await _collectWhole(response, _maxWhole);
      if (body == null || body.isEmpty) return const _TryOutcome();
      if (_length != null && _length != body.length) return const _TryOutcome();
      _whole = body;
      _length = body.length;
      return _TryOutcome(block: Uint8List.sublistView(body, 0, min(blockSize, body.length)));
    }

    final status = response.statusCode;
    final retryable = status == HttpStatus.tooManyRequests ||
        status == HttpStatus.requestTimeout ||
        status >= HttpStatus.internalServerError;
    final retryAfter = retryable ? _parseRetryAfter(response.headers) : null;
    await _discard(response);
    return _TryOutcome(transient: retryable, retryAfter: retryAfter);
  }

  /// Appends up to [expected] bytes into [partial]. If the socket resets or times out mid-body,
  /// the exception bubbles out while [partial] keeps every byte that arrived cleanly so far.
  Future<bool> _collectInto(
      HttpClientResponse response, BytesBuilder partial, int expected) async {
    var added = 0;
    await for (final part in response.timeout(patience)) {
      if (_closed) throw const HavenException(HavenErrorCode.cancelled, 'Closed');
      if (added + part.length > expected) return false;
      partial.add(part);
      added += part.length;
    }
    if (added < expected) {
      // Truncated HTTP body: keep what arrived and treat as a dropped connection to resume.
      throw const HttpException('Truncated range response');
    }
    return true;
  }

  Future<Uint8List?> _collectWhole(HttpClientResponse response, int limit) async {
    final out = BytesBuilder(copy: false);
    await for (final part in response.timeout(patience)) {
      if (_closed) throw const HavenException(HavenErrorCode.cancelled, 'Closed');
      out.add(part);
      if (out.length > limit) return null; // Leaving the loop drops the connection.
    }
    return out.takeBytes();
  }

  static Duration? _parseRetryAfter(HttpHeaders headers) {
    final seconds = int.tryParse(headers.value(HttpHeaders.retryAfterHeader)?.trim() ?? '');
    if (seconds == null || seconds <= 0) return null;
    return Duration(seconds: min(seconds, 10));
  }

  static Future<_TryOutcome> _discard(HttpClientResponse response) async {
    unawaited(response.listen((_) {}).cancel());
    return const _TryOutcome();
  }

  @override
  void close() {
    _closed = true;
    for (final job in _queued) {
      job.cancel();
    }
    _queued.clear();
    _blocks.clear();
    _whole = null;
  }
}

final class _TryOutcome {
  const _TryOutcome({this.block, this.transient = false, this.retryAfter});

  final Uint8List? block;
  final bool transient;
  final Duration? retryAfter;
}

final class _BlockJob {
  _BlockJob(this.index, {required this.urgent});

  final int index;
  bool urgent;
  final _completer = Completer<Uint8List>();

  Future<Uint8List> get future => _completer.future;

  void complete(Uint8List bytes) {
    if (!_completer.isCompleted) _completer.complete(bytes);
  }

  void fail(Object error, StackTrace stack) {
    if (!_completer.isCompleted) _completer.completeError(error, stack);
  }

  void cancel() {
    if (!_completer.isCompleted) {
      _completer.completeError(const HavenException(HavenErrorCode.cancelled, 'Skipped'));
    }
  }
}
