import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;

import '../core/bytes.dart';
import '../core/cbor.dart';
import '../core/cid.dart';
import '../core/errors.dart';
import 'byte_source.dart';
import 'dag_pb.dart';

typedef _Extent = ({int logical, int at, int length});

/// The file inside a CARv1 container, addressed as if the container were not there.
///
/// Filecoin stores files as CARs: blocks of the file with a tree naming their order. Reading that
/// tree from the end of the file gives every block's position, so a seek needs no scan.
final class CarSource implements ByteSource {
  CarSource._(this._inner, this._extents, this._length);

  final ByteSource _inner;
  final List<_Extent> _extents;
  final int _length;

  static const _maxDepth = 8;

  /// Returns [inner] unchanged when it is not a CAR.
  static Future<ByteSource> open(ByteSource inner) async {
    final total = await inner.length();
    if (total < 16) return inner;
    final head = await inner.read(0, min(total, 4096));
    final header = readCarHeader(head);
    if (header == null) return inner;
    final extents = await _index(inner, total, header.end);
    if (extents == null || extents.isEmpty) {
      throw const HavenException(
          HavenErrorCode.unsupportedFormat, 'The file is stored in a layout this app cannot read');
    }
    final last = extents.last;
    return CarSource._(inner, extents, last.logical + last.length);
  }

  /// The first root's codec and where blocks begin, or null when this is not a CARv1.
  static ({int? rootCodec, int end})? readCarHeader(Uint8List head) {
    final length = readVarint(head, 0);
    if (length == null || length.value < 10 || length.value > head.length - length.end) return null;
    final end = length.end + length.value;
    try {
      final map = CborDecoder.decodeAll(Uint8List.sublistView(head, length.end, end), strict: true);
      if (map is! CborMap || map['version'] != 1) return null;
      final roots = map['roots'];
      int? codec;
      if (roots is List && roots.isNotEmpty) {
        final link = roots.first;
        if (link is CborTag && link.tag == 42 && link.value is Uint8List) {
          codec = Cid.tryRead(link.value! as Uint8List, 1)?.codec;
        }
      }
      return (rootCodec: codec, end: end);
    } on FormatException {
      return null;
    }
  }

  static Future<List<_Extent>?> _index(ByteSource source, int total, int firstFrame) async {
    final first = await _frameAt(source, total, firstFrame);
    if (first == null) return null;
    if (first.cid.codec == Codec.raw && first.end == total) {
      return [(logical: 0, at: first.payload, length: first.end - first.payload)];
    }

    // The tree sits beside the root, normally at the very end.
    final available = total - firstFrame;
    for (var window = min(available, 1 << 20);; window = min(available, window * 4)) {
      final tailStart = total - window;
      final nodes = _nodesIn(await source.read(tailStart, window), tailStart);
      var incomplete = false;

      final candidates = <(Uint8List, int)>[
        for (final node in nodes.values)
          if (node.end == total && first.cid.codec == Codec.raw) (node.bytes, firstFrame),
        if (first.cid.codec == Codec.dagPb && first.end - first.payload <= 16 << 20)
          (await source.read(first.payload, first.end - first.payload), first.end),
      ];
      for (final (root, leavesStart) in candidates) {
        final leaves = _leaves(root, nodes, 0, () => incomplete = true);
        if (leaves == null || leaves.length < 2 || incomplete) continue;
        final extents = await _arithmetic(source, total, leavesStart, leaves, nodes);
        if (extents != null) return extents;
      }
      if (!incomplete || window == available || window >= 32 << 20) break;
    }
    return _walk(source, total, firstFrame);
  }

  /// Works out every leaf's position from sizes alone, then checks both ends of the result.
  static Future<List<_Extent>?> _arithmetic(ByteSource source, int total, int start,
      List<DagLink> leaves, Map<String, _Node> nodes) async {
    final first = await _frameAt(source, total, start);
    if (first == null || first.cid.codec != Codec.raw) return null;
    if (toHex(first.cid.multihash) != leaves.first.hash) return null;
    final cidLength = first.cid.byteLength;
    final extents = <_Extent>[];
    var at = start;
    var logical = 0;
    for (final leaf in leaves) {
      final size = leaf.size!;
      final payload = at + varintLength(cidLength + size) + cidLength;
      extents.add((logical: logical, at: payload, length: size));
      logical += size;
      at = payload + size;
    }
    if (at > total) return null;
    final last = await _frameAt(source, total, extents.last.at - cidLength -
        varintLength(cidLength + extents.last.length));
    if (last == null || toHex(last.cid.multihash) != leaves.last.hash) return null;
    return at == total || nodes.values.any((node) => node.start == at) ? extents : null;
  }

  /// Leaves in order, following intermediate nodes. [onMissing] reports a node outside the window.
  static List<DagLink>? _leaves(
      Uint8List node, Map<String, _Node> nodes, int depth, void Function() onMissing) {
    if (depth > _maxDepth) return null;
    final links = dagLinks(node);
    if (links == null || links.isEmpty) return null;
    final out = <DagLink>[];
    for (final link in links) {
      final size = link.size;
      if (size == null || size <= 0) return null;
      final child = nodes[link.hash];
      if (child != null) {
        final below = _leaves(child.bytes, nodes, depth + 1, onMissing);
        if (below == null) return null;
        out.addAll(below);
      } else {
        // Far larger than any single block, so it must be a node we have not read yet.
        if (size > 4 << 20) onMissing();
        out.add(link);
      }
    }
    return out;
  }

  /// Finds dag-pb blocks by their CID prefix and keeps those whose contents match their hash.
  static Map<String, _Node> _nodesIn(Uint8List tail, int tailStart) {
    final out = <String, _Node>{};
    for (var at = 1; at + 36 <= tail.length; at++) {
      if (tail[at] != 1 || tail[at + 1] != Codec.dagPb || tail[at + 2] != 0x12 || tail[at + 3] != 32) {
        continue;
      }
      for (var back = 1; back <= 5 && back <= at; back++) {
        final length = readVarint(tail, at - back);
        if (length == null || length.end != at || length.value <= 36) continue;
        final end = at + length.value;
        if (end > tail.length) continue;
        final payload = Uint8List.sublistView(tail, at + 36, end);
        final digest = Uint8List.sublistView(tail, at + 4, at + 36);
        if (!bytesEqual(sha256.convert(payload).bytes, digest)) continue;
        out[toHex(Uint8List.sublistView(tail, at + 2, at + 36))] = _Node(
            Uint8List.fromList(payload), tailStart + at - back, tailStart + end, tailStart + at + 36);
        break;
      }
    }
    return out;
  }

  /// Reads every block header. Slower, but copes with any block order and with file bytes stored
  /// inside dag-pb nodes.
  static Future<List<_Extent>?> _walk(ByteSource source, int total, int firstFrame) async {
    final raw = <String, _Extent>{};
    final nodes = <String, _Node>{};
    for (var at = firstFrame; at < total;) {
      final frame = await _frameAt(source, total, at);
      if (frame == null) return null;
      final key = toHex(frame.cid.multihash);
      final length = frame.end - frame.payload;
      if (frame.cid.codec == Codec.raw) {
        raw.putIfAbsent(key, () => (logical: 0, at: frame.payload, length: length));
      } else if (frame.cid.codec == Codec.dagPb && length <= 16 << 20) {
        final bytes = await source.read(frame.payload, length);
        nodes.putIfAbsent(key, () => _Node(bytes, at, frame.end, frame.payload));
      } else {
        return null;
      }
      at = frame.end;
    }
    final linked = {
      for (final node in nodes.values)
        for (final link in dagLinks(node.bytes) ?? const <DagLink>[]) link.hash,
    };
    for (final MapEntry(:key, :value) in nodes.entries) {
      if (linked.contains(key)) continue;
      final parts = _expand(value, nodes, raw, 0);
      if (parts == null || parts.isEmpty) continue;
      final extents = <_Extent>[];
      var logical = 0;
      for (final part in parts) {
        extents.add((logical: logical, at: part.at, length: part.length));
        logical += part.length;
      }
      final declared = unixFsData(value.bytes)?.fileSize;
      if (declared == null || declared == logical) return extents;
    }
    return null;
  }

  static List<_Extent>? _expand(
      _Node node, Map<String, _Node> nodes, Map<String, _Extent> raw, int depth) {
    if (depth > _maxDepth) return null;
    final links = dagLinks(node.bytes);
    if (links == null) return null;
    if (links.isEmpty) {
      final data = unixFsData(node.bytes);
      if (data == null || data.length == 0) return null;
      return [(logical: 0, at: node.payload + data.start, length: data.length)];
    }
    final out = <_Extent>[];
    for (final link in links) {
      final child = nodes[link.hash];
      final below = child == null ? null : _expand(child, nodes, raw, depth + 1);
      final leaf = raw[link.hash];
      if (below != null) {
        out.addAll(below);
      } else if (leaf != null) {
        out.add(leaf);
      } else {
        return null;
      }
    }
    return out;
  }

  static Future<({Cid cid, int payload, int end})?> _frameAt(
      ByteSource source, int total, int at) async {
    if (at < 0 || at >= total) return null;
    final head = await source.read(at, min(192, total - at));
    final length = readVarint(head, 0);
    if (length == null) return null;
    final cid = Cid.tryRead(head, length.end);
    if (cid == null || length.value < cid.byteLength) return null;
    final end = at + length.end + length.value;
    return end > total ? null : (cid: cid, payload: at + length.end + cid.byteLength, end: end);
  }

  @override
  Future<int> length() async => _length;

  @override
  Future<Uint8List> read(int offset, int count) async {
    checkRange(offset, count, _length);
    if (count == 0) return Uint8List(0);
    final slices = <({int to, Future<Uint8List> bytes})>[];
    var written = 0;
    for (var i = _extentAt(offset); written < count; i++) {
      final extent = _extents[i];
      final skip = offset + written - extent.logical;
      final take = min(count - written, extent.length - skip);
      if (take <= 0) continue;
      slices.add((to: written, bytes: _inner.read(extent.at + skip, take)));
      written += take;
    }
    if (slices.length == 1) return slices.single.bytes;
    final parts = await Future.wait([for (final slice in slices) slice.bytes]);
    final out = Uint8List(count);
    for (var i = 0; i < slices.length; i++) {
      out.setAll(slices[i].to, parts[i]);
    }
    return out;
  }

  int _extentAt(int offset) {
    var low = 0;
    var high = _extents.length - 1;
    while (low < high) {
      final middle = (low + high + 1) >> 1;
      _extents[middle].logical <= offset ? low = middle : high = middle - 1;
    }
    return low;
  }

  @override
  void close() => _inner.close();
}

final class _Node {
  const _Node(this.bytes, this.start, this.end, this.payload);

  final Uint8List bytes;
  final int start;
  final int end;
  final int payload;
}
