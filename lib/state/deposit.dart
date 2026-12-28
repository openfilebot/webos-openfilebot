import 'dart:async';

import 'package:flutter/foundation.dart';

import '../access/evm.dart';
import '../core/format.dart';
import '../domain/gate.dart';
import '../domain/media_item.dart';
import 'membership.dart';

/// One token's community: what holding it opens, and the least any of it asks.
final class Community {
  const Community({required this.gate, required this.items, required this.needed});

  /// The contract and network. Its case is part of the key derivation; never respell it.
  final MembershipGate gate;

  /// Sealed items this token opens.
  final int items;

  /// The smallest threshold any of them asks, in base units.
  final BigInt needed;

  /// What a wallet app opens to send exactly this, already filled in (EIP-681).
  String depositLink(String owner, {BigInt? missing}) {
    final asked = missing ?? needed;
    final amount = asked > BigInt.zero ? asked : BigInt.one;
    return 'ethereum:${gate.contract}@${gate.chain.id}'
        '/transfer?address=$owner&uint256=$amount';
  }
}

/// Every community a sealed item answers to, with how many items holding its token opens.
/// Biggest first; a community is its token and network, however many periods it has run.
List<Community> communitiesOf(Iterable<MediaItem> items) {
  final byKey = <String, ({MembershipGate gate, int items, BigInt needed})>{};
  for (final item in items) {
    final gate = item.record?.gate;
    if (gate == null) continue;
    final entry = byKey[gate.key];
    byKey[gate.key] = entry == null
        ? (gate: gate, items: 1, needed: gate.threshold)
        : (
            gate: entry.gate,
            items: entry.items + 1,
            needed: entry.needed < gate.threshold ? entry.needed : gate.threshold,
          );
  }
  final list = [
    for (final entry in byKey.values)
      Community(gate: entry.gate, items: entry.items, needed: entry.needed),
  ];
  list.sort((a, b) =>
      b.items != a.items ? b.items.compareTo(a.items) : a.gate.contract.compareTo(b.gate.contract));
  return list;
}

/// Watches one community's token at [owner] until enough is there.
///
/// Balances are public; nothing here signs or sends. When enough arrives the membership check is
/// re-run so what was shut opens.
final class Deposit extends ChangeNotifier {
  Deposit({
    required this.community,
    required this.owner,
    required Evm evm,
    required Membership membership,
  })  : _evm = evm,
        _membership = membership;

  /// Looks again, slowly, when the network keeps failing.
  static const _waits = [
    Duration(seconds: 4),
    Duration(seconds: 6),
    Duration(seconds: 10),
    Duration(seconds: 15),
  ];

  final Community community;
  final String owner;
  final Evm _evm;
  final Membership _membership;

  TokenReading? _reading;
  bool _trouble = false;
  bool _arrived = false;
  bool _gone = false;
  bool _watching = false;

  /// The last answer from the chain. Kept when a later look fails.
  TokenReading? get reading => _reading;

  /// The last look failed. What was read before still stands.
  bool get trouble => _trouble;
  bool get arrived => _arrived;

  BigInt get held => _reading?.held ?? BigInt.zero;

  /// How much more is needed. Never negative.
  BigInt get missing {
    final left = community.needed - held;
    return left > BigInt.zero ? left : BigInt.zero;
  }

  /// What a wallet app opens to send exactly this, already filled in.
  String get link => community.depositLink(owner, missing: missing);

  void start() {
    if (_watching) return;
    _watching = true;
    unawaited(_poll());
  }

  /// Stops looking. Safe to call more than once.
  void stop() => _gone = true;

  @override
  void dispose() {
    _gone = true;
    super.dispose();
  }

  Future<void> _poll() async {
    var misses = 0;
    while (!_gone) {
      final read = await _look();
      if (_gone) return;
      if (read == null) {
        misses++;
        _trouble = true;
      } else {
        misses = 0;
        _trouble = false;
        // A symbol or decimals once read are kept: the next answer may leave them out.
        _reading = (
          held: read.held ?? _reading?.held,
          decimals: read.decimals ?? _reading?.decimals,
          symbol: read.symbol ?? _reading?.symbol,
        );
      }
      final held = _reading?.held;
      _arrived = held != null && held >= community.needed;
      notifyListeners();
      if (_arrived) {
        // The balance behind the gate is now known good; let what it opens show as open.
        unawaited(_membership.recheck(community.gate));
        return;
      }
      await Future<void>.delayed(_waits[misses.clamp(0, _waits.length - 1)]);
    }
  }

  Future<TokenReading?> _look() async {
    try {
      return await _evm.reading(owner, community.gate);
    } on Object {
      // Anything the chain or the network did wrong means "not now", not a dead screen.
      return null;
    }
  }
}
