import 'dart:convert';

import 'chain.dart';

/// What a wallet must hold: membership of a group. Thresholds are in base units, matching `balanceOf`.
final class MembershipGate {
  const MembershipGate({required this.chain, required this.contract, required this.threshold});

  final HavenChain chain;

  /// Spelled exactly as recorded. Its case is part of the key derivation, so it is never changed.
  final String contract;

  final BigInt threshold;

  /// Identity of the community. Thresholds differ between records; the community does not.
  String get key => '${chain.variant}:${contract.toLowerCase()}';
}

final _address = RegExp(r'^0x[0-9a-fA-F]{40}$');
final _decimal = RegExp(r'^(0|[1-9][0-9]*)$');

bool isEvmAddress(String text) => _address.hasMatch(text);

/// The sealed-key record stored with an encrypted file (`gate` in the index).
final class GateRecord {
  const GateRecord._({
    required this.version,
    required this.cid,
    required this.gate,
    required this.epoch,
    required this.marketCapTarget,
    required this.oracle,
    required this.sealedKey,
  });

  /// 1: one key per file. 3: one key per community and period. 4: as 3, plus a market-cap target.
  final int version;
  final String cid;
  final MembershipGate gate;
  final BigInt? epoch;
  final BigInt? marketCapTarget;
  final String? oracle;

  /// Base64 IBE ciphertext holding the content key.
  final String sealedKey;

  HavenChain get chain => gate.chain;

  /// Parses JSON text or an already-decoded map. [declaredType] is the record's `gate_type`; a
  /// record that contradicts itself is refused. Returns null when it cannot be used safely.
  static GateRecord? tryParse(Object? raw, {int? declaredType}) {
    var source = raw;
    if (source is String) {
      try {
        source = jsonDecode(source);
      } on FormatException {
        return null;
      }
    }
    if (source is! Map) return null;

    final version = source['version'];
    if (version is! int || !const {1, 3, 4}.contains(version)) return null;
    if (declaredType != null && declaredType != version) return null;

    final chain = HavenChain.parse(source['chain']);
    final contract = source['tokenAddress'];
    final sealedKey = source['encryptedAesKey'];
    if (chain == null || contract is! String || !isEvmAddress(contract)) return null;
    if (sealedKey is! String || sealedKey.isEmpty) return null;

    var threshold = _whole(source['threshold']);
    if (threshold == null) return null;
    if (version == 1 && threshold < BigInt.one) threshold = BigInt.one;

    final cid = source['cid'];
    if (version == 1 && (cid is! String || cid.isEmpty)) return null;

    final epoch = _whole(source['epoch']);
    if (version != 1 && epoch == null) return null;

    final target = _whole(source['marketCapTarget']);
    final oracle = source['oracleAddress'];
    if (version == 4 && (target == null || oracle is! String || !isEvmAddress(oracle))) return null;

    return GateRecord._(
      version: version,
      cid: cid is String ? cid : '',
      gate: MembershipGate(chain: chain, contract: contract, threshold: threshold),
      epoch: epoch,
      marketCapTarget: target,
      oracle: oracle is String ? oracle : null,
      sealedKey: sealedKey,
    );
  }

  static BigInt? _whole(Object? value) {
    if (value is int) return value >= 0 ? BigInt.from(value) : null;
    if (value is String && _decimal.hasMatch(value)) return BigInt.parse(value);
    return null;
  }
}
