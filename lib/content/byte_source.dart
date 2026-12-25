import 'dart:typed_data';

import '../core/errors.dart';

/// Random access to bytes that may still be somewhere else.
abstract interface class ByteSource {
  Future<int> length();

  /// Returns exactly [count] bytes, or throws. Callers keep within [length].
  Future<Uint8List> read(int offset, int count);

  void close();
}

final class MemorySource implements ByteSource {
  MemorySource(this._data);

  final Uint8List _data;

  @override
  Future<int> length() async => _data.length;

  @override
  Future<Uint8List> read(int offset, int count) async {
    checkRange(offset, count, _data.length);
    return Uint8List.sublistView(_data, offset, offset + count);
  }

  @override
  void close() {}
}

void checkRange(int offset, int count, int length) {
  if (offset < 0 || count < 0 || offset > length - count) {
    throw HavenException(
        HavenErrorCode.decryptFailed, 'Read of $count at $offset is outside $length bytes');
  }
}
