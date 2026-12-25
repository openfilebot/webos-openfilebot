import 'dart:typed_data';

import '../core/bytes.dart';
import '../core/cid.dart';

typedef DagLink = ({String hash, int? size});

/// The links in a dag-pb node, in order. Null when it is not valid dag-pb.
List<DagLink>? dagLinks(Uint8List node) {
  final out = <DagLink>[];
  final valid = _fields(node, 0, node.length, (field, start, end, value) {
    if (field != 2 || value != null) return true;
    String? hash;
    int? size;
    final ok = _fields(node, start, end, (inner, from, to, number) {
      if (inner == 1 && number == null) {
        final raw = Uint8List.sublistView(node, from, to);
        // Some writers store a full CID here and others a bare multihash.
        hash = toHex(Cid.tryRead(raw, 0)?.multihash ?? raw);
      } else if (inner == 3 && number != null) {
        size = number;
      }
      return true;
    });
    if (!ok || hash == null) return false;
    out.add((hash: hash!, size: size));
    return true;
  });
  return valid ? out : null;
}

/// Where a node keeps file bytes of its own, and the size it claims for the whole file.
({int start, int length, int? fileSize})? unixFsData(Uint8List node) {
  int? messageStart;
  int? messageEnd;
  final outer = _fields(node, 0, node.length, (field, start, end, value) {
    if (field == 1 && value == null) {
      messageStart = start;
      messageEnd = end;
    }
    return true;
  });
  if (!outer) return null;
  if (messageStart == null) return (start: 0, length: 0, fileSize: null);

  var dataStart = 0;
  var dataLength = 0;
  int? fileSize;
  final inner = _fields(node, messageStart!, messageEnd!, (field, start, end, value) {
    if (field == 2 && value == null) {
      dataStart = start;
      dataLength = end - start;
    } else if (field == 3 && value != null) {
      fileSize = value;
    }
    return true;
  });
  return inner ? (start: dataStart, length: dataLength, fileSize: fileSize) : null;
}

/// Walks protobuf fields. [visit] gets a number for varints and null for byte fields; other wire
/// types are skipped. Returns false when the data is malformed or [visit] says to stop.
bool _fields(Uint8List data, int start, int end,
    bool Function(int field, int start, int end, int? value) visit) {
  var at = start;
  while (at < end) {
    final tag = readVarint(data, at);
    if (tag == null || tag.end > end) return false;
    at = tag.end;
    final field = tag.value >> 3;
    switch (tag.value & 7) {
      case 0:
        final value = readVarint(data, at);
        if (value == null || value.end > end) return false;
        if (!visit(field, at, value.end, value.value)) return false;
        at = value.end;
      case 1:
        at += 8;
      case 5:
        at += 4;
      case 2:
        final length = readVarint(data, at);
        if (length == null || length.value > end - length.end) return false;
        final stop = length.end + length.value;
        if (!visit(field, length.end, stop, null)) return false;
        at = stop;
      default:
        return false;
    }
  }
  return at == end;
}
