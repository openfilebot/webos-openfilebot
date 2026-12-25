import 'dart:convert';
import 'dart:typed_data';

import '../access/evm.dart';
import '../core/bytes.dart';
import '../core/errors.dart';
import '../core/keccak.dart';
import '../domain/chain.dart';

/// Finds the storage providers that may hold a piece, from the public registry on Filecoin.
///
/// FilBeam usually answers on its own, so failing here costs a fallback and nothing more.
final class StorageHosts {
  StorageHosts(this._evm);

  final Evm _evm;
  final _known = <StorageNetwork, (DateTime, List<String>)>{};
  final _asking = <StorageNetwork, Future<List<String>>>{};

  static const _keepFor = Duration(hours: 1);
  static const _patience = Duration(seconds: 8);

  /// Contract addresses as `docs-main/live` uses them.
  static const _registries = {
    StorageNetwork.mainnet: (
      rpc: 'https://api.node.glif.io/rpc/v1',
      view: '0xdDd8F083a3fe9C66547D46bee24e5AaF56BCa0ab',
      registry: '0xf55dDbf63F1b55c3F1D4FA7e339a68AB7b64A5eB',
    ),
    StorageNetwork.calibration: (
      rpc: 'https://api.calibration.node.glif.io/rpc/v1',
      view: '0x9BF9e67e83EC8613883FDdDec4D3b38AEE937177',
      registry: '0x839e5c9988e4e9977d40708d0094103c0839Ac9D',
    ),
  };

  Future<List<String>> providers(StorageNetwork network) async {
    final known = _known[network];
    if (known != null && DateTime.now().difference(known.$1) < _keepFor) return known.$2;
    final asking = _asking[network] ??= _ask(network).whenComplete(() => _asking.remove(network));
    return asking.timeout(_patience, onTimeout: () => const []);
  }

  Future<List<String>> _ask(StorageNetwork network) async {
    final place = _registries[network]!;
    final rpc = Uri.parse(place.rpc);
    try {
      final approved = await _evm.call(rpc, [
        (
          to: place.view,
          data: '${functionSelector('getApprovedProviders(uint256,uint256)')}'
              '${Evm.word(0)}${Evm.word(100)}',
        ),
      ]);
      final select = functionSelector('getProviderWithProduct(uint256,uint8)');
      final replies = await Future.wait([
        for (final id in decodeUintArray(approved.single))
          _evm
              .call(rpc, [(to: place.registry, data: '$select${Evm.word(id)}${Evm.word(0)}')])
              .then((reply) => reply.single)
              // One provider that cannot be read must not cost the others.
              .onError<HavenException>((_, _) => null),
      ]);
      final hosts = {for (final reply in replies) ...serviceUrls(reply)}.toList();
      if (hosts.isNotEmpty) _known[network] = (DateTime.now(), hosts);
      return hosts;
    } on HavenException {
      return const [];
    }
  }

  /// Decodes the ABI's `uint256[]`. Returns nothing when the reply is missing or malformed.
  static List<BigInt> decodeUintArray(String? hex) {
    final bytes = hex == null ? null : tryFromHex(hex);
    if (bytes == null || bytes.length < 64) return const [];
    BigInt word(int at) =>
        BigInt.parse(toHex(Uint8List.sublistView(bytes, at, at + 32)), radix: 16);
    final count = word(32);
    final available = (bytes.length - 64) ~/ 32;
    if (count > BigInt.from(available)) return const [];
    return [for (var i = 0; i < count.toInt(); i++) word(64 + i * 32)];
  }

  static final _url = RegExp('https?://[a-zA-Z0-9._:/-]+');

  /// Service addresses inside a provider record. Reading them as text, as the Haven site does,
  /// avoids depending on the full layout of the record.
  static Set<String> serviceUrls(String? hex) {
    final bytes = hex == null ? null : tryFromHex(hex);
    if (bytes == null) return const {};
    return {
      for (final match in _url.allMatches(latin1.decode(bytes)))
        if (match.group(0)!.replaceAll(RegExp(r'/+$'), '') case final url
            when !url.contains('localhost') &&
                !url.contains('127.0.0.1') &&
                Uri.tryParse(url)?.host.isNotEmpty == true)
          url,
    };
  }
}
