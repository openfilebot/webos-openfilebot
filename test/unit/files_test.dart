import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:haven_lgtv_openfilebot/content/byte_source.dart';
import 'package:haven_lgtv_openfilebot/content/car_source.dart';
import 'package:haven_lgtv_openfilebot/content/fbl_source.dart';
import 'package:haven_lgtv_openfilebot/content/fee_source.dart';
import 'package:haven_lgtv_openfilebot/content/file_locator.dart';
import 'package:haven_lgtv_openfilebot/content/media_server.dart';
import 'package:haven_lgtv_openfilebot/content/range_fetcher.dart';
import 'package:haven_lgtv_openfilebot/core/bytes.dart';
import 'package:haven_lgtv_openfilebot/core/errors.dart';
import 'package:haven_lgtv_openfilebot/domain/chain.dart';
import 'package:haven_native/haven_native.dart';

import '../support/fakes.dart';
import '../support/fixtures.dart';

void main() {
  group('files stored in many pieces', () {
    for (final shape in ['flat', 'nested']) {
      test('a $shape manifest reads as one file, from any point', () async {
        final vector = object(fixtureJson('fbl-manifest.json')[shape]);
        final pieces = {
          for (final leaf in objects(vector['leaves']))
            leaf['piece']! as String: fromHex(leaf['pieceBytesHex']! as String),
        };
        final outer =
            await CarSource.open(MemorySource(fromHex(vector['manifestPieceHex']! as String)));
        final source = await FblSource.open(outer, (piece) => MemorySource(pieces[piece]!));
        final whole = fromHex(vector['fileHex']! as String);
        expect(await source.length(), whole.length);
        expect(await source.read(0, whole.length), whole);
        for (var at = 0; at < whole.length; at++) {
          expect(await source.read(at, 1), [whole[at]]);
        }
      });
    }

    test('a manifest that was tampered with is refused', () {
      final vector = object(fixtureJson('fbl-manifest.json')['flat']);
      final bytes = fromHex(vector['manifestCarHex']! as String);
      bytes[bytes.length - 5] ^= 1;
      expect(() => FblSource.parseManifest(bytes), throwsA(isA<HavenException>()));
    });
  });

  group('encrypted files', () {
    final skip = HavenNative.isAvailable ? false : 'Needs libhaven_native.so. See README.md.';
    for (final name in [
      'empty-file-go',
      'exact-multiple-go',
      'kidless-recipient-go',
      'multi-chunk-go',
      'multi-chunk-ts',
      'multi-recipient-go',
    ]) {
      test('$name opens, as a whole and in part', () async {
        final meta = fixtureJson('fee/$name/meta.json');
        final plain = fixtureBytes('fee/$name/plaintext.bin');
        final inner = MemorySource(fixtureBytes('fee/$name/blob.bin'));
        final envelope = (await FeeSource.envelopeOf(inner))!;
        final wrapped = meta['recipients'];
        final key = wrapped == null
            ? meta['cek_hex']! as String
            : objects(wrapped)
                .map((recipient) => recipient['a256kw_kek_hex'])
                .whereType<String>()
                .first;
        final source = await FeeSource.open(inner, envelope, fromHex(key));
        expect(await source.length(), plain.length);
        expect(await source.read(0, plain.length), plain);
        if (plain.length > 4100) {
          expect(await source.read(4090, 20), plain.sublist(4090, 4110)); // Across two chunks.
        }
      }, skip: skip);
    }

    test('a file cut short is refused before anything is shown', () async {
      final blob = fixtureBytes('fee/multi-chunk-go/blob.bin');
      final meta = fixtureJson('fee/multi-chunk-go/meta.json');
      final cut = MemorySource(Uint8List.sublistView(blob, 0, blob.length - 4000));
      final envelope = (await FeeSource.envelopeOf(cut))!;
      await expectLater(() async {
        final source = await FeeSource.open(cut, envelope, fromHex(meta['cek_hex']! as String));
        await source.read(0, await source.length());
      }(), throwsA(isA<HavenException>()));
    }, skip: skip);

    test('each chunk has its own nonce, and the last says so', () {
      final base = Uint8List.fromList([1, 2, 3, 4, 5, 6, 7]);
      expect(FeeSource.chunkNonce(base, 258, isLast: true), [1, 2, 3, 4, 5, 6, 7, 0, 0, 1, 2, 1]);
    });

    test('anything else is not mistaken for one', () async {
      expect(await FeeSource.envelopeOf(MemorySource(Uint8List(64))), isNull);
    });
  });

  group('byte ranges', () {
    test('follow HTTP', () {
      final parse = MediaServer.parseRange;
      expect(parse(null, 100), (start: 0, end: 100, isPartial: false));
      expect(parse('bytes=0-', 100), (start: 0, end: 100, isPartial: true));
      expect(parse('bytes=10-19', 100), (start: 10, end: 20, isPartial: true));
      expect(parse('bytes=90-500', 100), (start: 90, end: 100, isPartial: true));
      expect(parse('bytes=-10', 100), (start: 90, end: 100, isPartial: true));
      expect(parse('bytes=100-', 100), isNull);
      expect(parse('bytes=0-1,5-6', 100), (start: 0, end: 100, isPartial: false));
    });

    test('are served to a player, and to nobody without the address', () async {
      final data = Uint8List.fromList(List.generate(700000, (i) => i % 251));
      final server = await MediaServer.start();
      server.publish(7, MemorySource(data), 'video/mp4');
      final url = server.urlOf(7);
      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      Future<(int, Uint8List)> get(Uri url, [String? range]) async {
        final request = await client.getUrl(url);
        if (range != null) request.headers.set('range', range);
        final response = await request.close();
        final body = BytesBuilder();
        await response.forEach(body.add);
        return (response.statusCode, body.takeBytes());
      }

      final (whole, body) = await get(url);
      expect(whole, 200);
      expect(body, data);
      final (part, slice) = await get(url, 'bytes=300000-300009');
      expect(part, 206);
      expect(slice, data.sublist(300000, 300010));
      expect((await get(url.replace(path: '/guess/7/media.mp4'))).$1, 404);
      server.withdraw(7);
      expect((await get(url)).$1, 404);
    });
  });

  group('fetching', () {
    late HttpServer host;
    final data = Uint8List.fromList(
        List.generate(RangeFetcher.blockSize * 2 + 1234, (i) => (i * 7) % 256));

    setUp(() async => host = await HttpServer.bind(InternetAddress.loopbackIPv4, 0));
    tearDown(() => host.close(force: true));

    void serve({bool ranges = true}) => host.listen((request) async {
          final response = request.response;
          if (request.uri.path == '/missing') {
            response.statusCode = 404;
          } else if (ranges) {
            final match =
                RegExp(r'bytes=(\d+)-(\d+)').firstMatch(request.headers.value('range')!)!;
            final start = int.parse(match.group(1)!);
            final end = min(int.parse(match.group(2)!) + 1, data.length);
            response
              ..statusCode = 206
              ..headers.set('content-range', 'bytes $start-${end - 1}/${data.length}')
              ..add(Uint8List.sublistView(data, start, end));
          } else {
            response.add(data);
          }
          await response.close();
        });

    Uri at(String path) => Uri.parse('http://127.0.0.1:${host.port}$path');

    test('moves on from a host without the file, and reads across blocks', () async {
      serve();
      final source = RangeFetcher(HttpClient(), [at('/missing'), at('/here')]);
      expect(await source.length(), data.length);
      const edge = RangeFetcher.blockSize;
      expect(await source.read(edge - 5, 10), data.sublist(edge - 5, edge + 5));
      source.close();
    });

    test('copes with a host that ignores ranges', () async {
      serve(ranges: false);
      final source = RangeFetcher(HttpClient(), [at('/here')]);
      expect(await source.read(data.length - 3, 3), data.sublist(data.length - 3));
      source.close();
    });

    test('says when nobody has the file', () async {
      serve();
      final source = RangeFetcher(HttpClient(), [at('/missing')]);
      await expectLater(
          source.length(),
          throwsA(isA<HavenException>()
              .having((error) => error.code, 'code', HavenErrorCode.pieceUnavailable)));
    });
  });

  test('a file is looked for at FilBeam first, then at each provider', () {
    const locator = FileLocator(
      owner: member,
      network: StorageNetwork.calibration,
      providers: ['https://pdp.example.org'],
      mime: 'video/mp4',
      isSealed: true,
      pieceCid: piece,
    );
    expect(locator.pieceUrls(piece).map(_text), [
      'https://$member.calibration.filbeam.io/$piece',
      'https://pdp.example.org/piece/$piece',
    ]);
    expect(
        locator
            .rootUrls('bafkreic6gi22qndoljcyl6gfqvrpkbjlr7rguo5relq6s3dwpbewjx6eme')
            .first
            .toString(),
        endsWith('?format=raw'));
    expect(
        locator
            .rootUrls('bafyreiclrfemgvxyu5w6vv5kr3sorf6ojww63l5rgtkli6icudgys755xa')
            .first
            .hasQuery,
        isFalse);
  });
}

String _text(Uri uri) => uri.toString();
