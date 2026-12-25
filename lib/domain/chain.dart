/// A network a gate's token can live on. [variant] is the canister's own spelling.
enum HavenChain {
  ethereum(1, 'EthMainnet', 'Ethereum'),
  base(8453, 'BaseMainnet', 'Base'),
  arbitrum(42161, 'ArbitrumOne', 'Arbitrum'),
  optimism(10, 'OptimismMainnet', 'Optimism'),
  sepolia(11155111, 'EthSepolia', 'Sepolia', isTestnet: true);

  const HavenChain(this.id, this.variant, this.label, {this.isTestnet = false});

  final int id;
  final String variant;
  final String label;
  final bool isTestnet;

  String get caip2 => 'eip155:$id';

  /// Accepts a chain id, `eip155:N`, a variant or a common name. An unknown value is null and is
  /// never treated as Ethereum: guessing would check the wrong network's balances.
  static HavenChain? parse(Object? raw) {
    if (raw is int) return _byId(raw);
    if (raw is! String) return null;
    final text = raw.trim();
    final id = int.tryParse(text.startsWith('eip155:') ? text.substring(7) : text);
    if (id != null) return _byId(id);
    final wanted = text.toLowerCase();
    for (final chain in values) {
      if (chain.variant.toLowerCase() == wanted ||
          chain.label.toLowerCase() == wanted ||
          chain.name == wanted) {
        return chain;
      }
    }
    return null;
  }

  static HavenChain? _byId(int id) {
    for (final chain in values) {
      if (chain.id == id) return chain;
    }
    return null;
  }
}

/// The Filecoin network a record's bytes are stored on.
enum StorageNetwork { mainnet, calibration }
