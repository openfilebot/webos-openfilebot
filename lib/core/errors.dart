/// What went wrong, in terms the interface can explain. Copy lives in `ui/copy.dart`.
enum HavenErrorCode {
  network,
  rateLimited,
  badResponse,
  walletNotConnected,
  walletLacksNetwork,
  signingRejected,
  signingTimedOut,
  notAMember,
  membershipUnknown,
  marketCapNotReached,
  unsupportedGate,
  keyServiceFailed,
  keyRejected,
  pieceUnavailable,
  decryptFailed,
  unsupportedFormat,
  nativeLibraryMissing,
  storage,
  cancelled,
}

final class HavenException implements Exception {
  const HavenException(this.code, this.detail, {this.retryAt, this.cause});

  final HavenErrorCode code;

  /// For logs and the details panel. Must never contain keys, signatures or tokens.
  final String detail;

  /// When a rate-limited call is worth trying again.
  final DateTime? retryAt;

  final Object? cause;

  @override
  String toString() => 'HavenException(${code.name}): $detail';
}
