import 'dart:typed_data';

import '../core/bytes.dart';
import '../domain/chain.dart';
import '../domain/gate.dart';

/// An approved connection to a wallet on someone's phone.
final class WalletSession {
  const WalletSession({
    required this.topic,
    required this.symKey,
    required this.accounts,
    required this.methods,
    required this.expiresAt,
    required this.walletName,
  });

  final String topic;
  final Uint8List symKey;

  /// CAIP-10, for example `eip155:1:0xabc…`.
  final List<String> accounts;
  final List<String> methods;
  final DateTime expiresAt;
  final String walletName;

  bool get isExpired => DateTime.now().isAfter(expiresAt);

  /// The first account's address, spelled as the wallet sent it.
  String get address => accounts.first.split(':').last;

  bool supports(HavenChain chain) =>
      accounts.any((account) => account.startsWith('${chain.caip2}:'));

  WalletSession copyWith({List<String>? accounts, List<String>? methods, DateTime? expiresAt}) =>
      WalletSession(
        topic: topic,
        symKey: symKey,
        accounts: accounts ?? this.accounts,
        methods: methods ?? this.methods,
        expiresAt: expiresAt ?? this.expiresAt,
        walletName: walletName,
      );

  Map<String, Object?> toJson() => {
        'topic': topic,
        'symKey': toHex(symKey),
        'accounts': accounts,
        'methods': methods,
        'expiresAt': expiresAt.millisecondsSinceEpoch,
        'walletName': walletName,
      };

  static WalletSession? fromJson(Object? json) {
    if (json
        case {
          'topic': final String topic,
          'symKey': final String key,
          'accounts': final List<Object?> accounts,
          'methods': final List<Object?> methods,
          'expiresAt': final int expiresAt,
          'walletName': final String walletName,
        }) {
      final symKey = tryFromHex(key);
      final valid = validAccounts(accounts);
      if (symKey == null || symKey.length != 32 || valid.isEmpty) return null;
      return WalletSession(
        topic: topic,
        symKey: symKey,
        accounts: valid,
        methods: methods.whereType<String>().toList(),
        expiresAt: DateTime.fromMillisecondsSinceEpoch(expiresAt),
        walletName: walletName,
      );
    }
    return null;
  }

  static List<String> validAccounts(List<Object?> raw) => [
        for (final account in raw.whereType<String>())
          if (account.split(':') case ['eip155', final chain, final address]
              when int.tryParse(chain) != null && isEvmAddress(address))
            account,
      ];
}
