import 'dart:typed_data';

import '../core/cid.dart';

/// Text to bytes for an Internet Computer principal, checking its CRC-32.
Uint8List principalBytes(String text) {
  final decoded = decodeBase32Cid('b${text.replaceAll('-', '').toLowerCase()}');
  if (decoded == null || decoded.length < 5) {
    throw FormatException('Not a principal', text);
  }
  final body = Uint8List.fromList(Uint8List.sublistView(decoded, 4));
  final expected = ByteData.sublistView(decoded).getUint32(0);
  if (_crc32(body) != expected) throw FormatException('Principal checksum is wrong', text);
  return body;
}

int _crc32(Uint8List data) {
  var crc = 0xffffffff;
  for (final byte in data) {
    crc ^= byte;
    for (var bit = 0; bit < 8; bit++) {
      crc = crc.isOdd ? (crc >> 1) ^ 0xedb88320 : crc >> 1;
    }
  }
  return crc ^ 0xffffffff;
}
