import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:haven_native/foc_native.dart';
import 'package:haven_native/haven_native.dart';
import 'package:haven_native/pdfium.dart';

import '../core/bytes.dart';
import '../core/errors.dart';
import 'audio_tag.dart';
import 'byte_source.dart';
import 'car_source.dart';
import 'fbl_source.dart';
import 'fee_source.dart';
import 'file_locator.dart';
import 'foc_source.dart';
import 'media_server.dart';
import 'stream_buffer.dart';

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

/// Entry point of the content isolate: fetching, decrypting, serving and drawing PDF pages.
///
/// It lives apart so that the remote stays responsive while large chunks are being opened.
Future<void> contentWorker(SendPort toApp) async {
  // The server first: if it cannot start, no port is left open and the app hears the isolate end.
  final worker = _ContentWorker(await MediaServer.start());
  final commands = ReceivePort();
  toApp.send(commands.sendPort);
  await for (final message in commands) {
    if (message is! WorkerRequest) continue;
    unawaited(worker.answer(message).then(toApp.send));
  }
}

final class _ContentWorker {
  _ContentWorker(this._server);

  final MediaServer _server;
  final _files = <int, _OpenFile>{};

  /// One native foc cache for the worker's life (created on first use).
  /// Created with the smart-TV profile: no FilBeam CDN, multi-SP streaming,
  /// a bounded RAM window and a sealed-block disk spill — sized from the
  /// TV's free storage — instead of whole files on flash.
  FocCache? _focCache;

  /// The native cache's sealed spill budget, learned when it is created.
  int _spillBytes = 0;

  /// The streamed view of a file: a bounded plaintext window in RAM, with
  /// the pump fetching a long lead past it into the native sealed spill so
  /// slow connections and pauses build up local playback credit. The lead
  /// is capped at three quarters of the spill's budget, so the nearest
  /// prefetched pages are not the first ones the spill evicts.
  StreamBuffer _tvStream(ByteSource source) {
    final spillPages = _spillBytes <= 0
        ? StreamBuffer.tvPrefetchPages
        : (_spillBytes * 3 ~/ 4) ~/ StreamBuffer.defaultPageSize;
    return StreamBuffer(
      source,
      aheadPages: StreamBuffer.tvAheadPages,
      behindPages: StreamBuffer.tvBehindPages,
      parallelPages: StreamBuffer.tvParallelPages,
      prefetchPages: spillPages.clamp(0, StreamBuffer.tvPrefetchPages),
    )..start();
  }

  FocCache _foc(String cacheDir) {
    final existing = _focCache;
    if (existing != null) return existing;
    final native = FocNative.tryOpen();
    if (native == null) {
      throw const HavenException(HavenErrorCode.nativeLibraryMissing,
          'This build of the native library has no foc streaming engine');
    }
    final created = native.createCache(cacheDir);
    _spillBytes = created.streamSpillBytes;
    return _focCache = created;
  }

  Future<WorkerReply> answer(WorkerRequest request) async {
    try {
      return WorkerReply(request.id, value: await _run(request));
    } on HavenException catch (error) {
      // The cause stays here: it may not be something that can be sent between isolates.
      return WorkerReply(request.id,
          error: HavenException(error.code, error.detail, retryAt: error.retryAt));
    } on NativeFailure catch (error) {
      return WorkerReply(request.id,
          error: HavenException(HavenErrorCode.unsupportedFormat, error.message));
    } on Object catch (error) {
      return WorkerReply(request.id,
          error: HavenException(HavenErrorCode.badResponse, 'Unexpected ${error.runtimeType}'));
    }
  }

  Future<Object?> _run(WorkerRequest request) async {
    if (request is PrepareFile) return _prepare(request);
    if (request is CloseFile) {
      _server.withdraw(request.file);
      _files.remove(request.file)?.close();
      return null;
    }
    final file = _files[request.file];
    if (file == null) throw const HavenException(HavenErrorCode.cancelled, 'The file was closed');
    switch (request) {
      case PrepareFile() || CloseFile():
        return null; // Handled above.
      case UnlockFile(:final key):
        final opened = await FeeSource.open(file.source, file.envelope!, key);
        // Opens the first part now, so a wrong key is reported here and not by the player.
        if (await opened.length() > 0) await opened.read(0, 1);
        file.source = opened;
        file.envelope = null;
        wipe(key);
        return null;
      case ServeFile():
        final stream = file.stream ??= _tvStream(file.readable);
        _server.publish(request.file, stream, file.mime);
        return _server.urlOf(request.file);
      case ReadFile(:final limit):
        return TransferableTypedData.fromList([await file.readWhole(limit)]);
      case ReadAudioTag():
        return AudioTag.read(file.stream ?? file.readable);
      case OpenPdf(:final limit):
        file.pdf ??= PdfDocument.open(await file.readWhole(limit));
        return file.pdf!.pages;
      case DrawPdfPage(:final page, :final width):
        final drawn = file.pdf!.render(page, width);
        return (
          width: drawn.width,
          height: drawn.height,
          bgra: TransferableTypedData.fromList([drawn.bgra]),
        );
      case AskTrouble():
        final trouble = _server.troubleWith(request.file);
        return trouble == null ? null : HavenException(trouble.code, trouble.detail);
      case AskBuffer():
        return file.stream?.status;
      case WarmupFile(:final offset, :final minBytes):
        final stream = file.stream ??= _tvStream(file.readable);
        final status = await stream.warmup(offset: offset, minBytes: minBytes);
        _server.clearTrouble(request.file);
        return status;
    }
  }

  Future<bool> _prepare(PrepareFile request) async {
    final locator = request.locator;
    final foc = _foc(locator.focCacheDir);
    // Every piece — the file's own and each FBL leaf — streams from the SPs
    // through the same native source; CAR/FBL/FEE layers sit on top of it.
    ByteSource piece(String cid) => FocByteSource(NativePieceStream(foc.openPieceStream(
          cid,
          size: locator.pieceCid == cid ? (locator.sizeBytes ?? 0) : 0,
          calibration: locator.calibration,
        )));
    var source = piece(locator.pieceCid);
    final file = _files[request.file] = _OpenFile(source, locator.mime);
    try {
      source = file.source = await CarSource.open(source);
      source = file.source = await FblSource.open(source, piece);
      file.envelope = await FeeSource.envelopeOf(source);
    } on Object {
      _files.remove(request.file);
      file.close();
      rethrow;
    }
    if (file.isClosed) throw const HavenException(HavenErrorCode.cancelled, 'Closed while opening');
    if (locator.isSealed != (file.envelope != null)) {
      // Handing sealed bytes to a player, or asking a wallet to sign for a clear file, would both
      // end in a baffling failure later.
      throw HavenException(
          HavenErrorCode.unsupportedFormat,
          locator.isSealed
              ? 'The file is sealed in a way this app cannot read'
              : 'The file is sealed, but the index has no key for it');
    }
    return file.envelope != null;
  }
}

final class _OpenFile {
  _OpenFile(this.source, this.mime);

  ByteSource source;
  final String mime;

  /// Set while the file is still locked.
  FeeEnvelope? envelope;
  StreamBuffer? stream;
  PdfDocument? pdf;
  bool isClosed = false;

  ByteSource get readable {
    if (envelope != null) throw const HavenException(HavenErrorCode.keyRejected, 'Still locked');
    return source;
  }

  Future<Uint8List> readWhole(int limit) async {
    final from = readable;
    final length = await from.length();
    if (length > limit) {
      throw HavenException(HavenErrorCode.unsupportedFormat,
          'The file is ${length >> 20} MB, more than this TV can hold at once');
    }
    return from.read(0, length);
  }

  void close() {
    isClosed = true;
    pdf?.close();
    final buffered = stream;
    if (buffered != null) {
      buffered.close();
    } else {
      source.close();
    }
  }
}
