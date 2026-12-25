/// Dart side of the C ABI in `rust/src/ffi.rs`.
library;

import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

final class NativeFailure implements Exception {
  const NativeFailure(this.message);

  final String message;

  @override
  String toString() => 'NativeFailure: $message';
}

typedef _Bytes = Pointer<Uint8>;
typedef _AeadAadC = Int32 Function(
    _Bytes, _Bytes, _Bytes, Size, _Bytes, Size, _Bytes, Size);
typedef _AeadAadDart = int Function(
    _Bytes, _Bytes, _Bytes, int, _Bytes, int, _Bytes, int);
typedef _AeadC = Int32 Function(_Bytes, _Bytes, _Bytes, Size, _Bytes, Size);
typedef _AeadDart = int Function(_Bytes, _Bytes, _Bytes, int, _Bytes, int);
typedef _TwoC = Int32 Function(_Bytes, _Bytes);
typedef _TwoDart = int Function(_Bytes, _Bytes);
typedef _ThreeC = Int32 Function(_Bytes, _Bytes, _Bytes);
typedef _ThreeDart = int Function(_Bytes, _Bytes, _Bytes);
typedef _HkdfC = Int32 Function(
    _Bytes, Size, _Bytes, Size, _Bytes, Size, _Bytes, Size);
typedef _HkdfDart = int Function(_Bytes, int, _Bytes, int, _Bytes, int, _Bytes, int);
typedef _SignC = Int32 Function(_Bytes, _Bytes, Size, _Bytes);
typedef _SignDart = int Function(_Bytes, _Bytes, int, _Bytes);
typedef _WordsC = Int32 Function(_Bytes, _Bytes, Size, Pointer<Size>);
typedef _WordsDart = int Function(_Bytes, _Bytes, int, Pointer<Size>);
typedef _SignTypedC = Int32 Function(_Bytes, Uint64, _Bytes, Size, _Bytes);
typedef _SignTypedDart = int Function(_Bytes, int, _Bytes, int, _Bytes);
typedef _UnwrapC = Int32 Function(
    _Bytes, Size, _Bytes, _Bytes, Size, _Bytes, Size, _Bytes, Size, _Bytes);
typedef _UnwrapDart = int Function(
    _Bytes, int, _Bytes, _Bytes, int, _Bytes, int, _Bytes, int, _Bytes);

/// Calls are synchronous and safe from any isolate; each isolate opens its own handle.
final class HavenNative {
  HavenNative._(DynamicLibrary lib)
      : _lastError = lib.lookupFunction<Size Function(_Bytes, Size), int Function(_Bytes, int)>(
            'haven_last_error'),
        _transportKeypair = lib.lookupFunction<_TwoC, _TwoDart>('haven_transport_keypair'),
        _unwrapContentKey = lib.lookupFunction<_UnwrapC, _UnwrapDart>('haven_unwrap_content_key'),
        _gcmOpen = lib.lookupFunction<_AeadAadC, _AeadAadDart>('haven_aes256_gcm_open'),
        _gcmSeal = lib.lookupFunction<_AeadAadC, _AeadAadDart>('haven_aes256_gcm_seal'),
        _chachaOpen = lib.lookupFunction<_AeadC, _AeadDart>('haven_chacha20poly1305_open'),
        _chachaSeal = lib.lookupFunction<_AeadC, _AeadDart>('haven_chacha20poly1305_seal'),
        _kwUnwrap = lib.lookupFunction<_ThreeC, _ThreeDart>('haven_aes256_kw_unwrap'),
        _hkdf = lib.lookupFunction<_HkdfC, _HkdfDart>('haven_hkdf_sha256'),
        _x25519Public = lib.lookupFunction<_TwoC, _TwoDart>('haven_x25519_public'),
        _x25519Shared = lib.lookupFunction<_ThreeC, _ThreeDart>('haven_x25519_shared'),
        _ed25519Public = lib.lookupFunction<_TwoC, _TwoDart>('haven_ed25519_public'),
        _ed25519Sign = lib.lookupFunction<_SignC, _SignDart>('haven_ed25519_sign'),
        _deviceWalletCreate = lib.lookupFunction<_TwoC, _TwoDart>('haven_device_wallet_create'),
        _deviceWalletAddress = lib.lookupFunction<_TwoC, _TwoDart>('haven_device_wallet_address'),
        _deviceWalletWords = lib.lookupFunction<_WordsC, _WordsDart>('haven_device_wallet_words'),
        _deviceWalletSignTypedData =
            lib.lookupFunction<_SignTypedC, _SignTypedDart>('haven_device_wallet_sign_typed_data');

  static const _abiVersion = 2;
  static HavenNative? _instance;

  /// Opens the library on first use. Throws [NativeFailure] when it is missing or out of date.
  static HavenNative get instance => _instance ??= _open();

  static bool get isAvailable {
    try {
      instance;
      return true;
    } on NativeFailure {
      return false;
    }
  }

  static HavenNative _open() {
    final DynamicLibrary lib;
    try {
      lib = DynamicLibrary.open('libhaven_native.so');
    } on ArgumentError catch (error) {
      throw NativeFailure('libhaven_native.so could not be opened: ${error.message}');
    }
    final version =
        lib.lookupFunction<Uint32 Function(), int Function()>('haven_abi_version')();
    if (version != _abiVersion) {
      throw NativeFailure('libhaven_native.so has ABI $version, expected $_abiVersion');
    }
    return HavenNative._(lib);
  }

  final int Function(_Bytes, int) _lastError;
  final _TwoDart _transportKeypair;
  final _UnwrapDart _unwrapContentKey;
  final _AeadAadDart _gcmOpen;
  final _AeadAadDart _gcmSeal;
  final _AeadDart _chachaOpen;
  final _AeadDart _chachaSeal;
  final _ThreeDart _kwUnwrap;
  final _HkdfDart _hkdf;
  final _TwoDart _x25519Public;
  final _ThreeDart _x25519Shared;
  final _TwoDart _ed25519Public;
  final _SignDart _ed25519Sign;
  final _TwoDart _deviceWalletCreate;
  final _TwoDart _deviceWalletAddress;
  final _WordsDart _deviceWalletWords;
  final _SignTypedDart _deviceWalletSignTypedData;

  ({Uint8List entropy, String address}) deviceWalletCreate() => _scope((m) {
        final entropy = m.reserve(16);
        final address = m.reserve(42);
        _check(_deviceWalletCreate(entropy, address));
        return (entropy: m.take(entropy, 16), address: ascii.decode(m.take(address, 42)));
      });

  String deviceWalletAddress(Uint8List entropy) {
    _expect(entropy, 16, 'entropy');
    return _scope((m) {
      final address = m.reserve(42);
      _check(_deviceWalletAddress(m.copy(entropy), address));
      return ascii.decode(m.take(address, 42));
    });
  }

  List<String> deviceWalletWords(Uint8List entropy) {
    _expect(entropy, 16, 'entropy');
    return _scope((m) {
      final out = m.reserve(256);
      final count = calloc<Size>();
      try {
        _check(_deviceWalletWords(m.copy(entropy), out, 256, count));
        return utf8.decode(m.take(out, count.value)).split(' ');
      } finally {
        calloc.free(count);
      }
    });
  }

  Uint8List deviceWalletSignTypedData({
    required Uint8List entropy,
    required int chainId,
    required String typedDataJson,
  }) {
    _expect(entropy, 16, 'entropy');
    final jsonBytes = Uint8List.fromList(utf8.encode(typedDataJson));
    return _scope((m) {
      final out = m.reserve(65);
      _check(_deviceWalletSignTypedData(
        m.copy(entropy),
        chainId,
        m.copy(jsonBytes),
        jsonBytes.length,
        out,
      ));
      return m.take(out, 65);
    });
  }

  ({Uint8List publicKey, Uint8List secret}) transportKeypair() => _scope((m) {
        final publicKey = m.reserve(48);
        final secret = m.reserve(32);
        _check(_transportKeypair(publicKey, secret));
        return (publicKey: m.take(publicKey, 48), secret: m.take(secret, 32));
      });

  Uint8List unwrapContentKey({
    required Uint8List encryptedKey,
    required Uint8List transportSecret,
    required Uint8List verificationKey,
    required Uint8List derivationInput,
    required String sealedKeyBase64,
  }) {
    _expect(transportSecret, 32, 'transportSecret');
    final sealed = Uint8List.fromList(utf8.encode(sealedKeyBase64));
    return _scope((m) {
      final out = m.reserve(32);
      _check(_unwrapContentKey(
        m.copy(encryptedKey), encryptedKey.length, //
        m.copy(transportSecret),
        m.copy(verificationKey), verificationKey.length,
        m.copy(derivationInput), derivationInput.length,
        m.copy(sealed), sealed.length,
        out,
      ));
      return m.take(out, 32);
    });
  }

  Uint8List aesGcmOpen(Uint8List key, Uint8List nonce, Uint8List sealed, {Uint8List? aad}) {
    if (sealed.length < 16) throw const NativeFailure('Ciphertext is shorter than its tag');
    return _aeadAad(_gcmOpen, key, nonce, aad, sealed, sealed.length - 16);
  }

  Uint8List aesGcmSeal(Uint8List key, Uint8List nonce, Uint8List plain, {Uint8List? aad}) =>
      _aeadAad(_gcmSeal, key, nonce, aad, plain, plain.length + 16);

  Uint8List chachaOpen(Uint8List key, Uint8List nonce, Uint8List sealed) {
    if (sealed.length < 16) throw const NativeFailure('Ciphertext is shorter than its tag');
    return _aead(_chachaOpen, key, nonce, sealed, sealed.length - 16);
  }

  Uint8List chachaSeal(Uint8List key, Uint8List nonce, Uint8List plain) =>
      _aead(_chachaSeal, key, nonce, plain, plain.length + 16);

  /// RFC 3394 unwrap of a 40-byte wrapped key.
  Uint8List aesKeyUnwrap(Uint8List kek, Uint8List wrapped) {
    _expect(kek, 32, 'kek');
    _expect(wrapped, 40, 'wrapped');
    return _scope((m) {
      final out = m.reserve(32);
      _check(_kwUnwrap(m.copy(kek), m.copy(wrapped), out));
      return m.take(out, 32);
    });
  }

  Uint8List hkdfSha256(Uint8List ikm, {Uint8List? salt, Uint8List? info, int length = 32}) {
    final saltBytes = salt ?? Uint8List(0);
    final infoBytes = info ?? Uint8List(0);
    return _scope((m) {
      final out = m.reserve(length);
      _check(_hkdf(
        m.copy(ikm), ikm.length, //
        m.copy(saltBytes), saltBytes.length,
        m.copy(infoBytes), infoBytes.length,
        out, length,
      ));
      return m.take(out, length);
    });
  }

  Uint8List x25519Public(Uint8List secret) => _two(_x25519Public, secret);

  Uint8List x25519Shared(Uint8List secret, Uint8List peerPublic) {
    _expect(secret, 32, 'secret');
    _expect(peerPublic, 32, 'peerPublic');
    return _scope((m) {
      final out = m.reserve(32);
      _check(_x25519Shared(m.copy(secret), m.copy(peerPublic), out));
      return m.take(out, 32);
    });
  }

  Uint8List ed25519Public(Uint8List seed) => _two(_ed25519Public, seed);

  Uint8List ed25519Sign(Uint8List seed, Uint8List message) {
    _expect(seed, 32, 'seed');
    return _scope((m) {
      final out = m.reserve(64);
      _check(_ed25519Sign(m.copy(seed), m.copy(message), message.length, out));
      return m.take(out, 64);
    });
  }

  Uint8List _two(_TwoDart run, Uint8List input) {
    _expect(input, 32, 'input');
    return _scope((m) {
      final out = m.reserve(32);
      _check(run(m.copy(input), out));
      return m.take(out, 32);
    });
  }

  Uint8List _aeadAad(_AeadAadDart run, Uint8List key, Uint8List nonce, Uint8List? aad,
      Uint8List data, int outLength) {
    _expect(key, 32, 'key');
    _expect(nonce, 12, 'nonce');
    final aadBytes = aad ?? Uint8List(0);
    return _scope((m) {
      final out = m.reserve(outLength);
      _check(run(m.copy(key), m.copy(nonce), m.copy(aadBytes), aadBytes.length, m.copy(data),
          data.length, out, outLength));
      return m.take(out, outLength);
    });
  }

  Uint8List _aead(_AeadDart run, Uint8List key, Uint8List nonce, Uint8List data, int outLength) {
    _expect(key, 32, 'key');
    _expect(nonce, 12, 'nonce');
    return _scope((m) {
      final out = m.reserve(outLength);
      _check(run(m.copy(key), m.copy(nonce), m.copy(data), data.length, out, outLength));
      return m.take(out, outLength);
    });
  }

  void _check(int status) {
    if (status == 0) return;
    throw NativeFailure(_scope((m) {
      final buffer = m.reserve(512);
      final count = _lastError(buffer, 512);
      return utf8.decode(m.take(buffer, count), allowMalformed: true);
    }));
  }

  static void _expect(Uint8List value, int length, String name) {
    if (value.length != length) {
      throw ArgumentError.value(value.length, name, 'must be $length bytes');
    }
  }

  static T _scope<T>(T Function(_Memory) body) {
    final memory = _Memory();
    try {
      return body(memory);
    } finally {
      memory.release();
    }
  }
}

/// Native buffers for one call. All of them are zeroed before being freed.
final class _Memory {
  final List<(_Bytes, int)> _held = [];

  _Bytes reserve(int length) {
    final size = length == 0 ? 1 : length;
    final pointer = calloc<Uint8>(size);
    _held.add((pointer, size));
    return pointer;
  }

  _Bytes copy(Uint8List bytes) {
    final pointer = reserve(bytes.length);
    pointer.asTypedList(bytes.length).setAll(0, bytes);
    return pointer;
  }

  Uint8List take(_Bytes pointer, int length) => Uint8List.fromList(pointer.asTypedList(length));

  void release() {
    for (final (pointer, size) in _held) {
      pointer.asTypedList(size).fillRange(0, size, 0);
      calloc.free(pointer);
    }
    _held.clear();
  }
}
