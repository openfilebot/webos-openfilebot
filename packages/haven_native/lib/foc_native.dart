/// Dart side of the foc-local-first-rs C ABI (`foc_*` symbols inside
/// `libhaven_native.so`, vendored via `rust/vendor/`).
///
/// Primary TV architecture (Unified Native Data-Plane):
/// - CARv1 (single raw + UnixFS `dag-pb`), FBL multi-piece trees, FEE
///   AES-256-GCM chunk decryption, two-zone paced sealed-block prefetching
///   (Hot RAM + Direct-to-Spill flash), and the `127.0.0.1` HTTP `Range`
///   loopback `MediaServer` all run natively on a single shared Rust Tokio
///   runtime — completely off every Dart isolate.
/// - Fast O(1) control calls (`reserveFile`, `serveFile`, `bufferStatus`,
///   `trouble`, `fileLength`, `closeFile`) run directly in microseconds
///   without blocking any event loop.
/// - Network-bound calls (`prepareReservedFile`, `unlockFile`, `warmupFile`,
///   `readFileRange`) accept plain integer `fileHandle`s so callers run them
///   in `Isolate.run(...)` while `closeFile(fileHandle)` remains able to
///   cancel them instantaneously from the control isolate.
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

import 'haven_native.dart' show NativeFailure;

/// Mirrors `foc_cache::media::MediaErrorCode` (`repr(i32)`).
enum FocErrorCode {
  none(0),
  network(1),
  rateLimited(2),
  badResponse(3),
  keyRejected(4),
  pieceUnavailable(5),
  decryptFailed(6),
  unsupportedFormat(7),
  cancelled(8);

  const FocErrorCode(this.raw);
  final int raw;

  static FocErrorCode fromRaw(int raw) => switch (raw) {
    0 => FocErrorCode.none,
    1 => FocErrorCode.network,
    2 => FocErrorCode.rateLimited,
    3 => FocErrorCode.badResponse,
    4 => FocErrorCode.keyRejected,
    5 => FocErrorCode.pieceUnavailable,
    6 => FocErrorCode.decryptFailed,
    7 => FocErrorCode.unsupportedFormat,
    8 => FocErrorCode.cancelled,
    _ => FocErrorCode.badResponse,
  };
}

/// Structured failure carrying both the native `FocErrorCode` and detail text.
final class FocNativeFailure extends NativeFailure {
  const FocNativeFailure(this.code, super.message);

  final FocErrorCode code;

  @override
  String toString() => 'FocNativeFailure(${code.name}): $message';
}

typedef FocBufferStatus = ({
  int length,
  int cursor,
  int bufferedEnd,
  int bufferedAhead,
});

typedef FocTrouble = ({FocErrorCode code, String detail});

typedef _CacheNewC = Uint64 Function(Pointer<Utf8>, Int32);
typedef _CacheNewDart = int Function(Pointer<Utf8>, int);
typedef _CacheSpillC = Uint64 Function(Uint64);
typedef _CacheSpillDart = int Function(int);
typedef _HandleC = Int32 Function(Uint64);
typedef _HandleDart = int Function(int);
typedef _ReserveC = Uint64 Function(Uint64);
typedef _ReserveDart = int Function(int);

typedef _FilePrepareC =
    Int32 Function(
      Uint64,
      Pointer<Utf8>,
      Uint64,
      Uint32,
      Int32,
      Pointer<Utf8>,
      Pointer<Utf8>,
      Pointer<Int32>,
    );
typedef _FilePrepareDart =
    int Function(
      int,
      Pointer<Utf8>,
      int,
      int,
      int,
      Pointer<Utf8>,
      Pointer<Utf8>,
      Pointer<Int32>,
    );

typedef _FileUnlockC = Int32 Function(Uint64, Pointer<Uint8>, Size);
typedef _FileUnlockDart = int Function(int, Pointer<Uint8>, int);

typedef _FileServeC =
    Int32 Function(Uint64, Pointer<Pointer<Uint8>>, Pointer<Size>);
typedef _FileServeDart =
    int Function(int, Pointer<Pointer<Uint8>>, Pointer<Size>);

typedef _FileWarmupC =
    Int32 Function(
      Uint64,
      Int32,
      Uint64,
      Uint64,
      Pointer<Uint64>,
      Pointer<Uint64>,
      Pointer<Uint64>,
      Pointer<Uint64>,
    );
typedef _FileWarmupDart =
    int Function(
      int,
      int,
      int,
      int,
      Pointer<Uint64>,
      Pointer<Uint64>,
      Pointer<Uint64>,
      Pointer<Uint64>,
    );

typedef _FileBufferStatusC =
    Int32 Function(
      Uint64,
      Pointer<Uint64>,
      Pointer<Uint64>,
      Pointer<Uint64>,
      Pointer<Uint64>,
    );
typedef _FileBufferStatusDart =
    int Function(
      int,
      Pointer<Uint64>,
      Pointer<Uint64>,
      Pointer<Uint64>,
      Pointer<Uint64>,
    );

typedef _FileTroubleC =
    Int32 Function(
      Uint64,
      Pointer<Int32>,
      Pointer<Pointer<Uint8>>,
      Pointer<Size>,
    );
typedef _FileTroubleDart =
    int Function(int, Pointer<Int32>, Pointer<Pointer<Uint8>>, Pointer<Size>);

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
      _fileReserve = lib.lookupFunction<_ReserveC, _ReserveDart>(
        'foc_file_reserve',
      ),
      _filePrepare = lib.lookupFunction<_FilePrepareC, _FilePrepareDart>(
        'foc_file_prepare',
      ),
      _fileUnlock = lib.lookupFunction<_FileUnlockC, _FileUnlockDart>(
        'foc_file_unlock',
      ),
      _fileServe = lib.lookupFunction<_FileServeC, _FileServeDart>(
        'foc_file_serve',
      ),
      _fileWarmup = lib.lookupFunction<_FileWarmupC, _FileWarmupDart>(
        'foc_file_warmup',
      ),
      _fileBufferStatus = lib
          .lookupFunction<_FileBufferStatusC, _FileBufferStatusDart>(
            'foc_file_buffer_status',
          ),
      _fileTrouble = lib.lookupFunction<_FileTroubleC, _FileTroubleDart>(
        'foc_file_trouble',
      ),
      _fileLength = lib.lookupFunction<_StreamLengthC, _StreamLengthDart>(
        'foc_file_length',
      ),
      _fileRead = lib.lookupFunction<_StreamReadC, _StreamReadDart>(
        'foc_file_read',
      ),
      _fileClose = lib.lookupFunction<_HandleC, _HandleDart>('foc_file_close'),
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
          ),
      _lastErrorCode = lib.lookupFunction<Int32 Function(), int Function()>(
        'foc_last_error_code',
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
      final native = FocNative._(lib);
      if (native._abiVersion() != 1) return null;
      return _instance = native;
    } catch (_) {
      return null;
    }
  }

  static FocNative get _openOrThrow {
    final n = tryOpen();
    if (n == null) {
      throw const FocNativeFailure(
        FocErrorCode.badResponse,
        'libhaven_native.so foc engine unavailable',
      );
    }
    return n;
  }

  final int Function() _abiVersion;
  final _CacheNewDart _cacheNew;
  final _HandleDart _cacheFree;
  final _CacheSpillDart _cacheSpillBytes;
  final _ReserveDart _fileReserve;
  final _FilePrepareDart _filePrepare;
  final _FileUnlockDart _fileUnlock;
  final _FileServeDart _fileServe;
  final _FileWarmupDart _fileWarmup;
  final _FileBufferStatusDart _fileBufferStatus;
  final _FileTroubleDart _fileTrouble;
  final _StreamLengthDart _fileLength;
  final _StreamReadDart _fileRead;
  final _HandleDart _fileClose;
  final _StreamOpenPieceDart _streamOpenPiece;
  final _StreamLengthDart _streamLength;
  final _StreamReadDart _streamRead;
  final _StreamCloseDart _streamClose;
  final void Function(Pointer<Uint8>, int) _freeBytes;
  final Pointer<Utf8> Function() _lastError;
  final int Function() _lastErrorCode;

  String get _error {
    final pointer = _lastError();
    return pointer == nullptr ? 'foc call failed' : pointer.toDartString();
  }

  FocNativeFailure get _codedError =>
      FocNativeFailure(FocErrorCode.fromRaw(_lastErrorCode()), _error);

  void _check(int status) {
    if (status < 0) throw NativeFailure(_error);
  }

  void _checkCoded(int status) {
    if (status < 0) throw _codedError;
  }

  /// Creates a cache rooted at [cacheDir] with the smart-TV profile.
  FocCache createCache(String cacheDir) {
    final dir = cacheDir.toNativeUtf8();
    try {
      final handle = _cacheNew(dir, 1);
      if (handle == 0) throw _codedError;
      return FocCache._(this, handle);
    } finally {
      calloc.free(dir);
    }
  }

  // ---- Isolate-safe file session operations (accept plain `int fileHandle`) ----

  int reserveFile(int cacheHandle) {
    final fh = _fileReserve(cacheHandle);
    if (fh == 0) throw _codedError;
    return fh;
  }

  static bool prepareReservedFile({
    required int fileHandle,
    required String pieceCid,
    required int size,
    required bool calibration,
    required bool isSealed,
    required String mime,
  }) {
    final n = _openOrThrow;
    final cidPtr = pieceCid.toNativeUtf8();
    final mimePtr = mime.toNativeUtf8();
    final needsKeyPtr = calloc<Int32>();
    try {
      n._checkCoded(
        n._filePrepare(
          fileHandle,
          cidPtr,
          size,
          calibration ? 1 : 0,
          isSealed ? 1 : 0,
          mimePtr,
          nullptr.cast<Utf8>(),
          needsKeyPtr,
        ),
      );
      return needsKeyPtr.value != 0;
    } finally {
      calloc.free(cidPtr);
      calloc.free(mimePtr);
      calloc.free(needsKeyPtr);
    }
  }

  static void unlockFile(int fileHandle, TransferableTypedData keyData) {
    final n = _openOrThrow;
    final key = keyData.materialize().asUint8List();
    final ptr = calloc<Uint8>(key.isEmpty ? 1 : key.length);
    try {
      if (key.isNotEmpty) {
        ptr.asTypedList(key.length).setAll(0, key);
      }
      n._checkCoded(n._fileUnlock(fileHandle, ptr, key.length));
    } finally {
      if (key.isNotEmpty) {
        ptr.asTypedList(key.length).fillRange(0, key.length, 0);
        key.fillRange(0, key.length, 0);
      }
      calloc.free(ptr);
    }
  }

  Uri serveFile(int fileHandle) {
    final out = calloc<Pointer<Uint8>>();
    final outLen = calloc<Size>();
    try {
      _checkCoded(_fileServe(fileHandle, out, outLen));
      final bytes = _takeBytes(out, outLen);
      return Uri.parse(utf8.decode(bytes));
    } finally {
      calloc.free(out);
      calloc.free(outLen);
    }
  }

  static FocBufferStatus warmupFile(
    int fileHandle, {
    int? offset,
    required int minBytes,
  }) {
    final n = _openOrThrow;
    final outLen = calloc<Uint64>();
    final outCur = calloc<Uint64>();
    final outEnd = calloc<Uint64>();
    final outAhead = calloc<Uint64>();
    try {
      n._checkCoded(
        n._fileWarmup(
          fileHandle,
          offset == null ? 0 : 1,
          offset ?? 0,
          minBytes,
          outLen,
          outCur,
          outEnd,
          outAhead,
        ),
      );
      return (
        length: outLen.value,
        cursor: outCur.value,
        bufferedEnd: outEnd.value,
        bufferedAhead: outAhead.value,
      );
    } finally {
      calloc.free(outLen);
      calloc.free(outCur);
      calloc.free(outEnd);
      calloc.free(outAhead);
    }
  }

  FocBufferStatus bufferStatus(int fileHandle) {
    final outLen = calloc<Uint64>();
    final outCur = calloc<Uint64>();
    final outEnd = calloc<Uint64>();
    final outAhead = calloc<Uint64>();
    try {
      _checkCoded(
        _fileBufferStatus(fileHandle, outLen, outCur, outEnd, outAhead),
      );
      return (
        length: outLen.value,
        cursor: outCur.value,
        bufferedEnd: outEnd.value,
        bufferedAhead: outAhead.value,
      );
    } finally {
      calloc.free(outLen);
      calloc.free(outCur);
      calloc.free(outEnd);
      calloc.free(outAhead);
    }
  }

  FocTrouble? trouble(int fileHandle) {
    final outCode = calloc<Int32>();
    final outPtr = calloc<Pointer<Uint8>>();
    final outLen = calloc<Size>();
    try {
      _checkCoded(_fileTrouble(fileHandle, outCode, outPtr, outLen));
      final code = FocErrorCode.fromRaw(outCode.value);
      if (code == FocErrorCode.none) return null;
      final detail = outPtr.value == nullptr
          ? ''
          : utf8.decode(_takeBytes(outPtr, outLen), allowMalformed: true);
      return (code: code, detail: detail);
    } finally {
      calloc.free(outCode);
      calloc.free(outPtr);
      calloc.free(outLen);
    }
  }

  int fileLength(int fileHandle) {
    final out = calloc<Uint64>();
    try {
      _checkCoded(_fileLength(fileHandle, out));
      return out.value;
    } finally {
      calloc.free(out);
    }
  }

  static TransferableTypedData readFileRange(
    int fileHandle,
    int offset,
    int count,
  ) {
    if (count == 0) return TransferableTypedData.fromList([Uint8List(0)]);
    final n = _openOrThrow;
    final out = calloc<Pointer<Uint8>>();
    final outLen = calloc<Size>();
    try {
      n._checkCoded(n._fileRead(fileHandle, offset, count, out, outLen));
      return TransferableTypedData.fromList([n._takeBytes(out, outLen)]);
    } finally {
      calloc.free(out);
      calloc.free(outLen);
    }
  }

  void closeFile(int fileHandle) {
    _fileClose(fileHandle);
  }

  Uint8List _takeBytes(Pointer<Pointer<Uint8>> out, Pointer<Size> outLen) {
    final pointer = out.value;
    final length = outLen.value;
    if (pointer == nullptr) return Uint8List(0);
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

  int get handle => _handle;
  FocNative get native => _native;

  /// This cache's sealed stream-spill budget in bytes.
  int get streamSpillBytes => _closed ? 0 : _native._cacheSpillBytes(_handle);

  /// Reserves a cancellable native file session handle (< 1 µs, non-blocking).
  int reserveFile() {
    if (_closed) throw StateError('FocCache is closed');
    return _native.reserveFile(_handle);
  }

  /// Opens a low-level raw piece streaming reader.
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

/// A native raw piece streaming reader.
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
