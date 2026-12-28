import 'package:flutter_test/flutter_test.dart';
import 'package:haven_lgtv_openfilebot/core/format.dart';
import 'package:haven_lgtv_openfilebot/domain/gate.dart';
import 'package:haven_lgtv_openfilebot/state/deposit.dart';

import '../support/fakes.dart';

GateRecord otherGate() => GateRecord.tryParse({
      'version': 3,
      'chain': 'EthMainnet',
      'tokenAddress': '0x000000000000000000000000000000000000dEaD',
      'threshold': 1,
      'epoch': 670,
      'cid': 'file',
      'encryptedAesKey': 'AAAA',
    })!;

void main() {
  group('communities', () {
    test('group sealed items by token and network, biggest first', () {
      final communities = communitiesOf([
        item('One', record: gateRecord(threshold: 5)),
        item('Two', record: gateRecord(threshold: 2)),
        item('Open'),
        item('Unreadable', recordUnreadable: true),
      ]);
      expect(communities, hasLength(1));
      expect(communities.single.items, 2);
      expect(communities.single.needed, BigInt.two);
    });

    test('different contracts are different communities', () {
      final communities = communitiesOf([
        item('One', record: gateRecord()),
        item('Two', record: otherGate()),
      ]);
      expect(communities, hasLength(2));
    });
  });

  group('the deposit code', () {
    final community = communitiesOf([item('One', record: gateRecord())]).single;

    test('names the token, the network, the address and what is missing', () {
      final link = community.depositLink(member, missing: BigInt.from(25));
      expect(
          link,
          'ethereum:${community.gate.contract}@1'
          '/transfer?address=$member&uint256=25');
    });

    test('never asks for less than one unit', () {
      expect(community.depositLink(member, missing: BigInt.zero),
          endsWith('uint256=1'));
    });
  });

  group('amounts', () {
    test('read as a person writes them', () {
      expect(tokenAmount(BigInt.from(1500000), 6), '1.5');
      expect(tokenAmount(BigInt.from(123456789), 6), '123.456789');
      expect(tokenAmount(BigInt.from(100), 2), '1');
      expect(tokenAmount(BigInt.from(5), 18), 'less than 0.000001');
      expect(tokenAmount(BigInt.zero, 18), '0');
      expect(tokenAmount(BigInt.from(42), 0), '42');
    });
  });
}
