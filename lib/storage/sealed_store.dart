import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:haven_native/haven_native.dart';

import '../core/bytes.dart';
import '../core/errors.dart';

/// Small named JSON documents that outlive the app.
abstract interface class DocumentStore {
  /// Null when there is nothing usable.
  Future<Object?> read(String name);
  Future<void> write(String name, Object? value);
  Future<void> delete(String name);
}

/// Documents encrypted with a key made on this TV.
///
/// What this protects: a copied folder or backup without the key file, and tampering. What it does
/// not: someone with full access to the TV, because webOS offers apps no hardware key store that
/// this project could confirm. A phone wallet connected over WalletConnect never puts a private key
/// here; the optional "Use this TV" wallet does store its 16-byte entropy here, protected only by
/// the `.device` key file beside it, so the app warns users not to hold more on it than a TV needs.
final class SealedStore implements DocumentStore {
  SealedStore._(this._folder, this._key);

  final Directory _folder;
  final Uint8List _key;

  static Future<SealedStore> open(Directory folder) async {
    try {
      await folder.create(recursive: true);
      final keyFile = File('${folder.path}/.device');
      if (await keyFile.exists()) {
        final key = await keyFile.readAsBytes();
        if (key.length == 32) return SealedStore._(folder, key);
      }
      final key = randomBytes(32);
      await _writeAtomically(keyFile, key);
      return SealedStore._(folder, key);
    } on FileSystemException catch (error) {
      throw HavenException(HavenErrorCode.storage, 'Could not open storage', cause: error);
    }
  }

  static final _namePattern = RegExp(r'^[a-z0-9][a-z0-9._-]{0,95}$');

  File _file(String name) {
    if (!_namePattern.hasMatch(name)) throw ArgumentError.value(name, 'name', 'Not a safe name');
    return File('${_folder.path}/$name.sealed');
  }

  /// Returns null when the document is missing, damaged or written by another TV.
  @override
  Future<Object?> read(String name) async {
    try {
      final bytes = await _file(name).readAsBytes();
      if (bytes.length < 28) return null;
      final plain = HavenNative.instance.aesGcmOpen(
        _key,
        Uint8List.sublistView(bytes, 0, 12),
        Uint8List.sublistView(bytes, 12),
        // Bound to its name, so one document cannot be swapped for another.
        aad: utf8Bytes(name),
      );
      return jsonDecode(utf8.decode(plain));
    } on FileSystemException {
      return null;
    } on NativeFailure {
      return null;
    } on FormatException {
      return null;
    }
  }

  @override
  Future<void> write(String name, Object? value) async {
    final nonce = randomBytes(12);
    final sealed = HavenNative.instance
        .aesGcmSeal(_key, nonce, utf8Bytes(jsonEncode(value)), aad: utf8Bytes(name));
    try {
      await _writeAtomically(_file(name), concatBytes([nonce, sealed]));
    } on FileSystemException catch (error) {
      throw HavenException(HavenErrorCode.storage, 'Could not save $name', cause: error);
    }
  }

  @override
  Future<void> delete(String name) async {
    try {
      final file = _file(name);
      if (await file.exists()) await file.delete();
    } on FileSystemException catch (error) {
      throw HavenException(HavenErrorCode.storage, 'Could not delete $name', cause: error);
    }
  }

  /// A TV can lose power at any moment, so a document is replaced in one step or not at all.
  static Future<void> _writeAtomically(File file, List<int> bytes) async {
    final temporary = File('${file.path}.tmp');
    await temporary.writeAsBytes(bytes, flush: true);
    await temporary.rename(file.path);
  }
}
