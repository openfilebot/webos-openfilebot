import 'dart:async';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' show sha256;
import 'package:haven_native/haven_native.dart';

import '../core/bytes.dart';
import '../core/errors.dart';
import '../domain/gate.dart';
import '../ic/candid.dart';
import '../ic/ic_agent.dart';
import '../storage/sealed_store.dart';

/// Asks the phone to sign [typedData] and returns the signature.
typedef SignTypedData = Future<String> Function(MembershipGate gate, Map<String, Object?> typedData);

/// Gets the key for a sealed file from the Haven canister.
///
/// For version 3 and 4 records one signature opens everything in the same group and period, so its
/// result is kept, encrypted, until the wallet signs out.
interface class KeyService {
  KeyService({required this.agent, required this.store});

  final IcAgent agent;
  final DocumentStore store;

  static const _verifier = '0x0000000000000000000000000000000000000000';
  final _grants = <String, _Grant>{};
  final _loadedFor = <String>{};

  /// Whether opening [record] needs a new signature, so the TV can explain it first.
  Future<bool> needsSignature(GateRecord record, String wallet) async {
    await _load(wallet);
    return !_grants.containsKey(_bucket(record, wallet));
  }

  /// Checks a premiere's market cap. Cheap, unsigned, and done before any signature is requested.
  /// Returns null when the service cannot say, in which case the real request decides.
  Future<({BigInt required, BigInt actual})?> marketCap(GateRecord record) async {
    final target = record.marketCapTarget;
    final oracle = record.oracle;
    if (record.version != 4 || target == null || oracle == null) return null;
    try {
      final reply = await agent.call(
        'getMarketCap',
        candidEncode([CCase(record.chain.variant), CText(record.gate.contract), CText(oracle)]),
      );
      final result = candidDecode(reply).firstOrNull;
      if (result is CandidVariant && result.isCase('ok') && result.value is BigInt) {
        return (required: target, actual: result.value! as BigInt);
      }
    } on HavenException {
      return null;
    } on FormatException {
      return null;
    }
    return null;
  }

  /// The 32-byte content key. The caller wipes it when finished.
  Future<Uint8List> contentKey(
    GateRecord record, {
    required String wallet,
    required SignTypedData sign,
    bool Function()? isCancelled,
  }) async {
    await _load(wallet);
    final bucket = _bucket(record, wallet);
    final derivation = Uint8List.fromList(sha256.convert(utf8Bytes(derivationText(record))).bytes);

    final kept = _grants[bucket];
    if (kept != null) {
      try {
        return _open(record, kept, derivation);
      } on NativeFailure {
        _grants.remove(bucket); // Damaged or replaced: ask again.
      }
    }

    final grant = await _request(record, wallet, sign, isCancelled);
    final Uint8List key;
    try {
      key = _open(record, grant, derivation);
    } on NativeFailure catch (error) {
      throw HavenException(HavenErrorCode.keyRejected, 'The key did not fit this file',
          cause: error);
    }
    _grants[bucket] = grant;
    if (record.version != 1) await _save(wallet);
    return key;
  }

  Uint8List _open(GateRecord record, _Grant grant, Uint8List derivation) =>
      HavenNative.instance.unwrapContentKey(
        encryptedKey: grant.encryptedKey,
        transportSecret: grant.transportSecret,
        verificationKey: grant.verificationKey,
        derivationInput: derivation,
        sealedKeyBase64: record.sealedKey,
      );

  Future<_Grant> _request(GateRecord record, String wallet, SignTypedData sign,
      bool Function()? isCancelled) async {
    final pair = HavenNative.instance.transportKeypair();
    final nonce = BigInt.parse(toHex(randomBytes(32)), radix: 16);
    final typed = typedDataFor(record, wallet: wallet, transportKey: pair.publicKey, nonce: nonce);
    final signature = tryFromHex(await sign(record.gate, typed));
    if (signature == null || signature.length != 65) {
      throw const HavenException(HavenErrorCode.badResponse,
          'This wallet returned a signature the key service cannot read');
    }

    final reply = await agent.call(
      switch (record.version) {
        1 => 'requestDecryptionKey',
        3 => 'requestDecryptionKeyV3',
        _ => 'requestDecryptionKeyV4',
      },
      candidEncode([
        CRecord({
          'chain': CCase(record.chain.variant),
          'tokenAddress': CText(record.gate.contract),
          'threshold': CNat(record.gate.threshold),
          if (record.version == 1) 'cid': CText(record.cid) else 'epoch': CNat(record.epoch!),
          if (record.version == 4) 'marketCapTarget': CNat(record.marketCapTarget!),
          if (record.version == 4) 'oracleAddress': CText(record.oracle!),
          'evmAddress': CText(wallet),
          'transportPublicKey': CBlob(pair.publicKey),
          'nonce': CNat(nonce),
          'signature': CBlob(signature),
          'eip712ChainId': CNat(BigInt.from(record.chain.id)),
          'eip712VerifyingContract': const CText(_verifier),
        }),
      ]),
      isCancelled: isCancelled,
    );

    final Object? result;
    try {
      result = candidDecode(reply).firstOrNull;
    } on FormatException catch (error) {
      throw HavenException(HavenErrorCode.keyServiceFailed, 'Unreadable key reply', cause: error);
    }
    if (result is CandidVariant) {
      final value = result.value;
      if (result.isCase('ok') && value is CandidRecord) {
        final encrypted = value['encrypted_key'];
        final verification = value['verification_key'];
        if (encrypted is Uint8List && verification is Uint8List) {
          return _Grant(encrypted, pair.secret, verification);
        }
      } else if (result.isCase('err') && value is CandidVariant) {
        throw _refusal(value);
      }
    }
    throw const HavenException(HavenErrorCode.keyServiceFailed, 'Unexpected key reply');
  }

  static HavenException _refusal(CandidVariant error) {
    const plain = {
      'InvalidThreshold': (HavenErrorCode.unsupportedGate, 'The membership rule is not valid'),
      'InvalidEpoch': (HavenErrorCode.unsupportedGate, 'The membership period is not valid'),
      'InvalidOracle': (HavenErrorCode.unsupportedGate, 'The premiere rule is not valid'),
      'InvalidAddress': (HavenErrorCode.unsupportedGate, 'An address in the record is not valid'),
      'NonceAlreadyUsed': (HavenErrorCode.keyServiceFailed, 'The request was already used'),
      'InvalidSignature': (HavenErrorCode.keyRejected, 'The signature was not accepted'),
      'EvmRpcError': (HavenErrorCode.membershipUnknown, 'Membership could not be checked'),
      'VetKDError': (HavenErrorCode.keyServiceFailed, 'The key could not be made'),
    };
    for (final MapEntry(key: name, value: (code, text)) in plain.entries) {
      if (error.isCase(name)) return HavenException(code, text);
    }
    if (error.isCase('InsufficientBalance')) {
      return const HavenException(HavenErrorCode.notAMember, 'The wallet does not hold enough');
    }
    if (error.isCase('MarketCapNotReached')) {
      return const HavenException(HavenErrorCode.marketCapNotReached, 'The target is not reached');
    }
    return const HavenException(HavenErrorCode.keyServiceFailed, 'The key service refused');
  }

  /// Must match the canister byte for byte, including the contract's upper and lower case.
  static String derivationText(GateRecord record) {
    final gate = record.gate;
    final base = '${gate.chain.variant}:${gate.contract}:${gate.threshold}';
    // A gate that asks for nothing has no periods, so its key never changes.
    final epoch = gate.threshold == BigInt.zero ? BigInt.zero : record.epoch;
    return switch (record.version) {
      1 => 'accessol:$base:${record.cid}',
      3 => 'accessol_v3:$base:$epoch',
      _ => 'accessol_v4:$base:$epoch:${record.marketCapTarget}',
    };
  }

  static Map<String, Object?> typedDataFor(
    GateRecord record, {
    required String wallet,
    required Uint8List transportKey,
    required BigInt nonce,
  }) {
    final primaryType = switch (record.version) {
      1 => 'GateRequest',
      3 => 'GateRequestV3',
      _ => 'GateRequestV4',
    };
    Map<String, String> field(String name, String type) => {'name': name, 'type': type};
    return {
      'types': {
        'EIP712Domain': [
          field('name', 'string'),
          field('chainId', 'uint256'),
          field('verifyingContract', 'address'),
        ],
        primaryType: [
          field('evmAddress', 'address'),
          field('transportPublicKey', 'bytes'),
          if (record.version != 1) field('epoch', 'uint256'),
          if (record.version == 4) field('marketCapTarget', 'uint256'),
          field('nonce', 'uint256'),
        ],
      },
      'primaryType': primaryType,
      'domain': {
        'name': 'HavenAOL',
        'chainId': record.chain.id,
        'verifyingContract': _verifier,
      },
      'message': {
        'evmAddress': wallet,
        'transportPublicKey': '0x${toHex(transportKey)}',
        if (record.version != 1) 'epoch': '${record.epoch}',
        if (record.version == 4) 'marketCapTarget': '${record.marketCapTarget}',
        'nonce': '$nonce',
      },
    };
  }

  static String _bucket(GateRecord record, String wallet) =>
      '${wallet.toLowerCase()}|${derivationText(record)}';

  static String _document(String wallet) => 'keys-${wallet.toLowerCase()}';

  Future<void> _load(String wallet) async {
    if (!_loadedFor.add(wallet.toLowerCase())) return;
    final saved = await store.read(_document(wallet));
    if (saved is! Map<String, Object?>) return;
    saved.forEach((bucket, value) {
      final grant = _Grant.fromJson(value);
      if (grant != null) _grants.putIfAbsent(bucket, () => grant);
    });
  }

  Future<void> _save(String wallet) {
    final prefix = '${wallet.toLowerCase()}|';
    return store.write(_document(wallet), {
      for (final MapEntry(:key, :value) in _grants.entries)
        // Version 1 keys open a single file and stay in memory only.
        if (key.startsWith(prefix) && !key.startsWith('${prefix}accessol:')) key: value.toJson(),
    });
  }

  /// Called on sign-out.
  Future<void> forget(String wallet) async {
    final prefix = '${wallet.toLowerCase()}|';
    _grants.removeWhere((bucket, grant) {
      if (!bucket.startsWith(prefix)) return false;
      wipe(grant.transportSecret);
      return true;
    });
    _loadedFor.remove(wallet.toLowerCase());
    await store.delete(_document(wallet));
  }
}

final class _Grant {
  const _Grant(this.encryptedKey, this.transportSecret, this.verificationKey);

  final Uint8List encryptedKey;
  final Uint8List transportSecret;
  final Uint8List verificationKey;

  Map<String, Object?> toJson() => {
        'encrypted': toHex(encryptedKey),
        'transport': toHex(transportSecret),
        'verification': toHex(verificationKey),
      };

  static _Grant? fromJson(Object? json) {
    if (json
        case {
          'encrypted': final String encrypted,
          'transport': final String transport,
          'verification': final String verification,
        }) {
      final a = tryFromHex(encrypted);
      final b = tryFromHex(transport);
      final c = tryFromHex(verification);
      if (a != null && b != null && b.length == 32 && c != null) return _Grant(a, b, c);
    }
    return null;
  }
}
