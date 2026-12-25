import 'dart:convert';
import 'dart:typed_data';

/// The slice of Candid the key canister uses. Arguments carry their own types.
sealed class CandidArg {
  const CandidArg();
}

final class CText extends CandidArg {
  const CText(this.value);
  final String value;
}

final class CNat extends CandidArg {
  const CNat(this.value);
  final BigInt value;
}

final class CBlob extends CandidArg {
  const CBlob(this.value);
  final Uint8List value;
}

/// A variant case with no payload, such as a chain name.
final class CCase extends CandidArg {
  const CCase(this.name);
  final String name;
}

final class CRecord extends CandidArg {
  const CRecord(this.fields);
  final Map<String, CandidArg> fields;
}

/// A decoded record. Candid sends hashed field names, so lookups hash too.
final class CandidRecord {
  const CandidRecord(this._fields);
  final Map<int, Object?> _fields;
  Object? operator [](String name) => _fields[candidHash(name)];
}

final class CandidVariant {
  const CandidVariant(this._hash, this.value);
  final int _hash;
  final Object? value;
  bool isCase(String name) => _hash == candidHash(name);
}

int candidHash(String name) {
  var hash = 0;
  for (final byte in utf8.encode(name)) {
    hash = (hash * 223 + byte) & 0xffffffff;
  }
  return hash;
}

abstract final class _Op {
  static const nul = -1;
  static const boolean = -2;
  static const nat = -3;
  static const integer = -4;
  static const nat8 = -5;
  static const text = -15;
  static const reserved = -16;
  static const opt = -18;
  static const vec = -19;
  static const record = -20;
  static const variant = -21;
  static const principal = -24;
}

final _magic = ascii.encode('DIDL');

Uint8List candidEncode(List<CandidArg> args) {
  final table = <Uint8List>[];
  final types = [for (final arg in args) _typeOf(arg, table)];
  final out = BytesBuilder()..add(_magic);
  _unsigned(out, BigInt.from(table.length));
  table.forEach(out.add);
  _unsigned(out, BigInt.from(types.length));
  for (final type in types) {
    _signed(out, type);
  }
  for (final arg in args) {
    _value(out, arg);
  }
  return out.takeBytes();
}

/// Appends any compound type to [table] and returns a reference to it, or a primitive's code.
int _typeOf(CandidArg arg, List<Uint8List> table) {
  final entry = BytesBuilder();
  switch (arg) {
    case CText():
      return _Op.text;
    case CNat():
      return _Op.nat;
    case CBlob():
      _signed(entry, _Op.vec);
      _signed(entry, _Op.nat8);
    case CCase(:final name):
      _signed(entry, _Op.variant);
      _unsigned(entry, BigInt.one);
      _unsigned(entry, BigInt.from(candidHash(name)));
      _signed(entry, _Op.nul);
    case CRecord():
      final fields = _sorted(arg);
      final types = [for (final field in fields) _typeOf(field.value, table)];
      _signed(entry, _Op.record);
      _unsigned(entry, BigInt.from(fields.length));
      for (var i = 0; i < fields.length; i++) {
        _unsigned(entry, BigInt.from(fields[i].key));
        _signed(entry, types[i]);
      }
  }
  table.add(entry.takeBytes());
  return table.length - 1;
}

List<MapEntry<int, CandidArg>> _sorted(CRecord record) => [
      for (final field in record.fields.entries) MapEntry(candidHash(field.key), field.value),
    ]..sort((a, b) => a.key.compareTo(b.key));

void _value(BytesBuilder out, CandidArg arg) {
  switch (arg) {
    case CText(:final value):
      final bytes = utf8.encode(value);
      _unsigned(out, BigInt.from(bytes.length));
      out.add(bytes);
    case CNat(:final value):
      _unsigned(out, value);
    case CBlob(:final value):
      _unsigned(out, BigInt.from(value.length));
      out.add(value);
    case CCase():
      out.addByte(0);
    case CRecord():
      for (final field in _sorted(arg)) {
        _value(out, field.value);
      }
  }
}

final _seven = BigInt.from(0x7f);

void _unsigned(BytesBuilder out, BigInt value) {
  var rest = value;
  do {
    final low = (rest & _seven).toInt();
    rest >>= 7;
    out.addByte(rest == BigInt.zero ? low : low | 0x80);
  } while (rest > BigInt.zero);
}

void _signed(BytesBuilder out, int value) {
  var rest = value;
  while (true) {
    final low = rest & 0x7f;
    rest >>= 7;
    final done = (rest == 0 && low & 0x40 == 0) || (rest == -1 && low & 0x40 != 0);
    out.addByte(done ? low : low | 0x80);
    if (done) return;
  }
}

/// Decodes a reply. Records become [CandidRecord], variants [CandidVariant], `vec nat8` bytes.
List<Object?> candidDecode(Uint8List data) => _CandidReader(data).read();

typedef _Field = ({int hash, int type});
typedef _Type = ({int op, int inner, List<_Field> fields});

final class _CandidReader {
  _CandidReader(this._data);

  final Uint8List _data;
  final _table = <_Type>[];
  int _at = 0;

  List<Object?> read() {
    for (final byte in _magic) {
      if (_byte() != byte) throw const FormatException('Not a Candid message');
    }
    final count = _length();
    for (var i = 0; i < count; i++) {
      _table.add(_type());
    }
    final arguments = [for (var i = _length(); i > 0; i--) _readSigned()];
    return [for (final type in arguments) _decode(type, 0)];
  }

  _Type _type() {
    final op = _readSigned();
    switch (op) {
      case _Op.opt || _Op.vec:
        return (op: op, inner: _readSigned(), fields: const []);
      case _Op.record || _Op.variant:
        return (
          op: op,
          inner: 0,
          fields: [
            for (var i = _length(); i > 0; i--)
              (hash: _readUnsigned().toInt(), type: _readSigned()),
          ],
        );
      default:
        throw FormatException('Unsupported Candid type $op');
    }
  }

  Object? _decode(int type, int depth) {
    if (depth > 32) throw const FormatException('Candid nested too deeply');
    if (type >= 0) {
      if (type >= _table.length) throw const FormatException('Unknown Candid type');
      final (:op, :inner, :fields) = _table[type];
      switch (op) {
        case _Op.opt:
          return _byte() == 0 ? null : _decode(inner, depth + 1);
        case _Op.vec:
          final length = _length();
          if (inner == _Op.nat8) return _take(length);
          return [for (var i = 0; i < length; i++) _decode(inner, depth + 1)];
        case _Op.record:
          return CandidRecord({
            for (final field in fields) field.hash: _decode(field.type, depth + 1),
          });
        default:
          final index = _length();
          if (index >= fields.length) throw const FormatException('Unknown Candid case');
          return CandidVariant(fields[index].hash, _decode(fields[index].type, depth + 1));
      }
    }
    switch (type) {
      case _Op.nul || _Op.reserved:
        return null;
      case _Op.boolean:
        return _byte() != 0;
      case _Op.nat:
        return _readUnsigned();
      case _Op.integer:
        return _readSignedBig();
      case _Op.text:
        return utf8.decode(_take(_length()));
      case _Op.principal:
        if (_byte() != 1) throw const FormatException('Opaque principal');
        return _take(_length());
      case <= _Op.nat8 && >= -12:
        // nat8..nat64 are -5..-8 and int8..int64 are -9..-12, little-endian.
        final isSigned = type <= -9;
        final bytes = _take(1 << (isSigned ? -9 - type : -5 - type));
        var value = BigInt.zero;
        for (final byte in bytes.reversed) {
          value = (value << 8) | BigInt.from(byte);
        }
        return isSigned ? value.toSigned(bytes.length * 8) : value;
      default:
        throw FormatException('Unsupported Candid type $type');
    }
  }

  int _byte() {
    if (_at >= _data.length) throw const FormatException('Candid message ended early');
    return _data[_at++];
  }

  Uint8List _take(int length) {
    if (length > _data.length - _at) throw const FormatException('Candid message ended early');
    final out = Uint8List.fromList(Uint8List.sublistView(_data, _at, _at + length));
    _at += length;
    return out;
  }

  /// A count can never exceed the bytes available, which stops a hostile length early.
  int _length() {
    final value = _readUnsigned();
    if (value > BigInt.from(_data.length)) throw const FormatException('Candid length too large');
    return value.toInt();
  }

  BigInt _readUnsigned() {
    var value = BigInt.zero;
    for (var shift = 0; shift <= 700; shift += 7) {
      final byte = _byte();
      value |= BigInt.from(byte & 0x7f) << shift;
      if (byte & 0x80 == 0) return value;
    }
    throw const FormatException('Candid number too long');
  }

  BigInt _readSignedBig() {
    var value = BigInt.zero;
    for (var shift = 7; shift <= 700; shift += 7) {
      final byte = _byte();
      value |= BigInt.from(byte & 0x7f) << (shift - 7);
      if (byte & 0x80 == 0) return value.toSigned(shift);
    }
    throw const FormatException('Candid number too long');
  }

  int _readSigned() => _readSignedBig().toInt();
}
