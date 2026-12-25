import 'dart:typed_data';

import 'bytes.dart';

/// Keccak-256 as Ethereum uses it. Needed only to name contract functions; it guards no secrets.
Uint8List keccak256(Uint8List input) {
  const rate = 136;
  final state = Int64List(25);
  final padded = Uint8List((input.length ~/ rate + 1) * rate)..setAll(0, input);
  padded[input.length] ^= 0x01;
  padded[padded.length - 1] ^= 0x80;

  final view = ByteData.sublistView(padded);
  for (var block = 0; block < padded.length; block += rate) {
    for (var lane = 0; lane < rate ~/ 8; lane++) {
      state[lane] ^= view.getInt64(block + lane * 8, Endian.little);
    }
    _permute(state);
  }
  final out = ByteData(32);
  for (var lane = 0; lane < 4; lane++) {
    out.setInt64(lane * 8, state[lane], Endian.little);
  }
  return out.buffer.asUint8List();
}

/// `0x` and the first four bytes of the signature's hash.
String functionSelector(String signature) =>
    '0x${toHex(Uint8List.sublistView(keccak256(utf8Bytes(signature)), 0, 4))}';

const _rotations = [
  1, 3, 6, 10, 15, 21, 28, 36, 45, 55, 2, 14, 27, 41, 56, 8, 25, 43, 62, 18, 39, 61, 20, 44, //
];
const _lanes = [
  10, 7, 11, 17, 18, 3, 5, 16, 8, 21, 24, 4, 15, 23, 19, 13, 12, 2, 20, 14, 22, 9, 6, 1, //
];

/// The round constants, from the LFSR in the specification rather than a table of magic numbers.
final List<int> _roundConstants = () {
  final out = <int>[];
  var lfsr = 1;
  for (var round = 0; round < 24; round++) {
    var constant = 0;
    for (var bit = 0; bit < 7; bit++) {
      if (lfsr & 1 != 0) constant |= 1 << ((1 << bit) - 1);
      lfsr = lfsr & 0x80 != 0 ? ((lfsr << 1) ^ 0x71) & 0xff : lfsr << 1;
    }
    out.add(constant);
  }
  return out;
}();

int _rotate(int value, int by) => (value << by) | (value >>> (64 - by));

void _permute(Int64List a) {
  final column = Int64List(5);
  for (final constant in _roundConstants) {
    for (var x = 0; x < 5; x++) {
      column[x] = a[x] ^ a[x + 5] ^ a[x + 10] ^ a[x + 15] ^ a[x + 20];
    }
    for (var x = 0; x < 5; x++) {
      final mix = column[(x + 4) % 5] ^ _rotate(column[(x + 1) % 5], 1);
      for (var y = 0; y < 25; y += 5) {
        a[x + y] ^= mix;
      }
    }
    var moving = a[1];
    for (var i = 0; i < 24; i++) {
      final next = a[_lanes[i]];
      a[_lanes[i]] = _rotate(moving, _rotations[i]);
      moving = next;
    }
    for (var y = 0; y < 25; y += 5) {
      for (var x = 0; x < 5; x++) {
        column[x] = a[x + y];
      }
      for (var x = 0; x < 5; x++) {
        a[x + y] = column[x] ^ (~column[(x + 1) % 5] & column[(x + 2) % 5]);
      }
    }
    a[0] ^= constant;
  }
}
