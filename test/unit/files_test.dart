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
import 'package:haven_lgtv_openfilebot/content/foc_source.dart';
import 'package:haven_lgtv_openfilebot/content/stream_buffer.dart';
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

  group('native foc streaming source', () {
    final data = Uint8List.fromList(List.generate(100000, (i) => (i * 7) % 256));

    test('reads across the native stream without materialising it in Dart', () async {
      final stream = _FakePieceStream(data);
      final source = FocByteSource(stream);
      expect(await source.length(), data.length);
      expect(await source.read(99990, 10), data.sublist(99990));
      expect(stream.reads, [(99990, 10)]);
      source.close();
      expect(stream.closed, isTrue);
    });

    test('a native failure becomes pieceUnavailable, never a CDN fallback', () async {
      final source = FocByteSource(_FakePieceStream(data, fail: true));
      await expectLater(
          source.length(),
          throwsA(isA<HavenException>()
              .having((error) => error.code, 'code', HavenErrorCode.pieceUnavailable)));
    });

    test('short native reads are rejected', () async {
      final source = FocByteSource(_FakePieceStream(data, short: true));
      await expectLater(
          source.read(0, 10),
          throwsA(isA<HavenException>()
              .having((error) => error.code, 'code', HavenErrorCode.badResponse)));
    });
  });

  group('stream buffer', () {
    test('keeps filling ahead while playback is paused, and ignores tail metadata probes',
        () async {
      const pageSize = 64 * 1024;
      final raw = Uint8List.fromList(List.generate(pageSize * 12, (i) => (i * 3) % 251));
      final buffer = StreamBuffer(
        MemorySource(raw),
        pageSize: pageSize,
        aheadPages: 4,
        behindPages: 1,
      );
      addTearDown(buffer.close);

      // Read a small slice at byte 0 and then pause (no further reads).
      expect(await buffer.read(0, 1024), raw.sublist(0, 1024));
      await Future<void>.delayed(const Duration(milliseconds: 30));

      final afterPause = buffer.status!;
      expect(afterPause.cursor, 1024);
      expect(afterPause.bufferedEnd, 4 * pageSize);
      expect(afterPause.bufferedAhead, 4 * pageSize - 1024);

      // A demuxer probe of the last kilobyte (moov / Cues) must not move the forward cursor.
      final tailAt = raw.length - 1024;
      expect(await buffer.read(tailAt, 1024), raw.sublist(tailAt));
      expect(buffer.status!.cursor, 1024);
      expect(buffer.status!.bufferedEnd, 4 * pageSize);
    });

    test('slides its window across a long stream without losing data', () async {
      const pageSize = 16 * 1024;
      final raw = Uint8List.fromList(List.generate(pageSize * 15 + 777, (i) => (i * 11) % 253));
      final buffer = StreamBuffer(
        MemorySource(raw),
        pageSize: pageSize,
        aheadPages: 3,
        behindPages: 1,
      )..start();
      addTearDown(buffer.close);

      for (var at = 0; at < raw.length; at += 10000) {
        final take = min(10000, raw.length - at);
        expect(await buffer.read(at, take), raw.sublist(at, at + take));
      }
      expect(buffer.status!.bufferedEnd, raw.length);
    });

    test('prefetches past the retained window so a pause keeps building a lead', () async {
      const pageSize = 16 * 1024;
      final raw = Uint8List.fromList(List.generate(pageSize * 20, (i) => (i * 13) % 251));
      final source = _CountingSource(raw);
      final buffer = StreamBuffer(
        source,
        pageSize: pageSize,
        aheadPages: 2,
        behindPages: 1,
        parallelPages: 2,
        prefetchPages: 10,
      )..start();
      addTearDown(buffer.close);

      // The pump must fetch well past the two pages it can hold in memory,
      // and those fetched pages must count as buffered: the source behind
      // this buffer re-serves them from its own sealed spill.
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while ((buffer.status?.bufferedEnd ?? 0) < 10 * pageSize) {
        if (DateTime.now().isAfter(deadline)) {
          fail('prefetch stalled at ${buffer.status?.bufferedEnd ?? 0} of ${10 * pageSize} bytes');
        }
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(source.fetchedPages, containsAll(<int>[0, 1, 5, 9]));

      // A page that was only prefetched still reads back correctly.
      expect(await buffer.read(8 * pageSize, 1024), raw.sublist(8 * pageSize, 8 * pageSize + 1024));
    });

    test('prefetch follows a seek instead of filling from the old position', () async {
      const pageSize = 16 * 1024;
      final raw = Uint8List.fromList(List.generate(pageSize * 40, (i) => (i * 17) % 251));
      final source = _CountingSource(raw);
      final buffer = StreamBuffer(
        source,
        pageSize: pageSize,
        aheadPages: 2,
        behindPages: 1,
        parallelPages: 2,
        prefetchPages: 6,
      )..start();
      addTearDown(buffer.close);

      expect(await buffer.read(30 * pageSize, 1024),
          raw.sublist(30 * pageSize, 30 * pageSize + 1024));
      final deadline = DateTime.now().add(const Duration(seconds: 5));
      while (!source.fetchedPages.contains(35)) {
        if (DateTime.now().isAfter(deadline)) {
          fail('prefetch did not follow the seek; fetched ${source.fetchedPages}');
        }
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
      expect(buffer.status!.cursor, 30 * pageSize + 1024);
    });

    test('fetches read-ahead pages concurrently, not one at a time', () async {
      const pageSize = 16 * 1024;
      final raw = Uint8List.fromList(List.generate(pageSize * 12, (i) => (i * 7) % 251));
      final source = _DelayedSource(raw, const Duration(milliseconds: 20));
      final buffer = StreamBuffer(
        source,
        pageSize: pageSize,
        aheadPages: 8,
        behindPages: 1,
      )..start();
      addTearDown(buffer.close);

      // One small foreground read, then the pump alone must fill the window.
      expect(await buffer.read(0, 1024), raw.sublist(0, 1024));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(buffer.status!.bufferedEnd, 8 * pageSize);
      expect(source.peakInFlight, greaterThanOrEqualTo(3),
          reason: 'read-ahead pages must overlap, peak was ${source.peakInFlight}');
    });
  });

  test('a file locator names no host: providers are discovered natively', () {
    const locator = FileLocator(
      network: StorageNetwork.calibration,
      focCacheDir: '/tmp/foc-cache',
      mime: 'video/mp4',
      isSealed: true,
      pieceCid: piece,
      sizeBytes: 42,
    );
    expect(locator.calibration, isTrue);
    expect(locator.pieceCid, piece);
    expect(locator.sizeBytes, 42);
  });
}


/// A source that records which pages it was asked for.
final class _CountingSource implements ByteSource {
  _CountingSource(this._data);

  final Uint8List _data;
  final fetchedPages = <int>{};

  @override
  Future<int> length() async => _data.length;

  @override
  Future<Uint8List> read(int offset, int count) async {
    checkRange(offset, count, _data.length);
    // Tests use a 16 KiB page size; a page-aligned full-page read is a fetch.
    fetchedPages.add(offset ~/ (16 * 1024));
    return Uint8List.sublistView(_data, offset, offset + count);
  }

  @override
  void close() {}
}

/// A source whose reads take real time, recording how many overlapped.
final class _DelayedSource implements ByteSource {
  _DelayedSource(this._data, this._delay);

  final Uint8List _data;
  final Duration _delay;
  int _inFlight = 0;
  int peakInFlight = 0;

  @override
  Future<int> length() async => _data.length;

  @override
  Future<Uint8List> read(int offset, int count) async {
    checkRange(offset, count, _data.length);
    _inFlight++;
    if (_inFlight > peakInFlight) peakInFlight = _inFlight;
    try {
      await Future<void>.delayed(_delay);
      return Uint8List.sublistView(_data, offset, offset + count);
    } finally {
      _inFlight--;
    }
  }

  @override
  void close() {}
}

final class _FakePieceStream implements PieceStream {
  _FakePieceStream(this._data, {this.fail = false, this.short = false});

  final Uint8List _data;
  final bool fail;
  final bool short;
  final reads = <(int, int)>[];
  bool closed = false;

  @override
  int length() {
    if (fail) throw StateError('no provider');
    return _data.length;
  }

  @override
  Uint8List read(int offset, int count) {
    if (fail) throw StateError('no provider');
    reads.add((offset, count));
    final bytes = _data.sublist(offset, offset + count);
    return short ? Uint8List.fromList(bytes.sublist(0, count - 1)) : bytes;
  }

  @override
  void close() => closed = true;
}
