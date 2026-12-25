import 'dart:convert';

import '../core/bytes.dart';
import '../core/cid.dart';
import '../domain/chain.dart';
import '../domain/gate.dart';
import '../domain/media_item.dart';
import '../domain/media_kind.dart';
import 'arkiv_client.dart' show rpcInt;

/// Names that belong to the index itself. A publisher's payload may not overwrite them.
const _reserved = {
  'id',
  'key',
  'entityKey',
  'owner',
  'creatorAddress',
  'contentType',
  'payloadJson',
  'createdAtBlock',
  'expiresAtBlock',
};

/// Flattens one index row: system fields, then attributes, then the JSON payload.
Map<String, Object?> flattenRow(Map<String, Object?> row) {
  final out = <String, Object?>{};
  Object? payload;

  void put(String name, Object? type, Object? value) {
    final decoded = _attribute(type, value);
    if (decoded == null) return;
    name == 'payload' ? payload = decoded : out[name] = decoded;
  }

  final attributes = row['attributes'] ?? row[r'$attributes'];
  if (attributes is List) {
    for (final entry in attributes) {
      if (entry case {'name': final String name, 'type': final Object? type, 'value': final Object? value}) {
        put(name, type, value);
      }
    }
  } else if (attributes is Map) {
    attributes.forEach((name, entry) {
      if (name is String && entry is Map) put(name, entry['type'], entry['value']);
    });
  }

  if (payload case final String hex) {
    final bytes = tryFromHex(hex);
    if (bytes != null) {
      try {
        final decoded = jsonDecode(utf8.decode(bytes));
        if (decoded is Map<String, Object?>) {
          decoded.forEach((name, value) {
            if (!_reserved.contains(name) && value != null) out[name] = value;
          });
        }
      } on FormatException {
        // A damaged payload costs its own fields, not the whole record.
      }
    }
  }

  Object? system(String name) => row[name] ?? row['\$$name'];
  out['id'] = system('key');
  out['owner'] = system('owner');
  out['creatorAddress'] = system('creator');
  out['createdAtBlock'] = rpcInt(system('createdAt'));
  out['expiresAtBlock'] = rpcInt(system('expiresAt'));
  return out;
}

Object? _attribute(Object? type, Object? value) {
  switch (type) {
    case 'bool':
      return value is bool ? value : switch (value) { 'true' => true, 'false' => false, _ => null };
    case 'i32' || 'u64':
      return rpcInt(value);
    case 'u256':
      final small = rpcInt(value);
      if (small != null) return small;
      if (value is! String) return null;
      final big = value.startsWith('0x')
          ? BigInt.tryParse(value.substring(2), radix: 16)
          : BigInt.tryParse(value);
      return big?.toString(); // Exact digits; a double would lose them.
    case 'dec' || 'str' || 'addr' || 'key' || 'bytes32' || 'bytes':
      return value is String ? value : null;
    default:
      return null;
  }
}

/// Turns flattened rows into things the app can show.
///
/// [headBlock] dates items and drops expired ones. Without it nothing is treated as expired.
List<MediaItem> itemsFrom(
  Iterable<Map<String, Object?>> records, {
  required bool testnetIndex,
  int? headBlock,
  DateTime? now,
}) {
  final series = <String, Map<String, Object?>>{};
  final media = <Map<String, Object?>>[];
  final seen = <Object?>{};
  for (final record in records) {
    final id = record['id'];
    if (id is! String || id.isEmpty || !seen.add(id)) continue;
    final expires = record['expiresAtBlock'];
    if (headBlock != null && expires is int && expires <= headBlock) continue;
    if (record['grp'] == 'haven.video.drip.series') {
      final dripId = _text(record['drip_id']);
      if (dripId != null) series.putIfAbsent(dripId, () => record);
    } else {
      media.add(record);
    }
  }
  final clock = now ?? DateTime.now();
  final items = [
    for (final record in media)
      _item(record, series[_text(record['drip_id'])], testnetIndex, headBlock, clock),
  ];
  return _withoutBrokenSeries(items);
}

MediaItem _item(Map<String, Object?> record, Map<String, Object?>? series, bool testnetIndex,
    int? headBlock, DateTime now) {
  final source = _text(record['src']);
  final mime = resolveMime(code: record['mime'], contentType: record['ct'], fileName: source);
  final declaredType = record['gate_type'];
  final rawGate = record['gate'];
  final sealed = GateRecord.tryParse(rawGate, declaredType: declaredType is int ? declaredType : null);
  // The sealed record is what the key service enforces, so it wins over the index's copy.
  final gate = sealed?.gate ?? _gate(record) ?? (series == null ? null : _gate(series));

  final piece = _text(record['piece']);
  final root = _text(record['fcid']);
  final seconds = record['dur_s'];
  final size = record['size'];
  final block = record['createdAtBlock'];
  final expires = record['expiresAtBlock'];
  final part = record['drip_idx'];
  final dripId = _text(record['drip_id']);
  final seriesTitle = _text(series?['title']);
  final index = part is int && part >= 0 ? part : 0;

  return MediaItem(
    id: record['id']! as String,
    owner: _text(record['owner'])?.toLowerCase() ?? '',
    kind: kindOf(mime, group: _text(record['grp'])),
    title: seriesTitle != null && dripId != null
        ? '$seriesTitle, part ${index + 1}'
        : _text(record['title']) ?? 'Untitled',
    network: switch (gate?.chain.isTestnet) {
      true => StorageNetwork.calibration,
      false => StorageNetwork.mainnet,
      null => testnetIndex ? StorageNetwork.calibration : StorageNetwork.mainnet,
    },
    mime: mime,
    creator: _text(record['creator']) ?? _text(series?['creator']),
    createdAt: block is int && headBlock != null && block <= headBlock
        ? now.subtract(Duration(seconds: (headBlock - block) * 2))
        : null,
    duration: seconds is num && seconds > 0 ? Duration(seconds: seconds.round()) : null,
    sizeBytes: size is int && size > 0 ? size : null,
    pieceCid: piece != null && looksLikeCid(piece) ? piece : null,
    rootCid: root != null && looksLikeCid(root) ? root : null,
    record: sealed,
    recordUnreadable: rawGate != null && sealed == null,
    gate: gate,
    drip: dripId == null
        ? null
        : DripStage(
            seriesId: dripId,
            index: index,
            total: series?['drip_total'] is int ? series!['drip_total']! as int : null,
            targetUsd: record['mcap_usd'] is int ? record['mcap_usd']! as int : null,
          ),
    expiresAt: expires is int && headBlock != null
        ? now.add(Duration(seconds: (expires - headBlock) * 2))
        : null,
  );
}

/// Parts of a series expire separately. One with a missing part stops at the gap.
List<MediaItem> _withoutBrokenSeries(List<MediaItem> items) {
  final parts = <String, Set<int>>{};
  for (final item in items) {
    final drip = item.drip;
    if (drip != null) (parts[drip.seriesId] ??= {}).add(drip.index);
  }
  bool reachable(DripStage drip) {
    final present = parts[drip.seriesId]!;
    for (var i = 0; i < drip.index; i++) {
      if (!present.contains(i)) return false;
    }
    return true;
  }

  return [
    for (final item in items)
      if (item.drip == null || reachable(item.drip!)) item,
  ];
}

MembershipGate? _gate(Map<String, Object?> record) {
  final contract = _text(record['gate_token']);
  final chain = HavenChain.parse(record['gate_chain']);
  if (contract == null || chain == null || !isEvmAddress(contract)) return null;
  final raw = record['gate_threshold'];
  final threshold = raw is int ? BigInt.from(raw) : BigInt.tryParse('$raw');
  return MembershipGate(
    chain: chain,
    contract: contract,
    threshold: threshold == null || threshold < BigInt.one ? BigInt.one : threshold,
  );
}

/// Trimmed text without control or direction-changing characters, which could disguise a title.
String? _text(Object? value) {
  if (value is! String) return null;
  final clean =
      value.replaceAll(RegExp('[\u0000-\u001f\u007f\u200e\u200f\u202a-\u202e\u2066-\u2069]'), ' ').trim();
  return clean.isEmpty ? null : clean;
}
