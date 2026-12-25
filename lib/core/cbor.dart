import 'dart:convert';
import 'dart:typed_data';

/// The input ended before the value did. Callers reading from a network can fetch more and retry.
final class CborTruncated extends FormatException {
  const CborTruncated() : super('CBOR input ended early');
}

final class CborTag {
  const CborTag(this.tag, this.value);

  final int tag;
  final Object? value;
}

/// A decoded map. Keys are `int` or `String` in everything Haven reads.
final class CborMap {
  const CborMap(this.entries);

  final Map<Object?, Object?> entries;

  Object? operator [](Object key) => entries[key];
  bool containsKey(Object key) => entries.containsKey(key);
}

/// One CBOR codec for three protocols: encryption envelopes, DAG-CBOR and the ICP agent.
///
/// [strict] is for envelopes and DAG-CBOR: definite lengths, shortest-form integers, unique keys.
/// The ICP path is lenient because boundary nodes are not bound by those rules.
final class CborDecoder {
  CborDecoder(this._data, {this.strict = false, this.maxDepth = 64, int start = 0}) : _at = start;

  final Uint8List _data;
  final bool strict;
  final int maxDepth;
  int _at;

  /// Offset just past the last decoded value.
  int get position => _at;

  static const selfDescribeTag = 55799;

  /// Decodes one value that must fill the whole input.
  static Object? decodeAll(Uint8List data, {bool strict = false, int maxDepth = 64}) {
    final decoder = CborDecoder(data, strict: strict, maxDepth: maxDepth);
    final value = decoder.read();
    if (decoder.position != data.length) {
      throw const FormatException('Bytes left over after CBOR value');
    }
    return value;
  }

  Object? read() => _read(0);

  Object? _read(int depth) {
    if (depth > maxDepth) throw const FormatException('CBOR nested too deeply');
    final first = _byte();
    final major = first >> 5;
    final info = first & 31;

    if (major == 7) return _simple(info);
    if (info == 31) return _indefinite(major, depth);

    final argument = _argument(info);
    switch (major) {
      case 0:
        return argument;
      case 1:
        return -1 - argument;
      case 2:
        return _take(argument);
      case 3:
        return utf8.decode(_take(argument), allowMalformed: !strict);
      case 4:
        _checkCount(argument);
        return [for (var i = 0; i < argument; i++) _read(depth + 1)];
      case 5:
        _checkCount(argument);
        final entries = <Object?, Object?>{};
        for (var i = 0; i < argument; i++) {
          _putEntry(entries, depth);
        }
        return CborMap(entries);
      default:
        return CborTag(argument, _read(depth + 1));
    }
  }

  void _putEntry(Map<Object?, Object?> entries, int depth) {
    final key = _read(depth + 1);
    if (key is! int && key is! String) {
      throw const FormatException('CBOR map key is neither integer nor text');
    }
    if (strict && entries.containsKey(key)) {
      throw const FormatException('Duplicate CBOR map key');
    }
    entries[key] = _read(depth + 1);
  }

  Object? _indefinite(int major, int depth) {
    if (strict) throw const FormatException('Indefinite-length CBOR is not allowed');
    switch (major) {
      case 2:
      case 3:
        final parts = BytesBuilder();
        while (!_consumeBreak()) {
          final part = _read(depth + 1);
          if (major == 2 && part is Uint8List) {
            parts.add(part);
          } else if (major == 3 && part is String) {
            parts.add(utf8.encode(part));
          } else {
            throw const FormatException('Mixed CBOR string chunks');
          }
        }
        final joined = parts.takeBytes();
        return major == 2 ? joined : utf8.decode(joined, allowMalformed: true);
      case 4:
        final items = <Object?>[];
        while (!_consumeBreak()) {
          items.add(_read(depth + 1));
        }
        return items;
      case 5:
        final entries = <Object?, Object?>{};
        while (!_consumeBreak()) {
          _putEntry(entries, depth);
        }
        return CborMap(entries);
      default:
        throw const FormatException('Invalid indefinite-length CBOR');
    }
  }

  bool _consumeBreak() {
    if (_at >= _data.length) throw const CborTruncated();
    if (_data[_at] != 0xff) return false;
    _at++;
    return true;
  }

  Object? _simple(int info) => switch (info) {
        20 => false,
        21 => true,
        22 || 23 => null,
        25 || 26 || 27 when !strict => _float(info),
        _ => throw FormatException('Unsupported CBOR simple value $info'),
      };

  double _float(int info) {
    final bytes = _take(1 << (info - 24));
    final view = ByteData.sublistView(bytes);
    if (info == 26) return view.getFloat32(0);
    if (info == 27) return view.getFloat64(0);
    throw const FormatException('Half-precision floats are not supported');
  }

  int _argument(int info) {
    if (info < 24) return info;
    if (info > 27) throw const FormatException('Reserved CBOR length');
    final width = 1 << (info - 24);
    final bytes = _take(width);
    var value = 0;
    for (final byte in bytes) {
      value = (value << 8) | byte;
    }
    // Dart integers are signed 64-bit; anything above 2^63 - 1 shows up negative.
    if (value < 0) throw const FormatException('CBOR integer too large');
    const minimum = [24, 0x100, 0x10000, 0x100000000];
    if (strict && value < minimum[info - 24]) {
      throw const FormatException('CBOR integer is not in shortest form');
    }
    return value;
  }

  /// Every element takes at least one byte, so a larger count is either truncated or hostile.
  void _checkCount(int count) {
    if (count > _data.length - _at) throw const CborTruncated();
  }

  int _byte() {
    if (_at >= _data.length) throw const CborTruncated();
    return _data[_at++];
  }

  Uint8List _take(int length) {
    if (length > _data.length - _at) throw const CborTruncated();
    final out = Uint8List.sublistView(_data, _at, _at + length);
    _at += length;
    return Uint8List.fromList(out);
  }
}

/// Encodes `int`, `String`, `Uint8List`, `List`, `Map` and [CborTag] in shortest form. Map order
/// is kept as given.
Uint8List cborEncode(Object? value) {
  final out = BytesBuilder();
  _write(out, value);
  return out.takeBytes();
}

void _write(BytesBuilder out, Object? value) {
  switch (value) {
    case null:
      out.addByte(0xf6);
    case final bool flag:
      out.addByte(flag ? 0xf5 : 0xf4);
    case final int number:
      number >= 0 ? _head(out, 0, number) : _head(out, 1, -1 - number);
    case final Uint8List bytes:
      _head(out, 2, bytes.length);
      out.add(bytes);
    case final String text:
      final bytes = utf8.encode(text);
      _head(out, 3, bytes.length);
      out.add(bytes);
    case final List<Object?> items:
      _head(out, 4, items.length);
      for (final item in items) {
        _write(out, item);
      }
    case final Map<Object?, Object?> map:
      _head(out, 5, map.length);
      map.forEach((key, item) {
        _write(out, key);
        _write(out, item);
      });
    case CborTag(:final tag, value: final inner):
      _head(out, 6, tag);
      _write(out, inner);
    default:
      throw ArgumentError.value(value, 'value', 'Cannot be encoded as CBOR');
  }
}

void _head(BytesBuilder out, int major, int value) {
  final top = major << 5;
  if (value < 24) {
    out.addByte(top | value);
    return;
  }
  final width = value < 0x100
      ? 1
      : value < 0x10000
          ? 2
          : value < 0x100000000
              ? 4
              : 8;
  out.addByte(top | switch (width) { 1 => 24, 2 => 25, 4 => 26, _ => 27 });
  for (var shift = (width - 1) * 8; shift >= 0; shift -= 8) {
    out.addByte((value >> shift) & 255);
  }
}
