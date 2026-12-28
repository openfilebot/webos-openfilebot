import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'byte_source.dart';

/// Snapshot of how far ahead of the active stream cursor bytes are already in memory.
typedef BufferStatus = ({int length, int cursor, int bufferedEnd, int bufferedAhead});

/// Sliding-window read-ahead buffer over an unlocked media [ByteSource].
///
/// Pages are fetched and decrypted continuously in the background up to [aheadPages] ahead of the
/// playback cursor—including while the viewer is paused—while older pages behind the playhead are
/// evicted so a 20 GB film uses a fixed amount of memory.
final class StreamBuffer implements ByteSource {
  StreamBuffer(
    this._inner, {
    this.pageSize = defaultPageSize,
    this.aheadPages = defaultAheadPages,
    this.behindPages = defaultBehindPages,
    this.parallelPages = defaultParallelPages,
  });

  final ByteSource _inner;
  final int pageSize;
  final int aheadPages;
  final int behindPages;

  /// Pages the background pump keeps in flight at once. Fetching the
  /// read-ahead window one page at a time caps throughput at roughly
  /// pageSize / per-page latency, however wide the window is.
  final int parallelPages;

  static const defaultPageSize = 1024 * 1024;
  static const defaultAheadPages = 48;
  static const defaultParallelPages = 4;
  static const defaultBehindPages = 4;
  static const _pinnedExtraPages = 2;

  final _ready = <int, Uint8List>{};
  final _loading = <int, Future<Uint8List>>{};
  Completer<void>? _wake;
  int? _length;
  int _cursor = 0;
  int _readEpoch = 0;
  bool _pumping = false;
  bool _closed = false;

  int get _maxPages => aheadPages + behindPages + _pinnedExtraPages;

  /// Begins filling from the start of the file before the player even makes its first request.
  void start() {
    if (_closed) return;
    _nudge();
  }

  /// Current contiguous bytes buffered ahead of [_cursor], or null before length is known.
  BufferStatus? get status {
    final total = _length;
    if (total == null) return null;
    if (total == 0) return (length: 0, cursor: 0, bufferedEnd: 0, bufferedAhead: 0);
    final cursor = _cursor.clamp(0, total);
    if (cursor >= total) {
      return (length: total, cursor: total, bufferedEnd: total, bufferedAhead: 0);
    }
    var page = cursor ~/ pageSize;
    var end = cursor;
    while (_ready.containsKey(page)) {
      end = min(total, (page + 1) * pageSize);
      if (end >= total) break;
      page++;
    }
    return (
      length: total,
      cursor: cursor,
      bufferedEnd: end,
      bufferedAhead: max(0, end - cursor),
    );
  }

  /// Ensures at least [minBytes] starting at [offset] (or the current cursor) are resident in
  /// memory, throwing if the source cannot be reached.
  Future<BufferStatus> warmup({int? offset, int minBytes = 512 * 1024}) async {
    final total = await length();
    if (total == 0) return (length: 0, cursor: 0, bufferedEnd: 0, bufferedAhead: 0);
    final startAt = (offset ?? _cursor).clamp(0, total);
    _cursor = startAt;
    final want = min(minBytes, total - startAt);
    if (want > 0) {
      final first = startAt ~/ pageSize;
      final last = (startAt + want - 1) ~/ pageSize;
      for (var page = first; page <= last; page++) {
        await _loadPage(page);
      }
    }
    _nudge();
    return status!;
  }

  @override
  Future<int> length() async => _length ??= await _inner.length();

  @override
  Future<Uint8List> read(int offset, int count) async {
    final total = await length();
    checkRange(offset, count, total);
    if (count == 0) return Uint8List(0);

    final isTailProbe = _isTailProbe(offset, total);
    var epoch = 0;
    if (!isTailProbe) {
      epoch = ++_readEpoch;
      _cursor = offset;
    }

    final first = offset ~/ pageSize;
    final last = (offset + count - 1) ~/ pageSize;
    final pages = [for (var page = first; page <= last; page++) _loadPage(page)];
    _nudge();

    final out = Uint8List(count);
    for (var i = 0; i < pages.length; i++) {
      final pageIndex = first + i;
      final data = await pages[i];
      final pageStart = pageIndex * pageSize;
      final from = max(offset, pageStart);
      final to = min(offset + count, pageStart + data.length);
      out.setRange(from - offset, to - offset, data, from - pageStart);
    }
    if (!isTailProbe && _readEpoch == epoch) {
      _cursor = offset + count;
      _nudge();
    }
    return out;
  }

  /// Demuxers often read the final megabyte or two of an MP4 or MKV to inspect `moov` or `Cues`
  /// right after opening byte 0. Treating that probe as a seek would discard the start buffer.
  bool _isTailProbe(int offset, int total) {
    final minLargeFile = 8 * pageSize;
    if (total < minLargeFile) return false;
    final tailStart = total - 2 * pageSize;
    return offset >= tailStart && _cursor < total - 6 * pageSize;
  }

  Future<Uint8List> _loadPage(int page) {
    final cached = _ready.remove(page);
    if (cached != null) {
      _ready[page] = cached; // Refresh LRU order.
      return Future.value(cached);
    }
    final existing = _loading[page];
    if (existing != null) return existing;

    final future = _fetchPage(page);
    _loading[page] = future;
    future.then((bytes) {
      _loading.remove(page);
      if (_closed) return;
      _ready.remove(page);
      _ready[page] = bytes;
      _trim();
      _wakePump();
    }, onError: (Object _) {
      if (identical(_loading[page], future)) _loading.remove(page);
      // A failed foreground load must also wake the pump: it may be
      // sleeping on a window it believes is still loading.
      if (!_closed) _wakePump();
    });
    return future;
  }

  Future<Uint8List> _fetchPage(int page) async {
    final total = await length();
    final start = page * pageSize;
    final count = min(pageSize, total - start);
    if (count <= 0) return Uint8List(0);
    return _inner.read(start, count);
  }

  void _trim() {
    final total = _length;
    if (total == null || _ready.length <= _maxPages) return;
    final cursorPage = (_cursor.clamp(0, max(0, total - 1))) ~/ pageSize;
    final lastPage = total <= 0 ? 0 : (total - 1) ~/ pageSize;
    final minKeep = cursorPage - behindPages;
    final maxKeep = cursorPage + aheadPages;

    // First evict pages outside the active sliding window (sparing page 0 and the tail page).
    final outside = [
      for (final page in _ready.keys)
        if ((page < minKeep || page > maxKeep) && page != 0 && page != lastPage) page,
    ]..sort((a, b) => (b - cursorPage).abs().compareTo((a - cursorPage).abs()));

    for (final page in outside) {
      if (_ready.length <= _maxPages) return;
      _ready.remove(page);
    }

    // If still full, drop oldest LRU entries that are not at the cursor page itself.
    for (final page in _ready.keys.toList()) {
      if (_ready.length <= _maxPages) return;
      if (page != cursorPage) _ready.remove(page);
    }
  }

  void _wakePump() {
    final wake = _wake;
    if (wake != null && !wake.isCompleted) wake.complete();
  }

  void _nudge() {
    _wakePump();
    if (!_pumping && !_closed) {
      _pumping = true;
      unawaited(_pumpLoop());
    }
  }

  Future<void> _pumpLoop() async {
    var failures = 0;
    try {
      final total = await length();
      if (total <= 0) return;
      final totalPages = (total + pageSize - 1) ~/ pageSize;

      Future<bool> load(int page) async {
        try {
          await _loadPage(page);
          return true;
        } on Object {
          return false;
        }
      }

      while (!_closed) {
        final cursorPage = (_cursor.clamp(0, total - 1)) ~/ pageSize;
        final limitPage = min(totalPages, cursorPage + aheadPages);
        // Fetch the next slice of the window in parallel: one page at a
        // time would cap throughput at pageSize / per-page latency.
        final batch = <int>[];
        for (var page = cursorPage; page < limitPage && batch.length < max(1, parallelPages); page++) {
          if (!_ready.containsKey(page) && !_loading.containsKey(page)) {
            batch.add(page);
          }
        }

        if (batch.isEmpty) {
          // Window is full or already loading; sleep until the playhead
          // advances, a seek lands, or an in-flight page settles.
          final wake = _wake = Completer<void>();
          await wake.future;
          _wake = null;
          continue;
        }

        final results = await Future.wait([for (final page in batch) load(page)]);
        if (_closed) return;
        if (results.contains(false)) {
          failures++;
          final waitMs = min(5000, 600 * (1 << min(failures - 1, 3)));
          final wake = _wake = Completer<void>();
          await Future.any([wake.future, Future<void>.delayed(Duration(milliseconds: waitMs))]);
          _wake = null;
        } else {
          failures = 0;
        }
      }
    } on Object {
      // Initial length lookup failed; foreground reads report the real error when asked.
    } finally {
      _pumping = false;
    }
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    final wake = _wake;
    if (wake != null && !wake.isCompleted) wake.complete();
    _ready.clear();
    _loading.clear();
    _inner.close();
  }
}
