import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

final Random _secure = Random.secure();

Uint8List randomBytes(int length) {
  final out = Uint8List(length);
  for (var i = 0; i < length; i++) {
    out[i] = _secure.nextInt(256);
  }
  return out;
}

String toHex(List<int> bytes) {
  const digits = '0123456789abcdef';
  final out = StringBuffer();
  for (final byte in bytes) {
    out
      ..write(digits[(byte >> 4) & 15])
      ..write(digits[byte & 15]);
  }
  return out.toString();
}

/// Decodes hex with or without `0x`. Returns null for an odd length or a non-hex digit.
Uint8List? tryFromHex(String text) {
  final body = text.startsWith('0x') || text.startsWith('0X') ? text.substring(2) : text;
  if (body.length.isOdd) return null;
  final out = Uint8List(body.length ~/ 2);
  for (var i = 0; i < out.length; i++) {
    final high = _hexDigit(body.codeUnitAt(i * 2));
    final low = _hexDigit(body.codeUnitAt(i * 2 + 1));
    if (high < 0 || low < 0) return null;
    out[i] = (high << 4) | low;
  }
  return out;
}

Uint8List fromHex(String text) =>
    tryFromHex(text) ?? (throw FormatException('Not valid hex', text));

int _hexDigit(int unit) {
  if (unit >= 0x30 && unit <= 0x39) return unit - 0x30;
  if (unit >= 0x61 && unit <= 0x66) return unit - 0x57;
  if (unit >= 0x41 && unit <= 0x46) return unit - 0x37;
  return -1;
}

Uint8List concatBytes(Iterable<List<int>> parts) {
  final out = BytesBuilder(copy: false);
  for (final part in parts) {
    out.add(part);
  }
  return out.takeBytes();
}

bool bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  var difference = 0;
  for (var i = 0; i < a.length; i++) {
    difference |= a[i] ^ b[i];
  }
  return difference == 0;
}

/// Best effort: Dart's collector may already have copied the buffer.
void wipe(Uint8List? bytes) => bytes?.fillRange(0, bytes.length, 0);

Uint8List utf8Bytes(String text) => Uint8List.fromList(utf8.encode(text));

String base64UrlNoPad(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

/// Accepts standard or URL-safe base64, padded or not.
Uint8List decodeBase64Any(String text) => base64.decode(base64.normalize(text.trim()));
