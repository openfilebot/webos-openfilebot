import 'dart:typed_data';

import 'bytes.dart';

/// An unsigned LEB128 value and the offset just past it.
typedef Varint = ({int value, int end});

/// Returns null when the input ends mid-value or the value would not fit.
Varint? readVarint(Uint8List data, int offset) {
  var value = 0;
  for (var i = 0; i < 9; i++) {
    final at = offset + i;
    if (at < 0 || at >= data.length) return null;
    value |= (data[at] & 0x7f) << (7 * i);
    if (data[at] & 0x80 == 0) return (value: value, end: at + 1);
  }
  return null;
}

int varintLength(int value) {
  var length = 1;
  for (var rest = value >> 7; rest > 0; rest >>= 7) {
    length++;
  }
  return length;
}

abstract final class Codec {
  static const raw = 0x55;
  static const dagPb = 0x70;
  static const dagCbor = 0x71;
}

/// A binary CID. Equality is by multihash and codec, which is what CAR lookups need.
final class Cid {
  const Cid._(this.codec, this.multihash, this.byteLength);

  final int codec;
  final Uint8List multihash;

  /// How many bytes the CID took up where it was read.
  final int byteLength;

  static const _sha256Code = 0x12;

  /// The digest when this is a SHA-256 CID, else null.
  Uint8List? get sha256Digest =>
      multihash.length == 34 && multihash[0] == _sha256Code && multihash[1] == 32
          ? Uint8List.sublistView(multihash, 2)
          : null;

  String get key => '$codec:${toHex(multihash)}';

  /// Reads a CIDv0 or CIDv1 at [offset]. Returns null when malformed or cut short.
  static Cid? tryRead(Uint8List data, int offset) {
    if (offset + 34 <= data.length && data[offset] == _sha256Code && data[offset + 1] == 32) {
      final hash = Uint8List.fromList(Uint8List.sublistView(data, offset, offset + 34));
      return Cid._(Codec.dagPb, hash, 34);
    }
    final version = readVarint(data, offset);
    if (version == null || version.value != 1) return null;
    final codec = readVarint(data, version.end);
    if (codec == null) return null;
    final hashCode = readVarint(data, codec.end);
    if (hashCode == null) return null;
    final length = readVarint(data, hashCode.end);
    if (length == null || length.value > 128) return null;
    final end = length.end + length.value;
    if (end > data.length) return null;
    final hash = Uint8List.fromList(Uint8List.sublistView(data, codec.end, end));
    return Cid._(codec.value, hash, end - offset);
  }

  /// Parses base32 (`b…`) text, the only form Haven writes. Returns null for anything else.
  static Cid? tryParse(String text) {
    final bytes = decodeBase32Cid(text);
    if (bytes == null) return null;
    final cid = tryRead(bytes, 0);
    return cid != null && cid.byteLength == bytes.length ? cid : null;
  }
}

const _base32 = 'abcdefghijklmnopqrstuvwxyz234567';

Uint8List? decodeBase32Cid(String text) {
  if (!text.startsWith('b') || text.length < 2) return null;
  final out = BytesBuilder();
  var bits = 0;
  var buffer = 0;
  for (var i = 1; i < text.length; i++) {
    final digit = _base32.indexOf(text[i]);
    if (digit < 0) return null;
    buffer = ((buffer << 5) | digit) & 0xfff;
    bits += 5;
    if (bits >= 8) {
      bits -= 8;
      out.addByte((buffer >> bits) & 255);
    }
  }
  return out.takeBytes();
}

String encodeBase32Cid(List<int> bytes) {
  final out = StringBuffer('b');
  var bits = 0;
  var buffer = 0;
  for (final byte in bytes) {
    buffer = ((buffer << 8) | byte) & 0xfff;
    bits += 8;
    while (bits >= 5) {
      bits -= 5;
      out.write(_base32[(buffer >> bits) & 31]);
    }
  }
  if (bits > 0) out.write(_base32[(buffer << (5 - bits)) & 31]);
  return out.toString();
}

/// Loose check that a string from the index is safe to put in a URL path.
bool looksLikeCid(String text) => RegExp(r'^[A-Za-z0-9]{32,128}$').hasMatch(text);
