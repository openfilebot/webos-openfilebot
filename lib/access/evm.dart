import 'dart:convert';
import 'dart:typed_data';

import '../app/config.dart';
import '../core/bytes.dart';
import '../core/errors.dart';
import '../core/http.dart';
import '../core/keccak.dart';
import '../domain/chain.dart';
import '../domain/gate.dart';

/// What a token says about itself at one address. Any field may be null: the contract did not
/// answer that question.
typedef TokenReading = ({BigInt? held, int? decimals, String? symbol});

/// Read-only contract calls. Nothing here can sign or send.
interface class Evm {
  Evm(this.http);

  final Http http;

  static const _rpc = {
    HavenChain.ethereum: AppConfig.rpcEthereum,
    HavenChain.base: AppConfig.rpcBase,
    HavenChain.arbitrum: AppConfig.rpcArbitrum,
    HavenChain.optimism: AppConfig.rpcOptimism,
    HavenChain.sepolia: AppConfig.rpcSepolia,
  };

  static const _batch = 50;
  static final _balanceOf = functionSelector('balanceOf(address)');
  static final _name = functionSelector('name()');
  static final _decimals = functionSelector('decimals()');
  static final _symbol = functionSelector('symbol()');

  /// The wallet's balance for each gate, by [MembershipGate.key].
  ///
  /// A balance that could not be read is left out. An unreachable network says nothing about what
  /// someone owns, so it must not be shown as "not a member".
  Future<Map<String, BigInt>> balances(String address, Iterable<MembershipGate> gates) async =>
      isEvmAddress(address)
          ? _askEach(gates, '$_balanceOf${word(address)}', decodeUint)
          : const {};

  /// What each community calls itself, by [MembershipGate.key]. Unreadable names are left out.
  Future<Map<String, String>> names(Iterable<MembershipGate> gates) =>
      _askEach(gates, _name, decodeText);

  /// [address]'s balance of [gate]'s token, plus the token's decimals and symbol: three questions
  /// in one request. Null when the network could not be reached; a question the contract cannot
  /// answer is null in its place.
  Future<TokenReading?> reading(String address, MembershipGate gate) async {
    final rpc = _rpc[gate.chain];
    if (rpc == null || !isEvmAddress(address)) return null;
    try {
      final replies = await call(Uri.parse(rpc), [
        (to: gate.contract, data: '$_balanceOf${word(address)}'),
        (to: gate.contract, data: _decimals),
        (to: gate.contract, data: _symbol),
      ]);
      return (
        held: decodeUint(replies[0]),
        decimals: _small(replies[1]),
        symbol: decodeText(replies[2]),
      );
    } on HavenException {
      return null;
    }
  }

  /// An ABI `uint8`-ish answer: small enough to be decimals, anything bigger is not.
  static int? _small(String? hex) {
    final value = decodeUint(hex);
    return value != null && value <= BigInt.from(77) ? value.toInt() : null;
  }

  /// Puts one question to every distinct contract. Anything unanswered is absent from the result.
  Future<Map<String, T>> _askEach<T extends Object>(
      Iterable<MembershipGate> gates, String data, T? Function(String? hex) decode) async {
    final contracts = <HavenChain, Set<String>>{};
    for (final gate in gates) {
      (contracts[gate.chain] ??= {}).add(gate.contract.toLowerCase());
    }
    final out = <String, T>{};
    Future<void> ask(HavenChain chain, List<String> batch) async {
      try {
        final replies =
            await call(Uri.parse(_rpc[chain]!), [for (final to in batch) (to: to, data: data)]);
        for (final (index, reply) in replies.indexed) {
          final value = decode(reply);
          if (value != null) out['${chain.variant}:${batch[index]}'] = value;
        }
      } on HavenException {
        // Only this batch is unknown.
      }
    }

    await Future.wait([
      for (final MapEntry(key: chain, value: all) in contracts.entries)
        for (var start = 0; start < all.length; start += _batch)
          ask(chain, all.skip(start).take(_batch).toList()),
    ]);
    return out;
  }

  /// Runs `eth_call`s as one JSON-RPC batch. A call that failed is null in its place.
  Future<List<String?>> call(Uri rpc, List<({String to, String data})> calls) async {
    final requests = [
      for (final (index, call) in calls.indexed)
        {
          'jsonrpc': '2.0',
          'id': index,
          'method': 'eth_call',
          'params': [
            {'to': call.to, 'data': call.data},
            'latest',
          ],
        },
    ];
    // A single call goes on its own: not every node accepts batches.
    final reply = await http.postJson(rpc, requests.length == 1 ? requests.single : requests);
    final out = List<String?>.filled(calls.length, null);
    // Batches may come back in any order.
    for (final entry in reply is List ? reply : [reply]) {
      if (entry case {'id': final int id, 'result': final String result}
          when id >= 0 && id < out.length && tryFromHex(result) != null) {
        out[id] = result;
      }
    }
    return out;
  }

  /// One ABI `uint256`, or null when the contract answered with anything else.
  static BigInt? decodeUint(String? hex) =>
      hex == null || hex.length != 66 ? null : BigInt.tryParse(hex.substring(2), radix: 16);

  /// An ABI `string`, or the `bytes32` that some older contracts return instead.
  static String? decodeText(String? hex) {
    final bytes = hex == null ? null : tryFromHex(hex);
    if (bytes == null || bytes.length < 32) return null;
    var text = bytes;
    if (bytes.length >= 64) {
      final length = BigInt.parse(toHex(Uint8List.sublistView(bytes, 32, 64)), radix: 16);
      if (length > BigInt.from(bytes.length - 64)) return null;
      text = Uint8List.sublistView(bytes, 64, 64 + length.toInt());
    }
    final clean = utf8.decode(text, allowMalformed: true).replaceAll(_unsafe, '').trim();
    if (clean.isEmpty) return null;
    return clean.length > 40 ? '${clean.substring(0, 39)}…' : clean;
  }

  /// Control, invisible and direction-changing characters, which could disguise a name.
  static final _unsafe = RegExp(
      '[\u0000-\u001f\u007f-\u009f\u200b-\u200f\u202a-\u202e\u2066-\u2069\ufffd]');

  /// An address or number as one 32-byte ABI word, without `0x`.
  static String word(Object value) => switch (value) {
        final String address => address.substring(2).toLowerCase().padLeft(64, '0'),
        final int number => number.toRadixString(16).padLeft(64, '0'),
        final BigInt number => number.toRadixString(16).padLeft(64, '0'),
        _ => throw ArgumentError.value(value),
      };
}
