import 'dart:math';
import 'dart:typed_data';

import 'package:haven_native/haven_native.dart';

import '../core/bytes.dart';
import '../core/cbor.dart';
import '../core/errors.dart';
import 'byte_source.dart';

/// The header of an encrypted file (Filecoin Encryption Envelope, FRC-0120).
final class FeeEnvelope {
  const FeeEnvelope._({
    required this.length,
    required this.isStream,
    required this.nonce,
    required this.chunkSize,
    required this.plaintextLength,
    required this.aad,
    required this.wrappedKeys,
  });

  /// Bytes the envelope takes up; ciphertext follows immediately.
  final int length;

  /// Many independently sealed chunks, as opposed to one sealed block.
  final bool isStream;
  final Uint8List nonce;
  final int chunkSize;
  final int? plaintextLength;
  final Uint8List aad;

  /// Content keys wrapped for a key-encryption key. Null when the given key is the content key.
  final List<Uint8List>? wrappedKeys;

  static const maxLength = 1 << 20;
  static const _streamAlgorithm = -65793;
  static const _known = {1, 2, 3, 4, 5, 16, -1, -65789, -65792};

  /// Throws [CborTruncated] when more bytes are needed and [FormatException] when it is invalid.
  static FeeEnvelope parse(Uint8List data) {
    final decoder = CborDecoder(data, strict: true, maxDepth: 16);
    final value = decoder.read();
    if (value is! CborTag || (value.tag != 96 && value.tag != 16)) {
      throw const FormatException('Not an encryption envelope');
    }
    final hasRecipients = value.tag == 96;
    final body = value.value;
    if (body is! List || body.length != (hasRecipients ? 4 : 3)) {
      throw const FormatException('Unexpected envelope shape');
    }
    final protectedBytes = body[0];
    final unprotected = body[1];
    if (protectedBytes is! Uint8List || unprotected is! CborMap || body[2] != null) {
      throw const FormatException('Unexpected envelope shape');
    }
    final protected = CborDecoder.decodeAll(protectedBytes, strict: true, maxDepth: 16);
    if (protected is! CborMap) throw const FormatException('Protected header is not a map');
    if (protected.containsKey(6) || unprotected.containsKey(6)) {
      throw const FormatException('Partial IV is not allowed');
    }
    if (protected.containsKey(2)) {
      final critical = protected[2];
      if (critical is! List || critical.isEmpty || critical.any((label) => !_known.contains(label))) {
        throw const FormatException('The envelope needs a feature this app does not have');
      }
    }

    final algorithm = protected[1];
    final isStream = algorithm == _streamAlgorithm;
    if (!isStream && algorithm != 3) throw const FormatException('Unknown content encryption');
    final nonce = protected[5] ?? unprotected[5];
    if (nonce is! Uint8List || nonce.length != (isStream ? 7 : 12)) {
      throw const FormatException('Wrong nonce length');
    }
    final chunkSize = protected[-1];
    final plaintextLength = protected[-65789];
    if (isStream && (chunkSize is! int || chunkSize < 4096 || chunkSize > 16777216)) {
      throw const FormatException('Chunk size is out of range');
    }
    if (plaintextLength != null && (plaintextLength is! int || plaintextLength < 0)) {
      throw const FormatException('Plaintext length is not valid');
    }

    return FeeEnvelope._(
      length: decoder.position,
      isStream: isStream,
      nonce: nonce,
      chunkSize: isStream ? chunkSize! as int : 0,
      plaintextLength: plaintextLength as int?,
      aad: cborEncode([hasRecipients ? 'Encrypt' : 'Encrypt0', protectedBytes, Uint8List(0)]),
      wrappedKeys: hasRecipients ? _recipients(body[3]) : null,
    );
  }

  static List<Uint8List> _recipients(Object? raw) {
    if (raw is! List || raw.isEmpty || raw.length > 16) {
      throw const FormatException('Recipients are not valid');
    }
    final out = <Uint8List>[];
    for (final recipient in raw) {
      if (recipient is! List || recipient.length < 3) {
        throw const FormatException('Recipient is not valid');
      }
      final header = recipient[1];
      final wrapped = recipient[2];
      // Other recipient types belong to other readers and are skipped.
      if (header is! CborMap || header[1] != -5) continue;
      if (recipient[0] is Uint8List &&
          (recipient[0]! as Uint8List).isEmpty &&
          wrapped is Uint8List &&
          wrapped.length == 40) {
        out.add(wrapped);
      }
    }
    return out;
  }

  Uint8List contentKey(Uint8List key) {
    final wrapped = wrappedKeys;
    if (wrapped == null) return Uint8List.fromList(key);
    for (final candidate in wrapped) {
      try {
        return HavenNative.instance.aesKeyUnwrap(key, candidate);
      } on NativeFailure {
        // Wrapped for someone else.
      }
    }
    throw const HavenException(HavenErrorCode.keyRejected, 'This key does not open the file');
  }
}

/// The plaintext of an encrypted file. Only the chunks that are asked for are fetched and opened,
/// and each is authenticated before any of it is returned.
final class FeeSource implements ByteSource {
  FeeSource._(this._inner, this._envelope, this._key, this._bodyLength, this._chunks);

  final ByteSource _inner;
  final FeeEnvelope _envelope;
  final Uint8List _key;
  final int _bodyLength;
  final int _chunks;
  final _opened = <int, Future<Uint8List>>{};

  static const _tag = 16;
  static const _kept = 6;
  static const _maxKeptBytes = 16 << 20;
  static const _maxSingle = 32 << 20;

  /// Reads the envelope, or returns null when the file is not encrypted this way.
  static Future<FeeEnvelope?> envelopeOf(ByteSource source) async {
    final total = await source.length();
    for (var size = 4096;; size *= 4) {
      final count = min(size, min(total, FeeEnvelope.maxLength));
      try {
        return FeeEnvelope.parse(await source.read(0, count));
      } on CborTruncated {
        if (count == total || count == FeeEnvelope.maxLength) return null;
      } on FormatException {
        return null;
      }
    }
  }

  static Future<FeeSource> open(ByteSource inner, FeeEnvelope envelope, Uint8List key) async {
    final body = await inner.length() - envelope.length;
    var chunks = 1;
    if (envelope.isStream) {
      final stride = envelope.chunkSize + _tag;
      chunks = (body + stride - 1) ~/ stride;
      final last = body - (chunks - 1) * stride;
      if (chunks < 1 || last < _tag || (last == _tag && chunks > 1)) throw _damaged;
    } else if (body < _tag || body > _maxSingle) {
      throw _damaged;
    }
    final declared = envelope.plaintextLength;
    if (declared != null && declared != body - chunks * _tag) throw _damaged;
    return FeeSource._(inner, envelope, envelope.contentKey(key), body, chunks);
  }

  static const _damaged =
      HavenException(HavenErrorCode.decryptFailed, 'The encrypted file is incomplete or damaged');

  @override
  Future<int> length() async => _bodyLength - _chunks * _tag;

  @override
  Future<Uint8List> read(int offset, int count) async {
    checkRange(offset, count, await length());
    if (!_envelope.isStream) {
      return Uint8List.sublistView(await _chunk(0), offset, offset + count);
    }
    final size = _envelope.chunkSize;
    final out = Uint8List(count);
    for (var written = 0; written < count;) {
      final at = offset + written;
      final chunk = await _chunk(at ~/ size);
      final skip = at % size;
      final take = min(count - written, chunk.length - skip);
      if (take <= 0) throw _damaged;
      out.setRange(written, written + take, chunk, skip);
      written += take;
    }
    return out;
  }

  Future<Uint8List> _chunk(int index) {
    final known = _opened.remove(index);
    if (known != null) return _opened[index] = known;
    final opening = _openChunk(index);
    _opened[index] = opening;
    opening.then((_) {}, onError: (Object _) {
      if (identical(_opened[index], opening)) _opened.remove(index);
    });
    final maxChunks = _envelope.isStream && _envelope.chunkSize > 0
        ? max(2, min(_kept, _maxKeptBytes ~/ _envelope.chunkSize))
        : 1;
    while (_opened.length > maxChunks) {
      _opened.remove(_opened.keys.first);
    }
    return opening;
  }

  Future<Uint8List> _openChunk(int index) async {
    final isLast = index == _chunks - 1;
    final stride = _envelope.isStream ? _envelope.chunkSize + _tag : _bodyLength;
    final start = index * stride;
    final sealed =
        await _inner.read(_envelope.length + start, isLast ? _bodyLength - start : stride);
    try {
      return HavenNative.instance.aesGcmOpen(
        _key,
        _envelope.isStream ? chunkNonce(_envelope.nonce, index, isLast: isLast) : _envelope.nonce,
        sealed,
        aad: _envelope.aad,
      );
    } on NativeFailure catch (error) {
      throw HavenException(HavenErrorCode.decryptFailed, 'Part ${index + 1} failed its check',
          cause: error.message);
    }
  }

  /// `base(7) ‖ index(4, big-endian) ‖ last(1)`. The final byte is what makes truncation visible.
  static Uint8List chunkNonce(Uint8List base, int index, {required bool isLast}) {
    final out = Uint8List(12)..setAll(0, base);
    ByteData.sublistView(out).setUint32(7, index);
    out[11] = isLast ? 1 : 0;
    return out;
  }

  @override
  void close() {
    wipe(_key);
    _opened.clear();
    _inner.close();
  }
}
