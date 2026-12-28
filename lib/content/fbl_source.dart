import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;

import '../core/bytes.dart';
import '../core/cbor.dart';
import '../core/cid.dart';
import '../core/errors.dart';
import 'byte_source.dart';
import 'car_source.dart';

typedef FblLeaf = ({String piece, int length});

/// A file too large for one piece, stored as many with a manifest naming them in order.
final class FblSource implements ByteSource {
  FblSource._(this._leaves, this._starts, this._length, this._openPiece);

  final List<FblLeaf> _leaves;
  final List<int> _starts;
  final int _length;
  final ByteSource Function(String piece) _openPiece;
  final _open = <int, Future<ByteSource>>{};

  static const _maxManifest = 64 << 20;
  static const _maxLeaves = 1000000;
  static const _maxDepth = 10;
  static const _warmLead = 8 << 20;
  static const _marker = 'haven_fbl_piece_index';

  /// Returns [source] unchanged unless it holds a large-file manifest.
  static Future<ByteSource> open(
      ByteSource source, ByteSource Function(String piece) openPiece) async {
    final total = await source.length();
    if (total < 16) return source;
    final header = CarSource.readCarHeader(await source.read(0, min(total, 4096)));
    if (header == null || header.rootCodec != Codec.dagCbor) return source;
    if (total > _maxManifest) throw _invalid;
    final leaves = parseManifest(await source.read(0, total));
    source.close();

    final starts = <int>[];
    var length = 0;
    for (final leaf in leaves) {
      starts.add(length);
      length += leaf.length;
    }
    return FblSource._(leaves, starts, length, openPiece);
  }

  static const _invalid =
      HavenException(HavenErrorCode.unsupportedFormat, 'The large-file manifest is not valid');

  /// Reads the manifest CAR. Every block is checked against its hash, so the order of the pieces
  /// cannot be changed without being noticed.
  static List<FblLeaf> parseManifest(Uint8List data) {
    try {
      final headerLength = readVarint(data, 0)!;
      final headerEnd = headerLength.end + headerLength.value;
      final header = CborDecoder.decodeAll(
          Uint8List.sublistView(data, headerLength.end, headerEnd),
          strict: true);
      final link = ((header! as CborMap)['roots']! as List).first as CborTag;
      final root = Cid.tryRead(link.value! as Uint8List, 1)!;

      final blocks = <String, Object?>{};
      List<String>? pieces;
      for (var at = headerEnd; at < data.length;) {
        final frame = readVarint(data, at)!;
        final end = frame.end + frame.value;
        final cid = Cid.tryRead(data, frame.end)!;
        final body = Uint8List.sublistView(data, frame.end + cid.byteLength, end);
        if (!bytesEqual(sha256.convert(body).bytes, cid.sha256Digest!)) throw _invalid;
        if (cid.codec == Codec.dagCbor) {
          final value = CborDecoder.decodeAll(body, strict: true);
          blocks[cid.key] = value;
          if (value is CborMap && value[_marker] is List) {
            pieces = (value[_marker]! as List).cast<String>();
          }
        }
        at = end;
      }

      final lengths = <int>[];
      void visit(Cid cid, int? declared, int depth) {
        if (depth > _maxDepth || lengths.length > _maxLeaves) throw _invalid;
        if (cid.codec == Codec.raw) {
          lengths.add(declared!);
          return;
        }
        for (final entry in blocks[cid.key]! as List) {
          final [length as int, part as CborTag] = entry as List;
          if (length < 0) throw _invalid;
          visit(Cid.tryRead(part.value! as Uint8List, 1)!, length, depth + 1);
        }
      }

      visit(root, null, 0);
      if (pieces == null || pieces.length != lengths.length || !pieces.every(looksLikeCid)) {
        throw _invalid;
      }
      return [for (final (i, piece) in pieces.indexed) (piece: piece, length: lengths[i])];
    } on HavenException {
      rethrow;
    } on Object {
      // Any wrong type, missing block or bad offset means the same thing to the viewer.
      throw _invalid;
    }
  }

  @override
  Future<int> length() async => _length;

  @override
  Future<Uint8List> read(int offset, int count) async {
    checkRange(offset, count, _length);
    if (count == 0) return Uint8List(0);
    final out = Uint8List(count);
    var written = 0;
    for (var i = _leafAt(offset); written < count; i++) {
      final leafLength = _leaves[i].length;
      final skip = offset + written - _starts[i];
      final take = min(count - written, leafLength - skip);
      if (take <= 0) continue;
      final piece = await _leaf(i);
      if (i + 1 < _leaves.length && skip + take >= leafLength - _warmLead) {
        // Index the next CAR piece ahead of the boundary so crossing over does not stall.
        _leaf(i + 1).ignore();
      }
      out.setAll(written, await piece.read(skip, take));
      written += take;
    }
    return out;
  }

  int _leafAt(int offset) {
    var low = 0;
    var high = _starts.length - 1;
    while (low < high) {
      final middle = (low + high + 1) >> 1;
      _starts[middle] <= offset ? low = middle : high = middle - 1;
    }
    return low;
  }

  /// Two pieces stay open, so crossing from one to the next does not start over.
  Future<ByteSource> _leaf(int index) {
    final known = _open.remove(index);
    if (known != null) return _open[index] = known;
    final opening = () async {
      final piece = await CarSource.open(_openPiece(_leaves[index].piece));
      if (await piece.length() != _leaves[index].length) {
        piece.close();
        throw const HavenException(
            HavenErrorCode.decryptFailed, 'A part of this file has the wrong size');
      }
      return piece;
    }();
    _open[index] = opening;
    opening.then((_) {}, onError: (Object _) {
      if (identical(_open[index], opening)) _open.remove(index);
    });
    while (_open.length > 2) {
      _open.remove(_open.keys.first)!.then((source) => source.close(), onError: (Object _) {});
    }
    return opening;
  }

  @override
  void close() {
    for (final source in _open.values) {
      source.then((value) => value.close(), onError: (Object _) {});
    }
    _open.clear();
  }
}
