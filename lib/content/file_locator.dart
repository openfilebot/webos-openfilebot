import '../domain/chain.dart';

/// Where a file's bytes may be found. Plain data, so it can be sent to the content worker.
///
/// There is deliberately no URL list here and no CDN host: the native foc
/// engine discovers the storage providers on-chain, probes which of them
/// serve the piece, and streams it from several of them at once.
final class FileLocator {
  const FileLocator({
    required this.network,
    required this.mime,
    required this.isSealed,
    required this.focCacheDir,
    this.pieceCid,
    this.rootCid,
    this.sizeBytes,
  });

  final StorageNetwork network;

  /// Folder for the native engine's small caches (registry snapshot, whole
  /// small pieces, and the bounded sealed-block streaming spill). Large
  /// content is streamed and never stored here.
  final String focCacheDir;
  final String mime;
  final bool isSealed;
  final String? pieceCid;
  final String? rootCid;

  /// Declared size when the index knows it; the native engine otherwise
  /// learns the length from the piece CID or a ranged probe.
  final int? sizeBytes;

  bool get calibration => network == StorageNetwork.calibration;
}
