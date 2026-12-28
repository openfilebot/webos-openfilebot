import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:haven_native/foc_native.dart';
import 'package:haven_native/haven_native.dart';
import 'package:haven_native/pdfium.dart';

import '../core/bytes.dart';
import '../core/debug_log.dart';
import '../core/errors.dart';
import 'audio_tag.dart';
import 'byte_source.dart';
import 'file_locator.dart';
import 'stream_buffer.dart' show BufferStatus;

/// What the app asks for. Each request gets exactly one [WorkerReply].
sealed class WorkerRequest {
  const WorkerRequest(this.id, this.file);

  final int id;
  final int file;
}

/// Finds the file and reads its layout. Replies whether it needs a key: `bool`.
final class PrepareFile extends WorkerRequest {
  const PrepareFile(super.id, super.file, this.locator);
  final FileLocator locator;
}

/// Replies with nothing.
final class UnlockFile extends WorkerRequest {
  const UnlockFile(super.id, super.file, this.key);
  final Uint8List key;
}

/// Replies with the address for a player: `Uri`.
final class ServeFile extends WorkerRequest {
  const ServeFile(super.id, super.file);
}

/// Replies with the whole file: `TransferableTypedData`.
final class ReadFile extends WorkerRequest {
  const ReadFile(super.id, super.file, this.limit);
  final int limit;
}

/// Replies with an [AudioTag].
final class ReadAudioTag extends WorkerRequest {
  const ReadAudioTag(super.id, super.file);
}

/// Replies with page sizes: `List<PdfPageSize>`.
final class OpenPdf extends WorkerRequest {
  const OpenPdf(super.id, super.file, this.limit);
  final int limit;
}

/// Replies with a [DrawnPage].
final class DrawPdfPage extends WorkerRequest {
  const DrawPdfPage(super.id, super.file, this.page, this.width);
  final int page;
  final int width;
}

/// Replies with why serving last failed: `HavenException?`.
final class AskTrouble extends WorkerRequest {
  const AskTrouble(super.id, super.file);
}

/// Replies with the current read-ahead window: `BufferStatus?`.
final class AskBuffer extends WorkerRequest {
  const AskBuffer(super.id, super.file);
}

/// Ensures bytes at [offset] (or the current cursor) are buffered in memory: `BufferStatus`.
final class WarmupFile extends WorkerRequest {
  const WarmupFile(super.id, super.file, {this.offset, this.minBytes = 512 * 1024});
  final int? offset;
  final int minBytes;
}

/// Replies with nothing.
final class CloseFile extends WorkerRequest {
  const CloseFile(super.id, super.file);
}

typedef DrawnPage = ({int width, int height, TransferableTypedData bgra});

final class WorkerReply {
  const WorkerReply(this.id, {this.value, this.error});

  final int id;
  final Object? value;
  final HavenException? error;
}

/// Entry point of the content isolate: thin non-blocking control plane over the native Rust
/// `foc-local-first-rs` engine (plus PDFium page rendering).
///
/// Video/audio HTTP Range streaming, CAR/FBL framing, FEE AES-256-GCM decryption, and paced
/// sealed-block prefetching all execute natively on Rust's Tokio runtime; potentially slow
/// control calls (`PrepareFile`, `UnlockFile`, `WarmupFile`, `ReadFile`) run via `Isolate.run`
/// so `AskBuffer`, `AskTrouble`, and `CloseFile` cancellation never block even for 1 ms.
Future<void> contentWorker(SendPort toApp) async {
  final worker = _ContentWorker();
  final commands = ReceivePort();
  toApp.send(commands.sendPort);
  await for (final message in commands) {
    if (message is! WorkerRequest) continue;
    unawaited(worker.answer(message).then(toApp.send));
  }
}

HavenErrorCode _mapFocErrorCode(FocErrorCode code) => switch (code) {
      FocErrorCode.network => HavenErrorCode.network,
      FocErrorCode.rateLimited => HavenErrorCode.rateLimited,
      FocErrorCode.badResponse || FocErrorCode.none => HavenErrorCode.badResponse,
      FocErrorCode.keyRejected => HavenErrorCode.keyRejected,
      FocErrorCode.pieceUnavailable => HavenErrorCode.pieceUnavailable,
      FocErrorCode.decryptFailed => HavenErrorCode.decryptFailed,
      FocErrorCode.unsupportedFormat => HavenErrorCode.unsupportedFormat,
      FocErrorCode.cancelled => HavenErrorCode.cancelled,
    };

final class _ContentWorker {
  final _files = <int, _OpenFile>{};

  /// One native foc cache for the worker's life (created on first use with the smart-TV profile).
  FocCache? _focCache;

  FocCache _foc(String cacheDir) {
    final existing = _focCache;
    if (existing != null) return existing;
    final native = FocNative.tryOpen();
    if (native == null) {
      throw const HavenException(
        HavenErrorCode.nativeLibraryMissing,
        'This build of the native library has no foc streaming engine',
      );
    }
    return _focCache = native.createCache(cacheDir);
  }

  Future<WorkerReply> answer(WorkerRequest request) async {
    try {
      return WorkerReply(request.id, value: await _run(request));
    } on HavenException catch (error) {
      unawaited(DebugLog.line(
          'worker ${request.runtimeType} file=${request.file}: ${error.code} ${error.detail}'));
      return WorkerReply(request.id,
          error: HavenException(error.code, error.detail, retryAt: error.retryAt));
    } on FocNativeFailure catch (error) {
      final code = _mapFocErrorCode(error.code);
      unawaited(DebugLog.line(
          'worker ${request.runtimeType} file=${request.file}: foc ${error.code} ${error.message}'));
      return WorkerReply(request.id, error: HavenException(code, error.message));
    } on NativeFailure catch (error) {
      unawaited(DebugLog.line(
          'worker ${request.runtimeType} file=${request.file}: native ${error.message}'));
      return WorkerReply(request.id,
          error: HavenException(HavenErrorCode.unsupportedFormat, error.message));
    } on Object catch (error) {
      unawaited(DebugLog.line(
          'worker ${request.runtimeType} file=${request.file}: ${error.runtimeType} $error'));
      return WorkerReply(request.id,
          error: HavenException(HavenErrorCode.badResponse, 'Unexpected ${error.runtimeType}'));
    }
  }

  Future<Object?> _run(WorkerRequest request) async {
    if (request is PrepareFile) return _prepare(request);
    if (request is CloseFile) {
      _files.remove(request.file)?.close();
      return null;
    }
    final file = _files[request.file];
    if (file == null || file.isClosed) {
      throw const HavenException(HavenErrorCode.cancelled, 'The file was closed');
    }
    switch (request) {
      case PrepareFile() || CloseFile():
        return null;
      case UnlockFile(:final key):
        file.ensurePrepared();
        final handle = file.nativeHandle;
        final keyData = TransferableTypedData.fromList([key]);
        wipe(key);
        await Isolate.run(() => FocNative.unlockFile(handle, keyData));
        if (file.isClosed) {
          throw const HavenException(HavenErrorCode.cancelled, 'The file was closed');
        }
        file.needsKey = false;
        return null;
      case ServeFile():
        file.ensureReadable();
        final url = file.native.serveFile(file.nativeHandle);
        unawaited(DebugLog.line('serve file=${request.file} -> $url'));
        return url;
      case ReadFile(:final limit):
        return file.readWholeTransferable(limit);
      case ReadAudioTag():
        file.ensureReadable();
        return AudioTag.read(_NativeFileByteSource(file));
      case OpenPdf(:final limit):
        final data = await file.readWholeTransferable(limit);
        if (file.isClosed) {
          throw const HavenException(HavenErrorCode.cancelled, 'The file was closed');
        }
        file.pdf ??= PdfDocument.open(data.materialize().asUint8List());
        return file.pdf!.pages;
      case DrawPdfPage(:final page, :final width):
        final pdf = file.pdf;
        if (pdf == null) {
          throw const HavenException(HavenErrorCode.badResponse, 'The PDF is not open');
        }
        final drawn = pdf.render(page, width);
        return (
          width: drawn.width,
          height: drawn.height,
          bgra: TransferableTypedData.fromList([drawn.bgra]),
        );
      case AskTrouble():
        if (!file.prepared || file.isClosed) return null;
        final trouble = file.native.trouble(file.nativeHandle);
        return trouble == null
            ? null
            : HavenException(_mapFocErrorCode(trouble.code), trouble.detail);
      case AskBuffer():
        if (!file.prepared || file.needsKey || file.isClosed) return null;
        return file.native.bufferStatus(file.nativeHandle);
      case WarmupFile(:final offset, :final minBytes):
        file.ensureReadable();
        final handle = file.nativeHandle;
        final status = await Isolate.run(
          () => FocNative.warmupFile(handle, offset: offset, minBytes: minBytes),
        );
        if (file.isClosed) {
          throw const HavenException(HavenErrorCode.cancelled, 'The file was closed');
        }
        unawaited(DebugLog.line(
            'warmup file=${request.file} offset=$offset -> ahead=${status.bufferedAhead} end=${status.bufferedEnd}/${status.length}'));
        return status;
    }
  }

  Future<bool> _prepare(PrepareFile request) async {
    final locator = request.locator;
    final foc = _foc(locator.focCacheDir);
    final nativeHandle = foc.reserveFile();
    final file = _files[request.file] = _OpenFile(foc.native, nativeHandle);
    unawaited(DebugLog.line(
        'prepare file=${request.file} piece=${locator.pieceCid} size=${locator.sizeBytes} sealed=${locator.isSealed}'));
    try {
      final pieceCid = locator.pieceCid;
      final size = locator.sizeBytes ?? 0;
      final calibration = locator.calibration;
      final isSealed = locator.isSealed;
      final mime = locator.mime;
      final needsKey = await Isolate.run(
        () => FocNative.prepareReservedFile(
          fileHandle: nativeHandle,
          pieceCid: pieceCid,
          size: size,
          calibration: calibration,
          isSealed: isSealed,
          mime: mime,
        ),
      );
      if (file.isClosed) {
        throw const HavenException(HavenErrorCode.cancelled, 'Closed while opening');
      }
      file.prepared = true;
      file.needsKey = needsKey;
      unawaited(DebugLog.line('prepare file=${request.file} done sealed=$needsKey'));
      return needsKey;
    } on Object {
      _files.remove(request.file);
      file.close();
      rethrow;
    }
  }
}

final class _OpenFile {
  _OpenFile(this.native, this.nativeHandle);

  final FocNative native;
  final int nativeHandle;
  PdfDocument? pdf;
  bool prepared = false;
  bool needsKey = false;
  bool isClosed = false;

  void ensurePrepared() {
    if (isClosed) throw const HavenException(HavenErrorCode.cancelled, 'The file was closed');
    if (!prepared) {
      throw const HavenException(HavenErrorCode.badResponse, 'The file is still opening');
    }
  }

  void ensureReadable() {
    ensurePrepared();
    if (needsKey) throw const HavenException(HavenErrorCode.keyRejected, 'Still locked');
  }

  Future<TransferableTypedData> readWholeTransferable(int limit) async {
    ensureReadable();
    final length = native.fileLength(nativeHandle);
    if (length > limit) {
      throw HavenException(
        HavenErrorCode.unsupportedFormat,
        'The file is ${length >> 20} MB, more than this TV can hold at once',
      );
    }
    final handle = nativeHandle;
    final data = await Isolate.run(() => FocNative.readFileRange(handle, 0, length));
    if (isClosed) throw const HavenException(HavenErrorCode.cancelled, 'The file was closed');
    return data;
  }

  void close() {
    if (isClosed) return;
    isClosed = true;
    pdf?.close();
    native.closeFile(nativeHandle);
  }
}

/// Thin range adapter for [AudioTag.read], fetching only the ID3 header/frames at byte 0.
final class _NativeFileByteSource implements ByteSource {
  _NativeFileByteSource(this._file);

  final _OpenFile _file;

  @override
  Future<int> length() async {
    _file.ensureReadable();
    return _file.native.fileLength(_file.nativeHandle);
  }

  @override
  Future<Uint8List> read(int offset, int count) async {
    final total = await length();
    checkRange(offset, count, total);
    if (count == 0) return Uint8List(0);
    final handle = _file.nativeHandle;
    final data = await Isolate.run(() => FocNative.readFileRange(handle, offset, count));
    return data.materialize().asUint8List();
  }

  @override
  void close() {}
}
