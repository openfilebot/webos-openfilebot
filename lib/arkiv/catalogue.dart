import '../domain/media_item.dart';
import 'arkiv_client.dart';
import 'records.dart';

/// Everything the index lists, in one pass. Image and text groups are reserved by the format and
/// asked for now, so the TV shows them as soon as something publishes to them.
Future<List<MediaItem>> loadCatalogue(ArkivClient client, {bool fresh = false}) async {
  const groups = [
    'haven.video.full',
    'haven.video.drip.series',
    'haven.video.drip.part',
    'haven.audio.full',
    'haven.image.full',
    'haven.text.full',
  ];
  final query = groups.map((group) => "grp = str('$group')").join(' OR ');
  const pageSize = 100;
  const maxPages = 200; // A guard against a loop, not a product limit.

  final records = <Map<String, Object?>>[];
  int? head;
  for (var page = 0; page < maxPages; page++) {
    final result =
        await client.query(query, limit: pageSize, offset: page * pageSize, fresh: fresh);
    head = result.headBlock ?? head;
    records.addAll(result.rows.map(flattenRow));
    if (result.rows.length < pageSize) break;
  }
  return itemsFrom(records, testnetIndex: client.isTestnet, headBlock: head);
}
