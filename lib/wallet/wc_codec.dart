import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:haven_native/haven_native.dart';

import '../core/bytes.dart';

/// WalletConnect v2 encoding: envelopes, topics, relay sign-in and the pairing link.
abstract final class WcCodec {
  /// Type 0 envelope: `00 ‖ iv ‖ sealed`, base64.
  static String seal(Uint8List symKey, Map<String, Object?> message) {
    final iv = randomBytes(12);
    final sealed = HavenNative.instance.chachaSeal(symKey, iv, utf8Bytes(jsonEncode(message)));
    return base64.encode(concatBytes([
      const [0],
      iv,
      sealed,
    ]));
  }

  /// Opens a type 0 envelope. Throws [FormatException] or [NativeFailure] on anything else, so a
  /// relay cannot get an unauthenticated message through.
  static Map<String, Object?> open(Uint8List symKey, String envelope) {
    final bytes = decodeBase64Any(envelope);
    if (bytes.length < 29 || bytes[0] != 0) {
      throw const FormatException('Not a type 0 envelope');
    }
    final plain = HavenNative.instance.chachaOpen(
      symKey,
      Uint8List.sublistView(bytes, 1, 13),
      Uint8List.sublistView(bytes, 13),
    );
    final decoded = jsonDecode(utf8.decode(plain));
    if (decoded is! Map<String, Object?>) {
      throw const FormatException('Message is not a JSON object');
    }
    return decoded;
  }

  static String topicOf(Uint8List symKey) => toHex(sha256.convert(symKey).bytes);

  static Uint8List sessionKey(Uint8List ownSecret, Uint8List peerPublic) {
    final native = HavenNative.instance;
    final shared = native.x25519Shared(ownSecret, peerPublic);
    final key = native.hkdfSha256(shared);
    wipe(shared);
    return key;
  }

  static String pairingUri(Uint8List symKey, DateTime expiresAt) {
    final expiry = expiresAt.millisecondsSinceEpoch ~/ 1000;
    return 'wc:${topicOf(symKey)}@2?expiryTimestamp=$expiry&relay-protocol=irn'
        '&symKey=${toHex(symKey)}';
  }

  /// Signed proof of a throwaway client identity, which the relay asks for on connection.
  static String relayAuth(Uint8List seed, Uri relay, DateTime now) {
    final native = HavenNative.instance;
    final issued = now.millisecondsSinceEpoch ~/ 1000;
    final did = base58(concatBytes([
      const [0xed, 0x01],
      native.ed25519Public(seed),
    ]));
    String part(Map<String, Object?> json) => base64UrlNoPad(utf8.encode(jsonEncode(json)));
    final signed = '${part({'alg': 'EdDSA', 'typ': 'JWT'})}.${part({
          'iss': 'did:key:z$did',
          'sub': toHex(randomBytes(32)),
          'aud': '${relay.scheme}://${relay.host}',
          'iat': issued,
          'exp': issued + 86400,
        })}';
    return '$signed.${base64UrlNoPad(native.ed25519Sign(seed, utf8Bytes(signed)))}';
  }
}

const _base58 = '123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz';

String base58(Uint8List bytes) {
  var number = BigInt.parse('0${toHex(bytes)}', radix: 16);
  final base = BigInt.from(58);
  final digits = <String>[];
  while (number > BigInt.zero) {
    digits.add(_base58[(number % base).toInt()]);
    number ~/= base;
  }
  for (final byte in bytes) {
    if (byte != 0) break;
    digits.add('1');
  }
  return digits.reversed.join();
}
