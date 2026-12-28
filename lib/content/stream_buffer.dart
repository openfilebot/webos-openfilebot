import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import '../core/debug_log.dart';
import 'byte_source.dart';

/// Snapshot of how far ahead of the active stream cursor bytes are already in memory.
typedef BufferStatus = ({int length, int cursor, int bufferedEnd, int bufferedAhead});

/// Sliding-window read-ahead buffer over an unlocked media [ByteSource].
///
/// Pages are fetched and decrypted continuously in the background up to [aheadPages] ahead of the
/// playback cursor—including while the viewer is paused—while older pages behind the playhead are
/// evicted so a 20 GB film uses a fixed amount of memory.
///
/// When [prefetchPages] is set, the pump keeps fetching past that retained window, up to
/// [prefetchPages] pages ahead of the cursor, without holding the extra pages in memory. That is
/// only useful when the source underneath re-serves fetched pages cheaply — the native foc
/// engine keeps them as sealed blocks in its bounded disk spill — and it is what lets a paused
/// or struggling player build a lead far larger than RAM on a slow connection.
final class StreamBuffer implements ByteSource {
  StreamBuffer(
    this._inner, {
    this.pageSize = defaultPageSize,
    this.aheadPages = defaultAheadPages,
    this.behindPages = defaultBehindPages,
    this.parallelPages = defaultParallelPages,
    this.prefetchPages = 0,
  });

  final ByteSource _inner;
  final int pageSize;
  final int aheadPages;
  final int behindPages;

  /// Pages the background pump keeps in flight at once. Fetching the
  /// read-ahead window one page at a time caps throughput at roughly
  /// pageSize / per-page latency, however wide the window is.
  final int parallelPages;

  /// How far past the retained window the pump fetches (and drops) pages, in
  /// pages ahead of the cursor. 0 fetches nothing past the window.
  final int prefetchPages;

  static const defaultPageSize = 1024 * 1024;
  static const defaultAheadPages = 48;
  static const defaultParallelPages = 4;
  static const defaultBehindPages = 4;
  static const _pinnedExtraPages = 2;

  /// Retained profile for standalone Dart [ByteSource] consumers (tests / in-memory sources).
  /// Live TV streaming now runs its sealed two-zone prefetcher natively in Rust rather than
  /// pumping decrypted pages on a Dart isolate.
  static const tvAheadPages = 32;
  static const tvBehindPages = 4;
  static const tvParallelPages = 4;
  static const tvPrefetchPages = 0;

  final _ready = <int, Uint8List>{};

  /// Pages fetched by the pump past the retained window. Not held here; the
  /// source underneath keeps them, and they count as buffered because a read
  /// for one comes back locally instead of from the network.
  final _prefetched = <int>{};
  final _loading = <int, Future<Uint8List>>{};
  Completer<void>? _wake;
  int? _length;
  int _cursor = 0;
  int _frontier = 0;
  int _lastLoggedMilestone = -1;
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
    while (_ready.containsKey(page) || _prefetched.contains(page)) {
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
    _syncFrontier();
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
      _syncFrontier();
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
      _syncFrontier();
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
      if (_isRetained(page)) {
        _prefetched.remove(page);
        _ready.remove(page);
        _ready[page] = bytes;
        _trim();
      } else {
        // Fetched past the window: the bytes are dropped here, and the page
        // is remembered as fetched. The source underneath keeps its own
        // copy (the native engine's sealed spill), so a later read of this
        // page is served locally rather than from the network.
        _prefetched.add(page);
      }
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

  int get _cursorPage {
    final total = _length;
    if (total == null || total <= 0) return _cursor ~/ pageSize;
    return (_cursor.clamp(0, total - 1)) ~/ pageSize;
  }

  /// Whether [page] sits inside the retained sliding window right now, using
  /// the same bounds [_trim] enforces.
  bool _isRetained(int page) {
    final cursorPage = _cursorPage;
    return page >= cursorPage - behindPages && page <= cursorPage + aheadPages;
  }

  /// Keeps the prefetch frontier at or ahead of the cursor after it moves,
  /// and forgets fetched pages that have fallen behind the window: the
  /// source underneath may have evicted those, and the playhead will not
  /// go back for them through the fast path.
  void _syncFrontier() {
    final cursorPage = _cursorPage;
    if (_frontier < cursorPage) _frontier = cursorPage;
    _prefetched.removeWhere((page) => page < cursorPage - behindPages);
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

        if (batch.isEmpty && prefetchPages > 0) {
          // The retained window is full: keep fetching past it, up to the
          // prefetch horizon, and let those pages drop into the source's
          // own spill instead of sleeping. This is what turns pause time
          // on a slow connection into playback lead.
          if (_frontier < cursorPage) _frontier = cursorPage;
          final horizonPage = min(totalPages, cursorPage + prefetchPages);
          while (batch.length < max(1, parallelPages) && _frontier < horizonPage) {
            final page = _frontier++;
            if (_ready.containsKey(page) || _loading.containsKey(page) || _prefetched.contains(page)) {
              continue;
            }
            batch.add(page);
          }
        }

        if (batch.isEmpty) {
          // Window is full or already loading, and the prefetch horizon is
          // reached; sleep until the playhead advances, a seek lands, or
          // an in-flight page settles.
          final wake = _wake = Completer<void>();
          await wake.future;
          _wake = null;
          continue;
        }

        final results = await Future.wait([for (final page in batch) load(page)]);
        if (_closed) return;
        // Always yield to the Dart event queue between pump batches so socket I/O, timers,
        // and isolate messages on the same isolate can never be starved by microtask chains.
        await Future<void>.delayed(Duration.zero);
        if (_closed) return;
        if (results.contains(false)) {
          failures++;
          if (failures == 1 || failures % 20 == 0) {
            unawaited(DebugLog.line(
                'pump failed x$failures near page ${batch.first} ready=${_ready.length} loading=${_loading.length} prefetched=${_prefetched.length}'));
          }
          final waitMs = min(5000, 600 * (1 << min(failures - 1, 3)));
          final wake = _wake = Completer<void>();
          await Future.any([wake.future, Future<void>.delayed(Duration(milliseconds: waitMs))]);
          _wake = null;
        } else {
          failures = 0;
          if (prefetchPages > 0 && batch.first >= cursorPage + aheadPages) {
            final milestone = _frontier ~/ 256;
            if (milestone != _lastLoggedMilestone) {
              _lastLoggedMilestone = milestone;
              unawaited(DebugLog.line(
                  'prefetch frontier=${_frontier} cursor=$cursorPage ready=${_ready.length}'));
            }
          }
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
    _prefetched.clear();
    _loading.clear();
    _inner.close();
  }
}
