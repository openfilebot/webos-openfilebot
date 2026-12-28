import 'package:flutter_test/flutter_test.dart';
import 'package:haven_lgtv_openfilebot/arkiv/records.dart';
import 'package:haven_lgtv_openfilebot/core/format.dart';
import 'package:haven_lgtv_openfilebot/domain/arrange.dart';
import 'package:haven_lgtv_openfilebot/domain/media_item.dart';
import 'package:haven_lgtv_openfilebot/domain/media_kind.dart';
import 'package:haven_lgtv_openfilebot/screens/rooms/index_and_ledger.dart';
import 'package:haven_lgtv_openfilebot/screens/search_screen.dart';

import '../support/fakes.dart';

void main() {
  List<String> titles(Iterable<MediaItem> items) => [for (final item in items) item.title];

  group('rooms', () {
    test('sort by what a file is, whatever group it was published under', () {
      final items = itemsFrom([
        flattenRow(indexRow('A film', 1)),
        flattenRow(indexRow('A song', 4)),
        flattenRow(indexRow('A photo', 8)),
        flattenRow(indexRow('A paper', 14)),
        flattenRow(indexRow('A mystery', 0)..['attributes'] = [
            {'name': 'title', 'type': 'str', 'value': 'A mystery'},
          ]),
      ], testnetIndex: false, headBlock: 1000);
      expect([for (final item in items) item.kind], [
        MediaKind.video,
        MediaKind.audio,
        MediaKind.image,
        MediaKind.document,
        MediaKind.other,
      ]);
    });

    test('put new things first and keep the parts of a premiere together', () {
      final day = DateTime(2026, 12, 20);
      DripStage part(int index) => DripStage(seriesId: 's', index: index);
      final arranged = arrange([
        item('Old', createdAt: day),
        item('Part 2', createdAt: day.add(const Duration(days: 3)), drip: part(1)),
        item('New', createdAt: day.add(const Duration(days: 2))),
        item('Part 1', createdAt: day.subtract(const Duration(days: 9)), drip: part(0)),
        item('Undated'),
      ], MediaKind.video);
      expect(titles(arranged), ['Part 1', 'Part 2', 'New', 'Old', 'Undated']);
    });

    test('file documents by title, with accents where people look for them', () {
      final arranged = arrange([
        for (final title in ['zebra', '1984', 'Écrits', 'East', 'apple'])
          item(title, kind: MediaKind.document),
      ], MediaKind.document);
      expect(titles(arranged), ['apple', 'East', 'Écrits', 'zebra', '1984']);
      expect([for (final row in indexRows(arranged)) row.letter ?? row.item],
          ['A', 0, 'E', 1, 2, 'Z', 3, '#', 4]);
      expect(neighbouringLetter(arranged, 0, 1), 1);
      expect(neighbouringLetter(arranged, 2, 1), 3);
      expect(neighbouringLetter(arranged, 2, -1), 1);
      expect(neighbouringLetter(arranged, 4, 1), 4);
    });

    test('only a piece CID gives a file bytes: no IPFS-root fallback', () {
      Map<String, Object?> rowWith(String name, String value) =>
          flattenRow(indexRow('A film', 1))..[name] = value;
      final clearOnly = itemsFrom([rowWith('fcid', piece)], testnetIndex: false, headBlock: 1000);
      expect(clearOnly.single.pieceCid, isNull);
      expect(clearOnly.single.hasBytes, isFalse);
      final withPiece = itemsFrom([rowWith('piece', piece)], testnetIndex: false, headBlock: 1000);
      expect(withPiece.single.pieceCid, piece);
      expect(withPiece.single.hasBytes, isTrue);
    });

    test('drop what has expired', () {
      final row = flattenRow(indexRow('Gone', 1))..['expiresAtBlock'] = 999;
      expect(itemsFrom([row], testnetIndex: false, headBlock: 1000), isEmpty);
    });
  });

  group('search', () {
    final all = [
      item('Événement de nuit'),
      item('The night shift', creator: 'Ana'),
      item('Night', kind: MediaKind.audio),
    ];

    test('finds words in any order, with or without accents', () {
      expect(titles(search(all, 'evenement')), ['Événement de nuit']);
      expect(titles(search(all, 'ana night')), ['The night shift']);
      expect(titles(search(all, 'night')), ['Night', 'The night shift']);
    });

    test('finds nothing without complaint', () {
      expect(search(all, 'zzz'), isEmpty);
      expect(search(all, '   '), isEmpty);
      expect(search(all, r'.*[('), isEmpty);
    });

    test('groups what it finds by room', () {
      final grouped = groupByRoom(search(all, 'night'));
      expect(titles(grouped.items), ['The night shift', 'Night']);
      expect([for (final row in grouped.rows) row.room?.name ?? row.item],
          ['video', 0, 'audio', 1]);
    });
  });

  test('lengths, clocks, sizes and dates read naturally', () {
    expect(spokenLength(const Duration(seconds: 40)), '40 s');
    expect(spokenLength(const Duration(minutes: 84)), '1 h 24 min');
    expect(spokenLength(const Duration(hours: 2)), '2 h');
    expect(clock(const Duration(minutes: 4, seconds: 5)), '4:05');
    expect(clock(const Duration(minutes: 4, seconds: 5), scale: const Duration(hours: 1)),
        '0:04:05');
    expect(fileSize(999999), '1 MB');
    expect(fileSize(1400000000), '1.4 GB');
    final now = DateTime(2026, 12, 25, 12);
    expect(leaving(now.add(const Duration(hours: 5)), now), 'Leaves today');
    expect(leaving(now.add(const Duration(days: 3)), now), 'Leaves in 3 days');
    expect(leaving(now.add(const Duration(days: 60)), now), isNull);
    expect(leaving(null, now), isNull);
  });
}
