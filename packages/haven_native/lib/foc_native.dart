/// Dart side of the foc-local-first-rs C ABI (`foc_*` symbols inside
/// `libhaven_native.so`, vendored via `rust/vendor/`).
///
/// This is the TV's only content transport: direct multi-SP streaming from
/// Rust (no FilBeam CDN, no Dart HTTP fetching of media, no IPFS/gateway
/// variant, no caller-supplied provider hosts). When the native library
/// predates the foc engine, [FocNative.tryOpen] returns null and callers
/// fail closed.
///
/// All calls are synchronous FFI. A stream read blocks only until the blocks
/// covering that read arrive, so callers should run them from a background
/// isolate (the content worker does).
library;

import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'haven_native.dart' show NativeFailure;

typedef _CacheNewC = Uint64 Function(Pointer<Utf8>, Int32);
typedef _CacheNewDart = int Function(Pointer<Utf8>, int);
typedef _CacheSpillC = Uint64 Function(Uint64);
typedef _CacheSpillDart = int Function(int);
typedef _HandleC = Int32 Function(Uint64);
typedef _HandleDart = int Function(int);
typedef _StreamOpenPieceC =
    Uint64 Function(Uint64, Pointer<Utf8>, Uint64, Uint32, Pointer<Utf8>);
typedef _StreamOpenPieceDart =
    int Function(int, Pointer<Utf8>, int, int, Pointer<Utf8>);
typedef _StreamLengthC = Int32 Function(Uint64, Pointer<Uint64>);
typedef _StreamLengthDart = int Function(int, Pointer<Uint64>);
typedef _StreamReadC =
    Int32 Function(
      Uint64,
      Uint64,
      Uint64,
      Pointer<Pointer<Uint8>>,
      Pointer<Size>,
    );
typedef _StreamReadDart =
    int Function(int, int, int, Pointer<Pointer<Uint8>>, Pointer<Size>);
typedef _StreamCloseC = Int32 Function(Uint64);
typedef _StreamCloseDart = int Function(int);

final class FocNative {
  FocNative._(DynamicLibrary lib)
    : _abiVersion = lib.lookupFunction<Int32 Function(), int Function()>(
        'foc_abi_version',
      ),
      _cacheNew = lib.lookupFunction<_CacheNewC, _CacheNewDart>(
        'foc_cache_new',
      ),
      _cacheFree = lib.lookupFunction<_HandleC, _HandleDart>('foc_cache_free'),
      _cacheSpillBytes = lib.lookupFunction<_CacheSpillC, _CacheSpillDart>(
        'foc_cache_stream_spill_bytes',
      ),
      _streamOpenPiece = lib
          .lookupFunction<_StreamOpenPieceC, _StreamOpenPieceDart>(
            'foc_stream_open_piece',
          ),
      _streamLength = lib.lookupFunction<_StreamLengthC, _StreamLengthDart>(
        'foc_stream_length',
      ),
      _streamRead = lib.lookupFunction<_StreamReadC, _StreamReadDart>(
        'foc_stream_read',
      ),
      _streamClose = lib.lookupFunction<_StreamCloseC, _StreamCloseDart>(
        'foc_stream_close',
      ),
      _freeBytes = lib
          .lookupFunction<
            Void Function(Pointer<Uint8>, Size),
            void Function(Pointer<Uint8>, int)
          >('foc_free_bytes'),
      _lastError = lib
          .lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
            'foc_last_error',
          );

  static FocNative? _instance;
  static bool _tried = false;

  /// Opens the foc engine, or returns null when `libhaven_native.so` is
  /// missing or predates it. Never throws.
  static FocNative? tryOpen() {
    if (_tried) return _instance;
    _tried = true;
    try {
      final lib = DynamicLibrary.open('libhaven_native.so');
      // Throws ArgumentError when the foc symbols are absent (older build).
      final native = FocNative._(lib);
      if (native._abiVersion() != 1) return null;
      return _instance = native;
    } catch (_) {
      return null;
    }
  }

  final int Function() _abiVersion;
  final _CacheNewDart _cacheNew;
  final _HandleDart _cacheFree;
  final _CacheSpillDart _cacheSpillBytes;
  final _StreamOpenPieceDart _streamOpenPiece;
  final _StreamLengthDart _streamLength;
  final _StreamReadDart _streamRead;
  final _StreamCloseDart _streamClose;
  final void Function(Pointer<Uint8>, int) _freeBytes;
  final Pointer<Utf8> Function() _lastError;

  String get _error {
    final pointer = _lastError();
    return pointer == nullptr ? 'foc call failed' : pointer.toDartString();
  }

  void _check(int status) {
    if (status < 0) throw NativeFailure(_error);
  }

  /// Creates a cache rooted at [cacheDir], always with the smart-TV profile:
  /// no FilBeam CDN, multi-SP streaming, a bounded RAM window and a
  /// sealed-block disk spill sized from free storage instead of whole
  /// files on flash.
  FocCache createCache(String cacheDir) {
    final dir = cacheDir.toNativeUtf8();
    try {
      final handle = _cacheNew(dir, 1);
      if (handle == 0) throw NativeFailure(_error);
      return FocCache._(this, handle);
    } finally {
      calloc.free(dir);
    }
  }

  Uint8List _takeBytes(Pointer<Pointer<Uint8>> out, Pointer<Size> outLen) {
    final pointer = out.value;
    final length = outLen.value;
    try {
      return Uint8List.fromList(pointer.asTypedList(length));
    } finally {
      _freeBytes(pointer, length);
    }
  }
}

/// The native retrieval cache: the one golden path to a file's bytes.
final class FocCache {
  FocCache._(this._native, this._handle);

  final FocNative _native;
  final int _handle;
  bool _closed = false;

  /// This cache's sealed stream-spill budget in bytes. The content worker
  /// sizes its read-ahead horizon against it, so pages fetched past the
  /// RAM window land in a spill that can hold them.
  int get streamSpillBytes => _closed ? 0 : _native._cacheSpillBytes(_handle);

  /// Opens a streaming reader for [pieceCid]: Rust discovers and probes the
  /// storage providers on-chain (no caller-supplied hosts), then ranged
  /// reads are multiplexed across them in a bounded RAM window (with a
  /// sealed-block disk spill) — never a whole-piece download and
  /// never a CDN. [calibration] selects the Filecoin testnet.
  FocStream openPieceStream(
    String pieceCid, {
    int size = 0,
    bool calibration = false,
  }) {
    if (_closed) throw StateError('FocCache is closed');
    final cid = pieceCid.toNativeUtf8();
    try {
      final handle = _native._streamOpenPiece(
        _handle,
        cid,
        size,
        calibration ? 1 : 0,
        nullptr.cast<Utf8>(),
      );
      if (handle == 0) throw NativeFailure(_native._error);
      return FocStream._(_native, handle);
    } finally {
      calloc.free(cid);
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _native._cacheFree(_handle);
  }
}

/// A native streaming reader. [read] returns exactly `count` bytes and only
/// fetches the blocks covering that slice, multiplexed across SPs.
final class FocStream {
  FocStream._(this._native, this._handle);

  final FocNative _native;
  final int _handle;
  bool _closed = false;
  int? _length;

  int length() {
    if (_closed) throw StateError('FocStream is closed');
    final cached = _length;
    if (cached != null) return cached;
    final out = calloc<Uint64>();
    try {
      _native._check(_native._streamLength(_handle, out));
      return _length = out.value;
    } finally {
      calloc.free(out);
    }
  }

  Uint8List read(int offset, int count) {
    if (_closed) throw StateError('FocStream is closed');
    if (count == 0) return Uint8List(0);
    final out = calloc<Pointer<Uint8>>();
    final outLen = calloc<Size>();
    try {
      _native._check(_native._streamRead(_handle, offset, count, out, outLen));
      return _native._takeBytes(out, outLen);
    } finally {
      calloc.free(out);
      calloc.free(outLen);
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _native._streamClose(_handle);
  }
}
