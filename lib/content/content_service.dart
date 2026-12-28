import 'dart:async';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:haven_native/pdfium.dart' show PdfPageSize;

import '../core/errors.dart';
import '../domain/media_item.dart';
import 'audio_tag.dart';
import 'content_worker.dart';
import 'file_locator.dart';
import 'stream_buffer.dart';

export 'stream_buffer.dart' show BufferStatus;

/// Opens files through the content isolate, starting it on first use and again if it stops.
interface class ContentService {
  ContentService(this._focCacheDir);

  /// Folder for the native foc engine's small caches. Provider discovery
  /// and streaming happen inside Rust; Dart names no storage host at all.
  final String _focCacheDir;
  final _waiting = <int, Completer<Object?>>{};
  Future<SendPort>? _worker;
  int _lastId = 0;

  /// Finds [item]'s bytes and reads their layout. Nothing is unlocked yet, so a file that cannot be
  /// fetched is discovered before anyone is asked to sign.
  Future<ContentFile> prepare(MediaItem item) async {
    if (!item.hasBytes) {
      throw const HavenException(HavenErrorCode.pieceUnavailable, 'The index names no file');
    }
    final file = ContentFile._(this, ++_lastId, item);
    final locator = FileLocator(
      network: item.network,
      focCacheDir: _focCacheDir,
      mime: item.mime ?? 'application/octet-stream',
      isSealed: item.isSealed,
      pieceCid: item.pieceCid,
      rootCid: item.rootCid,
      sizeBytes: item.sizeBytes,
    );
    file._needsKey = await _ask<bool>((id) => PrepareFile(id, file._file, locator));
    return file;
  }

  Future<T> _ask<T>(WorkerRequest Function(int id) request) async {
    final id = ++_lastId;
    final reply = Completer<Object?>();
    _waiting[id] = reply;
    try {
      (await (_worker ??= _start())).send(request(id));
      return await reply.future as T;
    } finally {
      _waiting.remove(id);
    }
  }

  Future<SendPort> _start() async {
    final replies = ReceivePort();
    final commands = Completer<SendPort>();
    replies.listen((message) {
      switch (message) {
        case SendPort():
          commands.complete(message);
        case WorkerReply(:final id, :final value, :final error):
          final waiting = _waiting[id];
          if (waiting == null || waiting.isCompleted) return;
          error == null ? waiting.complete(value) : waiting.completeError(error);
        case null: // The isolate ended.
          replies.close();
          _worker = null;
          const ended = HavenException(HavenErrorCode.badResponse, 'The file reader stopped');
          if (!commands.isCompleted) commands.completeError(ended);
          for (final waiting in _waiting.values.toList()) {
            if (!waiting.isCompleted) waiting.completeError(ended);
          }
      }
    });
    await Isolate.spawn(contentWorker, replies.sendPort,
        onExit: replies.sendPort, errorsAreFatal: false, debugName: 'content');
    return commands.future;
  }
}

/// A file that has been found. [close] must be called when finished.
interface class ContentFile {
  ContentFile._(this._service, this._file, this.item);

  final ContentService _service;
  final int _file;
  final MediaItem item;
  bool _needsKey = false;
  bool _closed = false;

  bool get needsKey => _needsKey;

  Future<void> unlock(Uint8List key) async {
    await _service._ask<void>((id) => UnlockFile(id, _file, key));
    _needsKey = false;
  }

  /// An address on this TV for its player.
  Future<Uri> serve() => _service._ask((id) => ServeFile(id, _file));

  Future<Uint8List> readWhole({required int limit}) async {
    final data = await _service._ask<TransferableTypedData>((id) => ReadFile(id, _file, limit));
    return data.materialize().asUint8List();
  }

  Future<AudioTag> audioTag() => _service._ask((id) => ReadAudioTag(id, _file));

  Future<List<PdfPageSize>> openPdf({required int limit}) =>
      _service._ask((id) => OpenPdf(id, _file, limit));

  Future<({int width, int height, Uint8List bgra})> drawPdfPage(int page, {required int width}) async {
    final drawn = await _service._ask<DrawnPage>((id) => DrawPdfPage(id, _file, page, width));
    return (
      width: drawn.width,
      height: drawn.height,
      bgra: drawn.bgra.materialize().asUint8List(),
    );
  }

  /// Why the player stopped, when the reason is on our side of it.
  Future<HavenException?> trouble() => _service._ask((id) => AskTrouble(id, _file));

  /// How far ahead of the stream cursor bytes are already buffered in memory.
  Future<BufferStatus?> bufferStatus() => _service._ask((id) => AskBuffer(id, _file));

  /// Pre-fills at least [minBytes] at [offset] (or the current cursor) before starting or
  /// resuming playback.
  Future<BufferStatus> warmup({int? offset, int minBytes = 512 * 1024}) =>
      _service._ask((id) => WarmupFile(id, _file, offset: offset, minBytes: minBytes));

  void close() {
    if (_closed) return;
    _closed = true;
    _service._ask<void>((id) => CloseFile(id, _file)).ignore();
  }
}
