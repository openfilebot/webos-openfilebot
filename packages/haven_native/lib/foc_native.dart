/// Dart side of the foc-local-first-rs C ABI (`foc_*` symbols inside
/// `libhaven_native.so`, vendored via `rust/vendor/`).
///
/// This is the TV's only content transport: direct multi-SP streaming from
/// Rust (no FilBeam CDN, no Dart HTTP fetching of media). When the native
/// library predates the foc engine, [FocNative.tryOpen] returns null and
/// callers must fail closed rather than fall back to a CDN.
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
typedef _HandleC = Int32 Function(Uint64);
typedef _HandleDart = int Function(int);
typedef _GetExC = Int32 Function(Uint64, Pointer<Utf8>, Uint64, Uint32,
    Pointer<Utf8>, Pointer<Pointer<Uint8>>, Pointer<Size>);
typedef _GetExDart = int Function(int, Pointer<Utf8>, int, int, Pointer<Utf8>,
    Pointer<Pointer<Uint8>>, Pointer<Size>);
typedef _ServerNewC = Uint64 Function(Uint64);
typedef _ServerNewDart = int Function(int);
typedef _PublishExC = Int32 Function(Uint64, Int64, Pointer<Utf8>, Uint64,
    Uint32, Pointer<Utf8>, Pointer<Utf8>, Pointer<Pointer<Uint8>>, Pointer<Size>);
typedef _PublishExDart = int Function(int, int, Pointer<Utf8>, int, int,
    Pointer<Utf8>, Pointer<Utf8>, Pointer<Pointer<Uint8>>, Pointer<Size>);
typedef _PublishFeeC = Int32 Function(Uint64, Int64, Pointer<Utf8>,
    Pointer<Utf8>, Pointer<Uint8>, Pointer<Pointer<Uint8>>, Pointer<Size>);
typedef _PublishFeeDart = int Function(int, int, Pointer<Utf8>, Pointer<Utf8>,
    Pointer<Uint8>, Pointer<Pointer<Uint8>>, Pointer<Size>);
typedef _WithdrawC = Int32 Function(Uint64, Int64);
typedef _WithdrawDart = int Function(int, int);
typedef _StreamOpenPieceC = Uint64 Function(
    Uint64, Pointer<Utf8>, Uint64, Uint32, Pointer<Utf8>);
typedef _StreamOpenPieceDart = int Function(
    int, Pointer<Utf8>, int, int, Pointer<Utf8>);
typedef _StreamOpenIpfsC = Uint64 Function(
    Uint64, Pointer<Utf8>, Int32, Uint32, Pointer<Utf8>);
typedef _StreamOpenIpfsDart = int Function(
    int, Pointer<Utf8>, int, int, Pointer<Utf8>);
typedef _StreamLengthC = Int32 Function(Uint64, Pointer<Uint64>);
typedef _StreamLengthDart = int Function(int, Pointer<Uint64>);
typedef _StreamReadC = Int32 Function(
    Uint64, Uint64, Uint64, Pointer<Pointer<Uint8>>, Pointer<Size>);
typedef _StreamReadDart = int Function(
    int, int, int, Pointer<Pointer<Uint8>>, Pointer<Size>);
typedef _StreamCloseC = Int32 Function(Uint64);
typedef _StreamCloseDart = int Function(int);

final class FocNative {
  FocNative._(DynamicLibrary lib)
      : _abiVersion =
            lib.lookupFunction<Int32 Function(), int Function()>('foc_abi_version'),
        _cacheNew = lib.lookupFunction<_CacheNewC, _CacheNewDart>('foc_cache_new'),
        _cacheGetEx =
            lib.lookupFunction<_GetExC, _GetExDart>('foc_cache_get_ex'),
        _cacheFree = lib.lookupFunction<_HandleC, _HandleDart>('foc_cache_free'),
        _serverNew =
            lib.lookupFunction<_ServerNewC, _ServerNewDart>('foc_media_server_new'),
        _publishEx = lib.lookupFunction<_PublishExC, _PublishExDart>(
            'foc_media_publish_piece_ex'),
        _publishFee = lib.lookupFunction<_PublishFeeC, _PublishFeeDart>(
            'foc_media_publish_fee_piece'),
        _withdraw =
            lib.lookupFunction<_WithdrawC, _WithdrawDart>('foc_media_withdraw'),
        _streamOpenPiece = lib.lookupFunction<_StreamOpenPieceC,
            _StreamOpenPieceDart>('foc_stream_open_piece'),
        _streamOpenIpfs = lib.lookupFunction<_StreamOpenIpfsC,
            _StreamOpenIpfsDart>('foc_stream_open_ipfs'),
        _streamLength = lib
            .lookupFunction<_StreamLengthC, _StreamLengthDart>('foc_stream_length'),
        _streamRead =
            lib.lookupFunction<_StreamReadC, _StreamReadDart>('foc_stream_read'),
        _streamClose = lib
            .lookupFunction<_StreamCloseC, _StreamCloseDart>('foc_stream_close'),
        _serverFree =
            lib.lookupFunction<_HandleC, _HandleDart>('foc_media_server_free'),
        _freeBytes = lib.lookupFunction<Void Function(Pointer<Uint8>, Size),
            void Function(Pointer<Uint8>, int)>('foc_free_bytes'),
        _lastError =
            lib.lookupFunction<Pointer<Utf8> Function(), Pointer<Utf8> Function()>(
                'foc_last_error');

  static FocNative? _instance;
  static bool _tried = false;

  /// Opens the foc engine, or returns null when `libhaven_native.so` is
  /// missing or predates it. Never throws: Mode A must survive an old library.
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
  final _GetExDart _cacheGetEx;
  final _HandleDart _cacheFree;
  final _ServerNewDart _serverNew;
  final _PublishExDart _publishEx;
  final _PublishFeeDart _publishFee;
  final _WithdrawDart _withdraw;
  final _StreamOpenPieceDart _streamOpenPiece;
  final _StreamOpenIpfsDart _streamOpenIpfs;
  final _StreamLengthDart _streamLength;
  final _StreamReadDart _streamRead;
  final _StreamCloseDart _streamClose;
  final _HandleDart _serverFree;
  final void Function(Pointer<Uint8>, int) _freeBytes;
  final Pointer<Utf8> Function() _lastError;

  String get _error {
    final pointer = _lastError();
    return pointer == nullptr ? 'foc call failed' : pointer.toDartString();
  }

  void _check(int status) {
    if (status < 0) throw NativeFailure(_error);
  }

  /// Creates a cache rooted at [cacheDir] (Mode A retrieval, native engine).
  FocCache createCache(String cacheDir, {bool smartTv = false}) {
    final dir = cacheDir.toNativeUtf8();
    try {
      final handle = _cacheNew(dir, smartTv ? 1 : 0);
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

/// A native retrieval cache. Pieces are verified (PieceCIDv2) before return.
final class FocCache {
  FocCache._(this._native, this._handle);

  final FocNative _native;
  final int _handle;
  bool _closed = false;

  /// Fetches [pieceCid] (local-first). [providerServiceUrls] skips on-chain
  /// discovery when given; [calibration] selects the Filecoin testnet.
  Uint8List get(
    String pieceCid, {
    int size = 0,
    bool calibration = false,
    List<String> providerServiceUrls = const [],
  }) {
    if (_closed) throw StateError('FocCache is closed');
    final cid = pieceCid.toNativeUtf8();
    final urls = providerServiceUrls.isEmpty
        ? nullptr.cast<Utf8>()
        : providerServiceUrls.join(',').toNativeUtf8();
    final out = calloc<Pointer<Uint8>>();
    final outLen = calloc<Size>();
    try {
      _native._check(_native._cacheGetEx(
        _handle,
        cid,
        size,
        calibration ? 1 : 0,
        urls,
        out,
        outLen,
      ));
      return _native._takeBytes(out, outLen);
    } finally {
      calloc.free(cid);
      if (urls != nullptr) calloc.free(urls);
      calloc.free(out);
      calloc.free(outLen);
    }
  }

  /// Opens a streaming reader for [pieceCid]: multi-SP ranged reads in a
  /// bounded RAM window (with a small sealed-block disk spill), never a
  /// whole-piece download and never the FilBeam CDN. Empty
  /// [providerServiceUrls] means Rust discovers and probes SPs on-chain.
  FocStream openPieceStream(
    String pieceCid, {
    int size = 0,
    bool calibration = false,
    List<String> providerServiceUrls = const [],
  }) {
    if (_closed) throw StateError('FocCache is closed');
    final cid = pieceCid.toNativeUtf8();
    final urls = providerServiceUrls.isEmpty
        ? nullptr.cast<Utf8>()
        : providerServiceUrls.join(',').toNativeUtf8();
    try {
      final handle =
          _native._streamOpenPiece(_handle, cid, size, calibration ? 1 : 0, urls);
      if (handle == 0) throw NativeFailure(_native._error);
      return FocStream._(_native, handle);
    } finally {
      calloc.free(cid);
      if (urls != nullptr) calloc.free(urls);
    }
  }

  /// Opens a streaming reader for a clear `/ipfs/{rootCid}` object served by
  /// the SPs (not a public gateway). [raw] requests `?format=raw`.
  FocStream openIpfsStream(
    String rootCid, {
    bool raw = false,
    bool calibration = false,
    List<String> providerServiceUrls = const [],
  }) {
    if (_closed) throw StateError('FocCache is closed');
    final cid = rootCid.toNativeUtf8();
    final urls = providerServiceUrls.isEmpty
        ? nullptr.cast<Utf8>()
        : providerServiceUrls.join(',').toNativeUtf8();
    try {
      final handle = _native._streamOpenIpfs(
          _handle, cid, raw ? 1 : 0, calibration ? 1 : 0, urls);
      if (handle == 0) throw NativeFailure(_native._error);
      return FocStream._(_native, handle);
    } finally {
      calloc.free(cid);
      if (urls != nullptr) calloc.free(urls);
    }
  }

  /// Starts the Mode B loopback media server bound to this cache.
  FocMediaServer startMediaServer() {
    if (_closed) throw StateError('FocCache is closed');
    final handle = _native._serverNew(_handle);
    if (handle == 0) throw NativeFailure(_native._error);
    return FocMediaServer._(_native, handle);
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

/// Native Mode B media server: publishes pieces / FEE content for the player.
final class FocMediaServer {
  FocMediaServer._(this._native, this._handle);

  final FocNative _native;
  final int _handle;
  bool _closed = false;

  /// Publishes [pieceCid] and returns its `http://127.0.0.1/.../media.<ext>`
  /// URL. Retrieval and (PieceCIDv2) verification happen per request.
  String publishPiece(
    int file,
    String pieceCid, {
    String mime = 'video/mp4',
    int size = 0,
    bool calibration = false,
    List<String> providerServiceUrls = const [],
  }) {
    if (_closed) throw StateError('FocMediaServer is closed');
    final cid = pieceCid.toNativeUtf8();
    final mimeNative = mime.toNativeUtf8();
    final urls = providerServiceUrls.isEmpty
        ? nullptr.cast<Utf8>()
        : providerServiceUrls.join(',').toNativeUtf8();
    final out = calloc<Pointer<Uint8>>();
    final outLen = calloc<Size>();
    try {
      _native._check(_native._publishEx(
        _handle,
        file,
        cid,
        size,
        calibration ? 1 : 0,
        urls,
        mimeNative,
        out,
        outLen,
      ));
      return String.fromCharCodes(_native._takeBytes(out, outLen));
    } finally {
      calloc.free(cid);
      calloc.free(mimeNative);
      if (urls != nullptr) calloc.free(urls);
      calloc.free(out);
      calloc.free(outLen);
    }
  }

  /// Publishes an FEE-encrypted piece; the player receives plaintext.
  /// [key] is the 32-byte content key (or KEK for multi-recipient envelopes).
  String publishFeePiece(
    int file,
    String pieceCid, {
    required Uint8List key,
    String mime = 'video/mp4',
  }) {
    if (_closed) throw StateError('FocMediaServer is closed');
    if (key.length != 32) {
      throw ArgumentError.value(key.length, 'key', 'must be 32 bytes');
    }
    final cid = pieceCid.toNativeUtf8();
    final mimeNative = mime.toNativeUtf8();
    final keyNative = calloc<Uint8>(32);
    keyNative.asTypedList(32).setAll(0, key);
    final out = calloc<Pointer<Uint8>>();
    final outLen = calloc<Size>();
    try {
      _native._check(_native._publishFee(
        _handle,
        file,
        cid,
        mimeNative,
        keyNative,
        out,
        outLen,
      ));
      return String.fromCharCodes(_native._takeBytes(out, outLen));
    } finally {
      calloc.free(cid);
      calloc.free(mimeNative);
      keyNative.asTypedList(32).fillRange(0, 32, 0);
      calloc.free(keyNative);
      calloc.free(out);
      calloc.free(outLen);
    }
  }

  void withdraw(int file) {
    if (_closed) return;
    _native._withdraw(_handle, file);
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _native._serverFree(_handle);
  }
}
