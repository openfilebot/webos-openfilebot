import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:haven_lgtv_openfilebot/arkiv/arkiv_client.dart';
import 'package:haven_lgtv_openfilebot/core/http.dart';

void main() {
  group('ArkivClient', () {
    late HttpServer server;
    late ArkivClient client;
    var requests = 0;

    setUp(() async {
      requests = 0;
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        requests++;
        await request.fold<List<int>>([], (all, chunk) => all..addAll(chunk));
        request.response
          ..statusCode = 200
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({
            'jsonrpc': '2.0',
            'id': 1,
            'result': {
              'data': [
                {'key': '0xabc', 'owner': '0xowner', 'creator': '0xowner'},
              ],
              'blockNumber': '0x10',
            },
          }));
        await request.response.close();
      });
      client = ArkivClient(
          http: Http(), endpoint: 'http://127.0.0.1:${server.port}', apiKey: 'test-key');
    });

    tearDown(() async {
      client.http.close();
      await server.close(force: true);
    });

    test('query answers and releases its slot', () async {
      final page = await client.query("grp = str('haven.video.full')");
      expect(page.rows, hasLength(1));
      expect(page.headBlock, 16);
      expect(requests, 1);
    });

    test('a second different query also answers', () async {
      // Regression: the in-flight cleanup used to deadlock every request.
      await client.query("grp = str('haven.video.full')");
      final page = await client.query("grp = str('haven.audio.full')");
      expect(page.rows, hasLength(1));
      expect(requests, 2);
    });

    test('identical queries share one request', () async {
      final results = await Future.wait([
        client.query("grp = str('haven.video.full')"),
        client.query("grp = str('haven.video.full')"),
      ]);
      expect(results.first.rows, hasLength(1));
      expect(requests, 1);
    });
  });
}
