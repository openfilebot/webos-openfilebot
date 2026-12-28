import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'errors.dart';

final class HttpReply {
  const HttpReply(this.status, this.headers, this.body);

  final int status;
  final HttpHeaders headers;
  final Uint8List body;

  bool get ok => status >= 200 && status < 300;
  String get text => utf8.decode(body, allowMalformed: true);
}

/// Whole-body requests with a size limit and a deadline. Media bytes stream natively instead (see `FocByteSource`).
final class Http {
  Http({Duration connectTimeout = const Duration(seconds: 15)})
      : _client = HttpClient()
          ..connectionTimeout = connectTimeout
          ..userAgent = 'haven-lgtv/1.0';

  final HttpClient _client;

  static const _maxBody = 32 * 1024 * 1024;

  Future<HttpReply> post(
    Uri url,
    List<int> body, {
    required String contentType,
    Map<String, String> headers = const {},
    Duration timeout = const Duration(seconds: 30),
  }) =>
      _run(url, timeout, () async {
        final request = await _client.postUrl(url);
        request.headers.set(HttpHeaders.contentTypeHeader, contentType);
        headers.forEach(request.headers.set);
        request.contentLength = body.length;
        request.add(body);
        return request.close();
      });

  /// Posts JSON and returns the decoded reply. Throws unless the answer is 2xx and valid JSON.
  Future<Object?> postJson(Uri url, Object? body, {Duration timeout = const Duration(seconds: 20)}) async {
    final reply = await post(url, utf8.encode(jsonEncode(body)),
        contentType: 'application/json', timeout: timeout);
    if (!reply.ok) {
      throw HavenException(HavenErrorCode.badResponse, '${url.host} answered HTTP ${reply.status}');
    }
    try {
      return jsonDecode(reply.text);
    } on FormatException {
      throw HavenException(HavenErrorCode.badResponse, '${url.host} did not answer with JSON');
    }
  }

  Future<HttpReply> _run(
      Uri url, Duration timeout, Future<HttpClientResponse> Function() send) async {
    try {
      return await (() async {
        final response = await send();
        final body = BytesBuilder(copy: false);
        await for (final part in response) {
          body.add(part);
          if (body.length > _maxBody) {
            throw HavenException(HavenErrorCode.badResponse, '${url.host} sent too much data');
          }
        }
        return HttpReply(response.statusCode, response.headers, body.takeBytes());
      })()
          .timeout(timeout);
    } on TimeoutException catch (error) {
      throw HavenException(HavenErrorCode.network, '${url.host} took too long', cause: error);
    } on IOException catch (error) {
      // SocketException, TlsException and HttpException. Their text can include the full URL, so
      // only the host is reported.
      throw HavenException(HavenErrorCode.network, 'Could not reach ${url.host}', cause: error);
    }
  }

  void close() => _client.close(force: true);
}
