import 'dart:typed_data';

import 'package:haven_native/foc_native.dart';

import '../core/errors.dart';
import 'byte_source.dart';

/// The native streaming transport behind a [ByteSource]: multi-SP ranged
/// reads from foc-local-first-rs. Abstracted so the pipeline can be tested
/// without the native library.
abstract interface class PieceStream {
  int length();
  Uint8List read(int offset, int count);
  void close();
}

/// Adapts the native [FocStream] to [PieceStream].
final class NativePieceStream implements PieceStream {
  NativePieceStream(this._stream);

  final FocStream _stream;

  @override
  int length() => _stream.length();

  @override
  Uint8List read(int offset, int count) => _stream.read(offset, count);

  @override
  void close() => _stream.close();
}

/// A file's bytes streamed from Filecoin storage providers by the native
/// foc engine. Only the blocks covering each read are fetched (multiplexed
/// across SPs into a bounded RAM window with a sealed-block disk spill
/// sized from the TV's free storage); read-ahead may bank a long lead in
/// that spill, but the whole file is never downloaded as a stored copy,
/// and no CDN is involved.
final class FocByteSource implements ByteSource {
  FocByteSource(this._stream);

  final PieceStream _stream;
  int? _length;
  bool _closed = false;

  @override
  Future<int> length() async {
    if (_closed) {
      throw const HavenException(HavenErrorCode.cancelled, 'The file was closed');
    }
    try {
      return _length ??= _stream.length();
    } on HavenException {
      rethrow;
    } on Object catch (error) {
      throw HavenException(HavenErrorCode.pieceUnavailable, 'No storage provider is serving this file right now ($error)');
    }
  }

  @override
  Future<Uint8List> read(int offset, int count) async {
    checkRange(offset, count, await length());
    if (count == 0) return Uint8List(0);
    try {
      final bytes = _stream.read(offset, count);
      if (bytes.length != count) {
        throw HavenException(
            HavenErrorCode.badResponse, 'Short stream read: ${bytes.length} of $count bytes');
      }
      return bytes;
    } on HavenException {
      rethrow;
    } on Object catch (error) {
      throw HavenException(HavenErrorCode.pieceUnavailable, 'Streaming from storage providers failed ($error)');
    }
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    _stream.close();
  }
}
