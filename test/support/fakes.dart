import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:haven_lgtv_openfilebot/access/evm.dart';
import 'package:haven_lgtv_openfilebot/access/key_service.dart';
import 'package:haven_lgtv_openfilebot/app/services.dart';
import 'package:haven_lgtv_openfilebot/arkiv/arkiv_client.dart';
import 'package:haven_lgtv_openfilebot/content/audio_tag.dart';
import 'package:haven_lgtv_openfilebot/content/content_service.dart';
import 'package:haven_lgtv_openfilebot/core/errors.dart';
import 'package:haven_lgtv_openfilebot/domain/chain.dart';
import 'package:haven_lgtv_openfilebot/domain/gate.dart';
import 'package:haven_lgtv_openfilebot/domain/media_item.dart';
import 'package:haven_lgtv_openfilebot/domain/media_kind.dart';
import 'package:haven_lgtv_openfilebot/state/library.dart';
import 'package:haven_lgtv_openfilebot/state/membership.dart';
import 'package:haven_lgtv_openfilebot/state/settings.dart';
import 'package:haven_lgtv_openfilebot/state/wallet.dart';
import 'package:haven_lgtv_openfilebot/storage/sealed_store.dart';

const community = '0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48';
const member = '0x1111111111111111111111111111111111111111';
const piece = 'bafkzcibreiam6oe7lilk6tpdqn5cqptjovg52bxzeyk2azyxzkqopwhzm3a';

final class MemoryStore implements DocumentStore {
  final documents = <String, Object?>{};

  @override
  Future<Object?> read(String name) async => documents[name];

  @override
  Future<void> write(String name, Object? value) async => documents[name] = value;

  @override
  Future<void> delete(String name) async => documents.remove(name);
}

GateRecord gateRecord({int version = 3, int threshold = 1}) => GateRecord.tryParse({
      'version': version,
      'chain': 'EthMainnet',
      'tokenAddress': community,
      'threshold': threshold,
      'epoch': 670,
      'cid': 'file',
      'encryptedAesKey': 'AAAA',
      if (version == 4) 'marketCapTarget': 1000000,
      if (version == 4) 'oracleAddress': member,
    })!;

MediaItem item(
  String title, {
  String? id,
  MediaKind kind = MediaKind.video,
  String? mime,
  GateRecord? record,
  bool recordUnreadable = false,
  DateTime? createdAt,
  DripStage? drip,
  String? creator,
}) =>
    MediaItem(
      id: id ?? title,
      owner: member,
      kind: kind,
      title: title,
      network: StorageNetwork.mainnet,
      mime: mime ??
          switch (kind) {
            MediaKind.video => 'video/mp4',
            MediaKind.audio => 'audio/mpeg',
            MediaKind.image => 'image/png',
            MediaKind.document => 'text/plain',
            MediaKind.other => 'application/zip',
          },
      pieceCid: piece,
      record: record,
      recordUnreadable: recordUnreadable,
      gate: record?.gate,
      createdAt: createdAt,
      drip: drip,
      creator: creator,
    );

final class FakeEvm implements Evm {
  FakeEvm([this.held = const {}]);

  /// By gate key. A missing key means the network did not answer.
  Map<String, BigInt> held;
  int asked = 0;

  @override
  Future<Map<String, BigInt>> balances(String address, Iterable<MembershipGate> gates) async {
    asked++;
    return {
      for (final gate in gates)
        gate.key: ?held[gate.key],
    };
  }

  @override
  Future<Map<String, String>> names(Iterable<MembershipGate> gates) async =>
      {for (final gate in gates) gate.key: 'Night Owls'};

  int decimals = 18;
  String symbol = 'NIGHT';

  @override
  Future<TokenReading?> reading(String address, MembershipGate gate) async {
    if (!held.containsKey(gate.key)) return null;
    return (held: held[gate.key], decimals: decimals, symbol: symbol);
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class FakeWallet extends ChangeNotifier implements Wallet {
  FakeWallet([this.address, this.isDevice = false]);

  @override
  String? address;

  @override
  bool isDevice;

  @override
  bool hasDeviceWallet = false;

  @override
  bool isDeviceBackedUp = false;

  @override
  bool endedByPhone = false;

  @override
  bool get isSignedIn => address != null;

  @override
  String? get walletName =>
      isDevice && address != null ? Wallet.deviceWalletName : (address != null ? 'Phone' : null);

  @override
  Null get session => null;

  List<String> words = [...List.filled(11, 'abandon'), 'about'];

  @override
  Future<({String address, bool created})> useDevice() async {
    final created = !hasDeviceWallet;
    hasDeviceWallet = true;
    isDevice = true;
    address ??= '0x9858EfFD232B4033E47d90003D41EC34EcaEda94';
    notifyListeners();
    return (address: address!, created: created);
  }

  @override
  Future<List<String>> deviceRecoveryWords() async => words;

  @override
  Future<void> markDeviceBackedUp() async {
    isDeviceBackedUp = true;
    notifyListeners();
  }

  @override
  Future<void> signOut() async {
    isDevice = false;
    address = null;
    notifyListeners();
  }

  @override
  Future<void> removeDeviceWallet() async {
    hasDeviceWallet = false;
    isDevice = false;
    isDeviceBackedUp = false;
    address = null;
    notifyListeners();
  }

  @override
  Future<String> sign(MembershipGate gate, Map<String, Object?> typedData,
          {Future<void>? cancelled}) async =>
      '0x${'11' * 64}1b';

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class FakeKeys implements KeyService {
  bool hasGrant = false;
  ({BigInt required, BigInt actual})? growth;

  /// Completed by the test when "the phone" answers.
  Completer<void> phone = Completer();
  int asked = 0;

  @override
  Future<bool> needsSignature(GateRecord record, String wallet) async => !hasGrant;

  @override
  Future<({BigInt required, BigInt actual})?> marketCap(GateRecord record) async => growth;

  @override
  Future<Uint8List> contentKey(GateRecord record,
      {required String wallet,
      required SignTypedData sign,
      bool Function()? isCancelled}) async {
    asked++;
    if (!hasGrant) await phone.future;
    return Uint8List(32);
  }

  final forgotten = <String>[];

  @override
  Future<void> forget(String wallet) async => forgotten.add(wallet.toLowerCase());

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class FakeContent implements ContentService {
  final opened = <FakeFile>[];
  String? document;
  Object? failure;

  @override
  Future<ContentFile> prepare(MediaItem item) async {
    final failure = this.failure;
    if (failure != null) throw failure;
    final file = FakeFile(item);
    if (document case final text?) file.bytes = Uint8List.fromList(text.codeUnits);
    opened.add(file);
    return file;
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class FakeFile implements ContentFile {
  FakeFile(this.item) : needsKey = item.isSealed;

  AudioTag tag = AudioTag.none;

  @override
  Future<AudioTag> audioTag() async => tag;

  @override
  final MediaItem item;

  @override
  bool needsKey;
  bool isClosed = false;
  Uint8List bytes = Uint8List.fromList('Once upon a time.\n'.codeUnits);

  @override
  Future<void> unlock(Uint8List key) async => needsKey = false;

  @override
  Future<Uint8List> readWhole({required int limit}) async => bytes;

  @override
  Future<Uri> serve() async => Uri.parse('http://127.0.0.1/fixture');

  @override
  Future<HavenException?> trouble() async => null;

  @override
  Future<BufferStatus?> bufferStatus() async => (
        length: bytes.length,
        cursor: 0,
        bufferedEnd: bytes.length,
        bufferedAhead: bytes.length,
      );

  @override
  Future<BufferStatus> warmup({int? offset, int minBytes = 512 * 1024}) async =>
      (await bufferStatus())!;

  @override
  void close() => isClosed = true;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Answers every query with the same rows.
final class FakeArkiv implements ArkivClient {
  FakeArkiv(this.rows);

  Completer<void>? pending;
  List<Map<String, Object?>> rows;
  bool offline = false;

  @override
  bool get isTestnet => false;

  @override
  Future<ArkivPage> query(String query,
          {int limit = 100, int offset = 0, bool fresh = false}) async {
    if (pending case final gate?) await gate.future;
    if (offline) throw StateError('Offline');
    return (rows: offset == 0 ? rows : const <Map<String, Object?>>[], headBlock: 1000);
  }

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// An index row as the network sends it.
Map<String, Object?> indexRow(String title, int mime, {String group = 'haven.video.full'}) => {
      'key': title,
      'owner': member,
      'creator': member,
      'createdAt': 900,
      'expiresAt': 2000000,
      'attributes': [
        {'name': 'grp', 'type': 'str', 'value': group},
        {'name': 'title', 'type': 'str', 'value': title},
        {'name': 'mime', 'type': 'i32', 'value': mime},
      ],
    };

Services fakeServices({
  FakeArkiv? index,
  List<Map<String, Object?>> rows = const [],
  FakeWallet? wallet,
  FakeEvm? evm,
  FakeKeys? keys,
  FakeContent? content,
  MemoryStore? store,
}) {
  final documents = store ?? MemoryStore();
  final settings = Settings(documents);
  final chains = evm ?? FakeEvm();
  return Services(
    settings: settings,
    places: SavedPlaces(documents, settings),
    wallet: wallet ?? FakeWallet(),
    library: Library(index ?? FakeArkiv(rows)),
    membership: Membership(chains),
    keys: keys ?? FakeKeys(),
    content: content ?? FakeContent(),
    evm: chains,
  );
}
