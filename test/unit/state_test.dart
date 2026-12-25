import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:haven_lgtv_openfilebot/access/key_service.dart';
import 'package:haven_lgtv_openfilebot/core/errors.dart';
import 'package:haven_lgtv_openfilebot/domain/media_item.dart';
import 'package:haven_lgtv_openfilebot/domain/media_kind.dart';
import 'package:haven_lgtv_openfilebot/remote/item_cursor.dart';
import 'package:haven_lgtv_openfilebot/state/opening.dart';
import 'package:haven_lgtv_openfilebot/state/settings.dart';
import 'package:haven_lgtv_openfilebot/state/wallet.dart';
import 'package:haven_native/haven_native.dart';

import '../support/fakes.dart';

void main() {
  group('the PIN', () {
    test('locks at start, opens, and makes guessing slow even after a restart', () async {
      final store = MemoryStore();
      var now = DateTime(2026);
      final first = Settings(store, now: () => now);
      await first.setPin('1234');
      expect((store.documents['settings']! as Map).values, isNot(contains('1234')));

      final settings = Settings(store, now: () => now);
      await settings.load();
      expect(settings.isLocked, isTrue);
      for (var i = 0; i < 4; i++) {
        expect(await settings.tryPin('0000'), PinAnswer.wrong);
      }
      expect(await settings.tryPin('0000'), PinAnswer.wait);

      final again = Settings(store, now: () => now);
      await again.load();
      expect(await again.tryPin('1234'), PinAnswer.wait);
      now = now.add(const Duration(seconds: 61));
      expect(await again.tryPin('1234'), PinAnswer.right);
      expect(again.isLocked, isFalse);
      again.lock();
      expect(again.isLocked, isTrue);
    });
  });

  group('saved places', () {
    late Settings settings;
    late SavedPlaces places;
    const hour = Duration(hours: 1);

    setUp(() {
      final store = MemoryStore();
      settings = Settings(store);
      places = SavedPlaces(store, settings);
    });

    test('are kept in the middle, and dropped at the start and the end', () async {
      await places.save('a', const Duration(minutes: 20), hour);
      expect(places.of('a')!.at, const Duration(minutes: 20));
      await places.save('a', const Duration(minutes: 59), hour);
      expect(places.of('a'), isNull);
      await places.save('b', const Duration(seconds: 5), hour);
      expect(places.of('b'), isNull);
    });

    test('are neither kept nor offered when switched off', () async {
      await places.save('a', const Duration(minutes: 20), hour);
      await settings.setRemembersPlaces(false);
      expect(places.of('a'), isNull);
      await places.save('b', const Duration(minutes: 20), hour);
      await settings.setRemembersPlaces(true);
      expect(places.of('b'), isNull);
    });
  });

  group('a door', () {
    final sealed = item('Members', record: gateRecord());
    final key = gateRecord().gate.key;

    Future<Opening> open(MediaItem item,
        {FakeWallet? wallet, FakeEvm? evm, FakeKeys? keys, FakeContent? content}) async {
      final services = fakeServices(wallet: wallet, evm: evm, keys: keys, content: content);
      await services.membership.check(services.wallet.address, [
        if (item.gate case final gate?) gate,
      ]);
      final opening = services.opening(item);
      addTearDown(opening.dispose);
      await opening.begin();
      return opening;
    }

    void expectShut(Opening opening, ShutReason reason) => expect(
        opening.state, isA<DoorShut>().having((state) => state.reason, 'reason', reason));

    test('opens for anyone when the file is public', () async {
      final opening = await open(item('Open'));
      expect(opening.state, isA<DoorOpen>());
    });

    test('gives each refusal its own reason', () async {
      expectShut(await open(sealed), ShutReason.signIn);
      expectShut(await open(sealed, wallet: FakeWallet(member), evm: FakeEvm({key: BigInt.zero})),
          ShutReason.notMember);
      expectShut(await open(sealed, wallet: FakeWallet(member)), ShutReason.couldNotCheck);
      expectShut(await open(item('Future', recordUnreadable: true)), ShutReason.newerVersion);
      expectShut(await open(item('Zip', kind: MediaKind.other)), ShutReason.notForTv);
    });

    test('says a premiere is not open yet before troubling the phone', () async {
      final keys = FakeKeys()..growth = (required: BigInt.two, actual: BigInt.one);
      final record = gateRecord(version: 4);
      final opening = await open(item('Part 2', record: record),
          wallet: FakeWallet(member), evm: FakeEvm({key: BigInt.one}), keys: keys);
      expectShut(opening, ShutReason.notYetOpen);
      expect(keys.asked, 0);
    });

    test('finds the file before asking for a signature', () async {
      final keys = FakeKeys();
      final content = FakeContent()
        ..failure = const HavenException(HavenErrorCode.pieceUnavailable, '');
      final opening = await open(sealed,
          wallet: FakeWallet(member), evm: FakeEvm({key: BigInt.one}), keys: keys, content: content);
      expect(opening.state, isA<DoorFailed>());
      expect(keys.asked, 0);
    });

    test('asks the phone only after the person agrees', () async {
      final keys = FakeKeys();
      final opening = await open(sealed,
          wallet: FakeWallet(member), evm: FakeEvm({key: BigInt.one}), keys: keys);
      expect(opening.state, isA<DoorAskPhone>());
      expect(keys.asked, 0);
      final asking = opening.askPhone();
      expect(keys.asked, 1);
      keys.phone.complete();
      await asking;
      expect(opening.state, isA<DoorOpen>());
    });

    test('needs no phone again while the community is unlocked', () async {
      final opening = await open(sealed,
          wallet: FakeWallet(member),
          evm: FakeEvm({key: BigInt.one}),
          keys: FakeKeys()..hasGrant = true);
      expect(opening.state, isA<DoorOpen>());
    });

    test('signs locally without asking for a phone when using this TV’s wallet', () async {
      final keys = FakeKeys()..phone.complete();
      final opening = await open(sealed,
          wallet: FakeWallet(member, true),
          evm: FakeEvm({key: BigInt.one}),
          keys: keys);
      expect(opening.state, isA<DoorOpen>());
      expect(keys.asked, 1);
    });

    test('closes a file nobody took', () async {
      final content = FakeContent();
      final services = fakeServices(
          wallet: FakeWallet(member), evm: FakeEvm({key: BigInt.one}), content: content);
      await services.membership.check(member, [sealed.gate!]);
      final opening = services.opening(sealed);
      await opening.begin();
      opening.dispose();
      expect(content.opened.single.isClosed, isTrue);
    });
  });

  test('a failed check leaves the last answer standing, and never says "not a member"', () async {
    final sealed = item('Members', record: gateRecord());
    final evm = FakeEvm({sealed.gate!.key: BigInt.one});
    final membership = fakeServices(evm: evm).membership;
    await membership.check(member, [sealed.gate!]);
    expect(membership.accessOf(sealed), Access.member);
    evm.held = {};
    await membership.check(member, [sealed.gate!]);
    expect(membership.accessOf(sealed), Access.member);
    await membership.check('0x2222222222222222222222222222222222222222', [sealed.gate!]);
    expect(membership.accessOf(sealed), Access.unknown);
  });

  group('the cursor', () {
    test('stops at the ends', () {
      final cursor = ItemCursor(count: 3);
      expect(cursor.moveBy(-1), isFalse);
      expect(cursor.moveBy(5), isTrue);
      expect(cursor.index, 2);
      expect(cursor.moveBy(1), isFalse);
      cursor.resize(2);
      expect(cursor.index, 1);
      cursor.resize(0);
      expect(cursor.isEmpty, isTrue);
    });

    test('lends the light to the pointer, and carries on from there', () {
      final cursor = ItemCursor(count: 5)..hover(3);
      expect((cursor.lit, cursor.index), (3, 0));
      cursor.hover(null);
      expect(cursor.lit, 0);
      cursor
        ..hover(3)
        ..settle()
        ..moveBy(1);
      expect(cursor.index, 4);
    });
  });

  group('device wallet', () {
    final skip = HavenNative.isAvailable ? false : 'Needs libhaven_native.so. See README.md.';

    test('creates, restores, exports 12 words, signs HavenAOL requests, and refuses others',
        () async {
      final store = MemoryStore();
      final keys = FakeKeys();
      final wallet = Wallet(store: store, keys: keys);

      final created = await wallet.useDevice();
      expect(created.created, isTrue);
      expect(wallet.isSignedIn, isTrue);
      expect(wallet.isDevice, isTrue);
      expect(wallet.walletName, Wallet.deviceWalletName);
      expect(wallet.address, created.address);
      expect(created.address, startsWith('0x'));
      expect(created.address, hasLength(42));

      final words = await wallet.deviceRecoveryWords();
      expect(words, hasLength(12));
      expect(wallet.isDeviceBackedUp, isFalse);
      await wallet.markDeviceBackedUp();
      expect(wallet.isDeviceBackedUp, isTrue);

      final record = gateRecord();
      final typed = KeyService.typedDataFor(
        record,
        wallet: created.address,
        transportKey: Uint8List(48),
        nonce: BigInt.one,
      );
      final sig = await wallet.sign(record.gate, typed);
      expect(sig, startsWith('0x'));
      expect(sig, hasLength(132));

      final wrongDomain = {
        ...typed,
        'domain': {'name': 'Permit', 'chainId': record.chain.id, 'verifyingContract': member},
      };
      await expectLater(
        wallet.sign(record.gate, wrongDomain),
        throwsA(isA<HavenException>()
            .having((e) => e.code, 'code', HavenErrorCode.keyRejected)),
      );

      final restored = Wallet(store: store, keys: FakeKeys());
      await restored.restore();
      expect(restored.isDevice, isTrue);
      expect(restored.address, created.address);
      expect(restored.isDeviceBackedUp, isTrue);

      await wallet.signOut();
      expect(wallet.isSignedIn, isFalse);
      expect(wallet.hasDeviceWallet, isTrue);
      expect(keys.forgotten, contains(created.address.toLowerCase()));

      final reused = await wallet.useDevice();
      expect(reused.created, isFalse);
      expect(reused.address, created.address);

      await wallet.removeDeviceWallet();
      expect(wallet.isSignedIn, isFalse);
      expect(wallet.hasDeviceWallet, isFalse);
    }, skip: skip);
  });
}
