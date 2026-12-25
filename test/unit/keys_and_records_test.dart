import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter_test/flutter_test.dart';
import 'package:haven_lgtv_openfilebot/access/evm.dart';
import 'package:haven_lgtv_openfilebot/access/key_service.dart';
import 'package:haven_lgtv_openfilebot/content/storage_hosts.dart';
import 'package:haven_lgtv_openfilebot/core/bytes.dart';
import 'package:haven_lgtv_openfilebot/core/keccak.dart';
import 'package:haven_lgtv_openfilebot/domain/gate.dart';

import '../support/fixtures.dart';

void main() {
  test('contract functions are named as Ethereum names them', () {
    expect(functionSelector('balanceOf(address)'), '0x70a08231');
    expect(functionSelector('decimals()'), '0x313ce567');
  });

  for (final version in [3, 4]) {
    final file = fixtureJson('derivation-v$version-vectors.json');

    test('version $version signs the type the canister expects', () {
      final constants = object(file['constants']);
      final hash = toHex(keccak256(utf8Bytes(constants['eip712TypeString']! as String)));
      expect(hash, constants['eip712TypehashHex']);
    });

    for (final vector in objects(file['vectors'])) {
      if (vector['kind'] != 'positive') continue;
      test('version $version derivation: ${vector['name']}', () {
        final input = object(vector['input']);
        final record = GateRecord.tryParse({
          'version': version,
          'chain': input['chain'],
          'tokenAddress': input['tokenAddress'],
          'threshold': input['threshold'],
          'epoch': input['epoch'],
          'encryptedAesKey': 'AAAA',
          if (version == 4) 'marketCapTarget': input['marketCapTarget'],
          if (version == 4) 'oracleAddress': input['tokenAddress'],
        });
        final expected = object(vector['expected']);
        final text = KeyService.derivationText(record!);
        expect(text, expected['preimageUtf8']);
        expect(sha256.convert(utf8.encode(text)).toString(), expected['derivationInputHex']);
      });
    }
  }

  group('gate records', () {
    Map<String, Object?> valid() => {
          'version': 3,
          'chain': 'EthMainnet',
          'tokenAddress': '0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48',
          'threshold': '1',
          'epoch': 670,
          'encryptedAesKey': 'AAAA',
        };

    test('keep the upper and lower case of an address, which is part of the key', () {
      expect(GateRecord.tryParse(jsonEncode(valid()))!.gate.contract,
          '0xA0b86991c6218b36c1d19D4a2e9Eb0cE3606eB48');
    });

    test('are refused when they contradict the index or name an unknown chain', () {
      expect(GateRecord.tryParse(valid(), declaredType: 4), isNull);
      expect(GateRecord.tryParse({...valid(), 'chain': 'Nowhere'}), isNull);
      expect(GateRecord.tryParse({...valid(), 'version': 9}), isNull);
      expect(GateRecord.tryParse('{'), isNull);
    });
  });

  group('contract answers', () {
    String word(int value) => value.toRadixString(16).padLeft(64, '0');

    test('a string and an old bytes32 name both decode', () {
      final name = toHex(utf8.encode('Night Owls'));
      expect(Evm.decodeText('0x${word(32)}${word(10)}${name.padRight(64, '0')}'), 'Night Owls');
      expect(Evm.decodeText('0x${name.padRight(64, '0')}'), 'Night Owls');
    });

    test('nonsense is no name, not a crash', () {
      expect(Evm.decodeText(null), isNull);
      expect(Evm.decodeText('0x'), isNull);
      expect(Evm.decodeText('0x${word(32)}${'f' * 64}'), isNull);
    });

    test('provider lists and addresses are read from raw replies', () {
      expect(StorageHosts.decodeUintArray('0x${word(32)}${word(2)}${word(4)}${word(9)}'),
          [BigInt.from(4), BigInt.from(9)]);
      expect(StorageHosts.decodeUintArray('0x${word(32)}${word(5)}${word(4)}'), isEmpty);
      final text = toHex(utf8.encode('\u0001https://pdp.example.org/\u0000http://localhost:80'));
      expect(StorageHosts.serviceUrls('0x$text'), {'https://pdp.example.org'});
    });
  });
}
