import '../core/cid.dart';
import '../domain/chain.dart';
import '../domain/gate.dart';

/// Where a file's bytes may be found. Plain data, so it can be sent to the content worker.
final class FileLocator {
  const FileLocator({
    required this.owner,
    required this.network,
    required this.providers,
    required this.mime,
    required this.isSealed,
    this.pieceCid,
    this.rootCid,
  });

  final String owner;
  final StorageNetwork network;

  /// Base addresses of storage providers, without a trailing slash.
  final List<String> providers;
  final String mime;
  final bool isSealed;
  final String? pieceCid;
  final String? rootCid;

  static const _gateway = 'https://ipfs.io';

  /// FilBeam first: it is a cache in front of the providers, addressed by who published the piece.
  List<Uri> pieceUrls(String piece) {
    final zone = switch (network) {
      StorageNetwork.mainnet => 'filbeam.io',
      StorageNetwork.calibration => 'calibration.filbeam.io',
    };
    return [
      if (isEvmAddress(owner)) Uri.parse('https://$owner.$zone/$piece'),
      for (final provider in providers) Uri.parse('$provider/piece/$piece'),
    ];
  }

  /// A raw root is the file itself. Any other root is a tree, which the gateway puts together.
  List<Uri> rootUrls(String root) {
    final query = Cid.tryParse(root)?.codec == Codec.raw ? '?format=raw' : '';
    return [
      for (final host in [_gateway, ...providers]) Uri.parse('$host/ipfs/$root$query'),
    ];
  }
}
