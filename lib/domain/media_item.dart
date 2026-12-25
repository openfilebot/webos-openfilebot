import 'chain.dart';
import 'gate.dart';
import 'media_kind.dart';

/// One stage of a premiere that opens as its token's market cap grows.
final class DripStage {
  const DripStage({required this.seriesId, required this.index, this.total, this.targetUsd});

  final String seriesId;

  /// Zero-based position in the series.
  final int index;
  final int? total;
  final int? targetUsd;
}

/// Something in the catalogue that can be opened, or explained if it cannot.
final class MediaItem {
  const MediaItem({
    required this.id,
    required this.owner,
    required this.kind,
    required this.title,
    required this.network,
    this.mime,
    this.creator,
    this.createdAt,
    this.duration,
    this.sizeBytes,
    this.pieceCid,
    this.rootCid,
    this.record,
    this.recordUnreadable = false,
    this.gate,
    this.drip,
    this.expiresAt,
  });

  final String id;

  /// The publisher's address. Also names the FilBeam host that serves the piece.
  final String owner;
  final MediaKind kind;
  final String title;
  final StorageNetwork network;
  final String? mime;
  final String? creator;

  /// Estimated from block height.
  final DateTime? createdAt;
  final Duration? duration;
  final int? sizeBytes;

  /// Filecoin piece, for sealed files.
  final String? pieceCid;

  /// IPFS root, for files published in the clear.
  final String? rootCid;

  final GateRecord? record;

  /// The record carries a gate this version cannot read. Such a file is sealed, never "open".
  final bool recordUnreadable;

  final MembershipGate? gate;
  final DripStage? drip;
  /// Estimated from block height, like [createdAt].
  final DateTime? expiresAt;

  bool get isSealed => record != null || recordUnreadable;
  bool get hasBytes => pieceCid != null || rootCid != null;
  DocumentFormat? get documentFormat => documentFormatOf(mime);
}

/// Whether this wallet can open an item, kept apart from whether we were able to find out.
enum Access { open, member, notMember, unknown, notYetOpen }
