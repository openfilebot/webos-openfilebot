import 'dart:async';
import 'dart:io';
import 'dart:math';

import '../core/bytes.dart';
import '../core/debug_log.dart';
import '../core/errors.dart';
import 'byte_source.dart';

/// Lets the TV's player read an open file, and seek in it, as if it were on a web server.
///
/// Only this TV can connect, on a port the system picks, and the address has a random part that
/// changes with every start. Decrypted bytes pass through memory and never reach the disk.
final class MediaServer {
  MediaServer._(this._server, this._secret) {
    _server.listen(_serve, onError: (Object _) {});
  }

  final HttpServer _server;
  final String _secret;
  final _files = <int, _Served>{};

  static const _step = 256 * 1024;

  /// A player opens a new connection to seek. Older ones it has given up on are stopped, so they do
  /// not go on fetching and decrypting for nobody.
  static const _maxStreams = 3;

  static Future<MediaServer> start() async => MediaServer._(
      await HttpServer.bind(InternetAddress.loopbackIPv4, 0), toHex(randomBytes(16)));

  void publish(int file, ByteSource source, String mime) =>
      _files[file] = _Served(source, mime);

  void withdraw(int file) {
    for (final stream in _files.remove(file)?.streams ?? const <_Stream>[]) {
      stream.stop();
    }
  }

  /// Some players choose a demuxer by extension, so the address ends in one.
  Uri urlOf(int file) => Uri.parse(
      'http://127.0.0.1:${_server.port}/$_secret/$file/media.${_extension(_files[file]!.mime)}');

  /// Why the last read failed. The player itself only sees a dropped connection.
  HavenException? troubleWith(int file) => _files[file]?.trouble;

  void clearTrouble(int file) => _files[file]?.trouble = null;

  Future<void> _serve(HttpRequest request) async {
    final response = request.response;
    final served = _find(request.uri);
    try {
      if (served == null || (request.method != 'GET' && request.method != 'HEAD')) {
        response.statusCode = served == null ? HttpStatus.notFound : HttpStatus.methodNotAllowed;
        await response.close();
        return;
      }
      final length = await served.source.length();
      final asked = request.headers.value(HttpHeaders.rangeHeader);
      final range = parseRange(asked, length);
      response.headers
        ..set(HttpHeaders.acceptRangesHeader, 'bytes')
        ..set(HttpHeaders.cacheControlHeader, 'no-store')
        ..set(HttpHeaders.contentTypeHeader, served.mime);
      if (range == null) {
        response.statusCode = HttpStatus.requestedRangeNotSatisfiable;
        response.headers.set(HttpHeaders.contentRangeHeader, 'bytes */$length');
        await response.close();
        return;
      }
      if (range.isPartial) {
        response.statusCode = HttpStatus.partialContent;
        response.headers
            .set(HttpHeaders.contentRangeHeader, 'bytes ${range.start}-${range.end - 1}/$length');
      }
      response
        ..contentLength = range.end - range.start
        ..persistentConnection = false;
      if (request.method == 'HEAD') {
        await response.close();
        return;
      }
      await _stream(served, response, range.start, range.end);
    } on HavenException catch (error) {
      served?.trouble = error;
      unawaited(DebugLog.line('serve read ${error.code} ${error.detail}'));
      response.statusCode = HttpStatus.badGateway;
      await response.close().catchError((Object _) => null);
    } on Exception {
      // The player went away, which it does on every seek.
    }
  }

  /// Takes over the socket. `HttpResponse` hides a client that has gone, and this must not go on
  /// decrypting for one.
  Future<void> _stream(_Served served, HttpResponse response, int start, int end) async {
    final socket = await response.detachSocket();
    try {
      socket.setOption(SocketOption.tcpNoDelay, true);
    } on SocketException {
      // Loopback optimization only.
    }
    final stream = _Stream(socket);
    unawaited(socket.done.then((_) => stream.stop(), onError: (Object _) => stream.stop()));
    served.streams.add(stream);
    if (served.streams.length > _maxStreams) served.streams.removeAt(0).stop();
    try {
      for (var at = start; at < end && !stream.stopped;) {
        final chunk = await served.source.read(at, min(_step, end - at));
        served.trouble = null;
        if (stream.stopped) return;
        socket.add(chunk);
        await socket.flush(); // Waits for the player, so nothing piles up in memory.
        at += chunk.length;
      }
      if (!stream.stopped) await socket.close();
    } on HavenException catch (error) {
      served.trouble = error;
      unawaited(DebugLog.line('stream read ${error.code} ${error.detail}'));
    } on Exception {
      // As above: the player closed the connection.
    } finally {
      served.streams.remove(stream);
      stream.stop();
    }
  }

  _Served? _find(Uri uri) {
    final parts = uri.pathSegments;
    if (parts.length != 3 || parts.first != _secret) return null;
    return _files[int.tryParse(parts[1])];
  }

  /// The bytes to send, with [end] exclusive, or null when the range lies outside the file. A
  /// header this cannot read is ignored, as HTTP allows, and the whole file is sent.
  static ({int start, int end, bool isPartial})? parseRange(String? header, int length) {
    final whole = (start: 0, end: length, isPartial: false);
    final match = header == null ? null : _range.firstMatch(header.trim());
    if (match == null) return whole;
    final first = int.tryParse(match.group(1)!);
    final last = int.tryParse(match.group(2)!);
    if (first == null) {
      if (last == null) return whole;
      if (last == 0 || length == 0) return null;
      return (start: max(0, length - last), end: length, isPartial: true);
    }
    if (last != null && last < first) return whole;
    if (first >= length) return null;
    return (start: first, end: last == null ? length : min(last + 1, length), isPartial: true);
  }

  static final _range = RegExp(r'^bytes=(\d*)-(\d*)$');

  static String _extension(String mime) => switch (mime) {
        'video/mp4' => 'mp4',
        'video/webm' => 'webm',
        'video/quicktime' => 'mov',
        'video/x-matroska' => 'mkv',
        'audio/mpeg' => 'mp3',
        'audio/wav' => 'wav',
        'audio/ogg' => 'ogg',
        'audio/flac' => 'flac',
        'audio/mp4' => 'm4a',
        'audio/aac' => 'aac',
        _ => 'bin',
      };
}

final class _Served {
  _Served(this.source, this.mime);

  final ByteSource source;
  final String mime;
  final streams = <_Stream>[];
  HavenException? trouble;
}

final class _Stream {
  _Stream(this._socket);

  final Socket _socket;
  bool stopped = false;

  void stop() {
    if (stopped) return;
    stopped = true;
    _socket.destroy();
  }
}
