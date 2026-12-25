import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Tests run from the package's root.
Uint8List fixtureBytes(String path) => File('test/fixtures/$path').readAsBytesSync();

Map<String, Object?> fixtureJson(String path) =>
    jsonDecode(utf8.decode(fixtureBytes(path))) as Map<String, Object?>;

List<Map<String, Object?>> objects(Object? list) =>
    (list! as List<Object?>).cast<Map<String, Object?>>();

Map<String, Object?> object(Object? value) => value! as Map<String, Object?>;
