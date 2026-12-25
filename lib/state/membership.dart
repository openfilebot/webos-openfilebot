import 'package:flutter/foundation.dart';

import '../access/evm.dart';
import '../core/errors.dart';
import '../domain/gate.dart';
import '../domain/media_item.dart';

/// Which communities the signed-in wallet belongs to, and what they are called.
///
/// This decides what the TV *says*. What opens is decided by the key service.
final class Membership extends ChangeNotifier {
  Membership(this._evm);

  final Evm _evm;
  final _names = <String, String>{};
  Map<String, BigInt> _balances = const {};
  String? _address;
  int _round = 0;
  bool _checking = false;

  /// Premiere parts found to be still closed. Forgotten on every new check.
  final _notYetOpen = <String>{};

  bool get isChecking => _checking;

  /// Reads the balance behind every gate. A null [address] means nobody is signed in.
  Future<void> check(String? address, Iterable<MembershipGate> gates) async {
    final round = ++_round;
    if (address != _address) _balances = const {};
    _address = address;
    _notYetOpen.clear();
    _checking = address != null;
    notifyListeners();
    if (address == null) return;
    final found = await _evm.balances(address, gates);
    if (round != _round) return; // Someone else has signed in meanwhile.
    // What could not be read this time keeps its last known answer.
    _balances = {..._balances, ...found};
    _checking = false;
    notifyListeners();
  }

  /// Reads one gate again, for an item someone is trying to open.
  Future<void> recheck(MembershipGate gate) async {
    final address = _address;
    if (address == null) return;
    final found = await _evm.balances(address, [gate]);
    if (address != _address || found.isEmpty) return;
    _balances = {..._balances, ...found};
    notifyListeners();
  }

  Future<void> learnNames(Iterable<MembershipGate> gates) async {
    final unknown = gates.where((gate) => !_names.containsKey(gate.key)).toList();
    if (unknown.isEmpty) return;
    try {
      _names.addAll(await _evm.names(unknown));
      notifyListeners();
    } on HavenException {
      // They stay unnamed.
    }
  }

  String? nameOf(MembershipGate gate) => _names[gate.key];

  void markNotYetOpen(MediaItem item) {
    if (_notYetOpen.add(item.id)) notifyListeners();
  }

  Access accessOf(MediaItem item) {
    if (!item.isSealed) return Access.open;
    final record = item.record;
    if (record == null) return Access.unknown;
    if (_notYetOpen.contains(item.id)) return Access.notYetOpen;
    final balance = _balances[record.gate.key];
    if (_address == null || balance == null) return Access.unknown;
    return balance >= record.gate.threshold ? Access.member : Access.notMember;
  }

  bool opens(MediaItem item) => switch (accessOf(item)) {
        Access.open || Access.member => true,
        Access.notMember || Access.unknown || Access.notYetOpen => false,
      };
}
