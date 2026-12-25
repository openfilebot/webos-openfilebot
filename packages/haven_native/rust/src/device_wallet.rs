//! This TV's own wallet key: 16 bytes of entropy → 12-word BIP-39 phrase → BIP-32
//! `m/44'/60'/0'/0/0` → secp256k1 EVM address, signing only `HavenAOL` EIP-712 gate requests.
//!
//! Nothing is kept between calls. Each call derives what it needs and wipes every intermediate
//! buffer before returning, matching `DeviceWalletKeys` on mobile.

use crate::Outcome;
use bip32::{DerivationPath, XPrv};
use bip39::{Language, Mnemonic};
use k256::ecdsa::{SigningKey, VerifyingKey};
use serde_json::Value;
use sha3::{Digest, Keccak256};
use std::str::FromStr;
use zeroize::{Zeroize, Zeroizing};

pub const ENTROPY_LEN: usize = 16;

/// Standard Ethereum HD path (`m/44'/60'/0'/0/0`) so the 12 words import into any Ethereum wallet.
const ETH_DERIVATION_PATH: &str = "m/44'/60'/0'/0/0";

const ALLOWED_PRIMARY_TYPES: &[&str] = &[
    "GateRequest",
    "GateRequestV3",
    "GateRequestV4",
    "BatchGateRequest",
];

fn keccak256(bytes: &[u8]) -> [u8; 32] {
    let mut out = [0u8; 32];
    out.copy_from_slice(&Keccak256::digest(bytes));
    out
}

/// 12-word English BIP-39 phrase for 16 bytes of entropy, space-separated.
pub fn device_wallet_words(entropy: &[u8; ENTROPY_LEN]) -> Outcome<Zeroizing<String>> {
    let mnemonic = Mnemonic::from_entropy_in(Language::English, entropy)
        .map_err(|e| format!("bip39: {e}"))?;
    let mut phrase = Zeroizing::new(String::with_capacity(108));
    for (i, word) in mnemonic.words().enumerate() {
        if i > 0 {
            phrase.push(' ');
        }
        phrase.push_str(word);
    }
    Ok(phrase)
}

fn with_signing_key<T>(
    entropy: &[u8; ENTROPY_LEN],
    body: impl FnOnce(&SigningKey, &[u8; 20]) -> Outcome<T>,
) -> Outcome<T> {
    let mnemonic = Mnemonic::from_entropy_in(Language::English, entropy)
        .map_err(|e| format!("bip39: {e}"))?;
    let mut seed = mnemonic.to_seed("");
    let path =
        DerivationPath::from_str(ETH_DERIVATION_PATH).map_err(|e| format!("bip32 path: {e}"))?;
    let derived = XPrv::derive_from_path(&seed, &path);
    seed.zeroize();
    let xprv = derived.map_err(|e| format!("bip32 derive: {e}"))?;
    let signing_key = xprv.private_key();
    let address = verifying_key_address(signing_key.verifying_key());
    body(signing_key, &address)
}

fn verifying_key_address(key: &VerifyingKey) -> [u8; 20] {
    let point = key.to_encoded_point(false);
    let bytes = point.as_bytes();
    debug_assert_eq!(bytes.len(), 65);
    debug_assert_eq!(bytes[0], 0x04);
    let hash = keccak256(&bytes[1..]);
    let mut address = [0u8; 20];
    address.copy_from_slice(&hash[12..]);
    address
}

/// 20-byte EVM address derived from 16 bytes of entropy at `m/44'/60'/0'/0/0`.
pub fn device_wallet_address(entropy: &[u8; ENTROPY_LEN]) -> Outcome<[u8; 20]> {
    with_signing_key(entropy, |_, address| Ok(*address))
}

/// EIP-55 mixed-case `0x…` checksum string (42 ASCII bytes) for a 20-byte address.
pub fn eip55_address(address: &[u8; 20]) -> [u8; 42] {
    let lower = hex_encode(address);
    let hash = keccak256(lower.as_bytes());
    let mut out = [0u8; 42];
    out[0] = b'0';
    out[1] = b'x';
    for (i, ch) in lower.bytes().enumerate() {
        let nibble = if i % 2 == 0 {
            (hash[i / 2] >> 4) & 0x0f
        } else {
            hash[i / 2] & 0x0f
        };
        out[2 + i] = if ch >= b'a' && nibble >= 8 {
            ch - 32
        } else {
            ch
        };
    }
    out
}

/// Signs an `eth_signTypedData_v4` JSON payload for `chain_id`, refusing anything that is not a
/// `HavenAOL` gate request for this wallet's own address. Returns 65 bytes (`r ‖ s ‖ v`,
/// `v ∈ {27, 28}`).
pub fn device_wallet_sign_typed_data(
    entropy: &[u8; ENTROPY_LEN],
    chain_id: u64,
    typed_data_json: &[u8],
) -> Outcome<[u8; 65]> {
    let root: Value = serde_json::from_slice(typed_data_json)
        .map_err(|_| "typed_data: not valid JSON".to_string())?;
    with_signing_key(entropy, |signing_key, address| {
        check_haven_policy(&root, chain_id, address)?;
        let digest = eip712_digest(&root)?;
        let (sig, recid) = signing_key
            .sign_prehash_recoverable(&digest)
            .map_err(|e| format!("secp256k1 sign: {e}"))?;
        let mut out = [0u8; 65];
        out[..64].copy_from_slice(sig.to_bytes().as_slice());
        out[64] = recid.to_byte() + 27;
        Ok(out)
    })
}

/// Mirrors mobile's `HavenTypedDataPolicy`: only Haven-AOL gate requests under the `HavenAOL`
/// domain, matching `chain_id` and `signer`, may be signed.
pub fn check_haven_policy(root: &Value, chain_id: u64, signer: &[u8; 20]) -> Outcome<()> {
    let primary = root
        .get("primaryType")
        .and_then(Value::as_str)
        .ok_or_else(|| "policy: missing primaryType".to_string())?;
    if !ALLOWED_PRIMARY_TYPES.contains(&primary) {
        return Err(format!("policy: refusing to sign {primary}"));
    }

    let domain = root
        .get("domain")
        .and_then(Value::as_object)
        .ok_or_else(|| "policy: missing domain".to_string())?;
    let name = domain.get("name").and_then(Value::as_str).unwrap_or("");
    if name != "HavenAOL" {
        return Err(format!("policy: refusing domain {name}"));
    }
    let domain_chain = parse_u64(domain.get("chainId"))
        .ok_or_else(|| "policy: missing or invalid domain.chainId".to_string())?;
    if domain_chain != chain_id {
        return Err(format!(
            "policy: domain chain {domain_chain} does not match {chain_id}"
        ));
    }

    let message = root
        .get("message")
        .and_then(Value::as_object)
        .ok_or_else(|| "policy: missing message".to_string())?;
    let evm_address = message
        .get("evmAddress")
        .and_then(Value::as_str)
        .ok_or_else(|| "policy: missing message.evmAddress".to_string())?;
    let parsed = parse_address(evm_address)?;
    if &parsed != signer {
        return Err("policy: request is for another address".to_string());
    }
    Ok(())
}

/// Computes `keccak256(0x1901 ‖ hashStruct("EIP712Domain", domain) ‖ hashStruct(primaryType, message))`
/// from the typed-data JSON `types`, `domain` and `message` fields.
pub fn eip712_digest(root: &Value) -> Outcome<[u8; 32]> {
    let types = root
        .get("types")
        .and_then(Value::as_object)
        .ok_or_else(|| "eip712: missing types".to_string())?;
    let primary = root
        .get("primaryType")
        .and_then(Value::as_str)
        .ok_or_else(|| "eip712: missing primaryType".to_string())?;
    let domain = root
        .get("domain")
        .and_then(Value::as_object)
        .ok_or_else(|| "eip712: missing domain".to_string())?;
    let message = root
        .get("message")
        .and_then(Value::as_object)
        .ok_or_else(|| "eip712: missing message".to_string())?;

    let domain_separator = hash_struct(types, "EIP712Domain", domain)?;
    let struct_hash = hash_struct(types, primary, message)?;

    let mut payload = [0u8; 66];
    payload[0] = 0x19;
    payload[1] = 0x01;
    payload[2..34].copy_from_slice(&domain_separator);
    payload[34..66].copy_from_slice(&struct_hash);
    Ok(keccak256(&payload))
}

fn hash_struct(
    types: &serde_json::Map<String, Value>,
    type_name: &str,
    data: &serde_json::Map<String, Value>,
) -> Outcome<[u8; 32]> {
    let fields = types
        .get(type_name)
        .and_then(Value::as_array)
        .ok_or_else(|| format!("eip712: unknown type {type_name}"))?;

    let mut type_string = String::from(type_name);
    type_string.push('(');
    let mut parsed_fields = Vec::with_capacity(fields.len());
    for (i, field) in fields.iter().enumerate() {
        let name = field
            .get("name")
            .and_then(Value::as_str)
            .ok_or_else(|| format!("eip712: field without name in {type_name}"))?;
        let kind = field
            .get("type")
            .and_then(Value::as_str)
            .ok_or_else(|| format!("eip712: field without type in {type_name}"))?;
        if i > 0 {
            type_string.push(',');
        }
        type_string.push_str(kind);
        type_string.push(' ');
        type_string.push_str(name);
        parsed_fields.push((name, kind));
    }
    type_string.push(')');

    let mut encoded = Vec::with_capacity(32 * (1 + parsed_fields.len()));
    encoded.extend_from_slice(&keccak256(type_string.as_bytes()));
    for (name, kind) in parsed_fields {
        let value = data
            .get(name)
            .ok_or_else(|| format!("eip712: missing field {type_name}.{name}"))?;
        encoded.extend_from_slice(&encode_field(kind, value)?);
    }
    Ok(keccak256(&encoded))
}

fn encode_field(kind: &str, value: &Value) -> Outcome<[u8; 32]> {
    match kind {
        "string" => {
            let text = value
                .as_str()
                .ok_or_else(|| "eip712: string field is not a string".to_string())?;
            Ok(keccak256(text.as_bytes()))
        }
        "bytes" => {
            let hex = value
                .as_str()
                .ok_or_else(|| "eip712: bytes field is not a hex string".to_string())?;
            let bytes = decode_hex(hex)?;
            Ok(keccak256(&bytes))
        }
        "bytes32" => {
            let hex = value
                .as_str()
                .ok_or_else(|| "eip712: bytes32 field is not a hex string".to_string())?;
            let bytes = decode_hex(hex)?;
            if bytes.len() != 32 {
                return Err(format!("eip712: bytes32 must be 32 bytes, got {}", bytes.len()));
            }
            let mut word = [0u8; 32];
            word.copy_from_slice(&bytes);
            Ok(word)
        }
        "address" => {
            let text = value
                .as_str()
                .ok_or_else(|| "eip712: address field is not a string".to_string())?;
            let address = parse_address(text)?;
            let mut word = [0u8; 32];
            word[12..].copy_from_slice(&address);
            Ok(word)
        }
        "uint256" => parse_uint256(value),
        other => Err(format!("eip712: unsupported field type {other}")),
    }
}

fn parse_u64(value: Option<&Value>) -> Option<u64> {
    match value? {
        Value::Number(n) => n.as_u64(),
        Value::String(s) => {
            if let Some(hex) = s.strip_prefix("0x").or_else(|| s.strip_prefix("0X")) {
                u64::from_str_radix(hex, 16).ok()
            } else {
                s.parse::<u64>().ok()
            }
        }
        _ => None,
    }
}

fn parse_uint256(value: &Value) -> Outcome<[u8; 32]> {
    match value {
        Value::Number(n) => {
            let v = n
                .as_u64()
                .ok_or_else(|| "eip712: negative or non-integer uint256".to_string())?;
            let mut out = [0u8; 32];
            out[24..].copy_from_slice(&v.to_be_bytes());
            Ok(out)
        }
        Value::String(s) => {
            if let Some(hex) = s.strip_prefix("0x").or_else(|| s.strip_prefix("0X")) {
                if hex.is_empty() || hex.len() > 64 || !hex.bytes().all(|b| b.is_ascii_hexdigit()) {
                    return Err("eip712: invalid hex uint256".to_string());
                }
                let padded = format!("{hex:0>64}");
                let bytes = decode_hex(&padded)?;
                let mut out = [0u8; 32];
                out.copy_from_slice(&bytes);
                Ok(out)
            } else {
                decimal_to_uint256(s)
            }
        }
        _ => Err("eip712: uint256 must be a number or string".to_string()),
    }
}

fn decimal_to_uint256(text: &str) -> Outcome<[u8; 32]> {
    if text.is_empty() || !text.bytes().all(|b| b.is_ascii_digit()) {
        return Err("eip712: invalid decimal uint256".to_string());
    }
    let mut out = [0u8; 32];
    for ch in text.bytes() {
        let mut carry = (ch - b'0') as u16;
        for byte in out.iter_mut().rev() {
            let acc = (*byte as u16) * 10 + carry;
            *byte = (acc & 0xff) as u8;
            carry = acc >> 8;
        }
        if carry != 0 {
            return Err("eip712: uint256 overflow".to_string());
        }
    }
    Ok(out)
}

fn parse_address(text: &str) -> Outcome<[u8; 20]> {
    let body = text
        .strip_prefix("0x")
        .or_else(|| text.strip_prefix("0X"))
        .ok_or_else(|| "eip712: address must start with 0x".to_string())?;
    if body.len() != 40 {
        return Err("eip712: address must be 20 bytes".to_string());
    }
    let bytes = decode_hex(body)?;
    bytes
        .try_into()
        .map_err(|_| "eip712: invalid address".to_string())
}

fn decode_hex(text: &str) -> Outcome<Vec<u8>> {
    let body = text
        .strip_prefix("0x")
        .or_else(|| text.strip_prefix("0X"))
        .unwrap_or(text);
    if body.len() % 2 != 0 {
        return Err("hex: odd length".to_string());
    }
    let mut out = Vec::with_capacity(body.len() / 2);
    let bytes = body.as_bytes();
    for i in (0..bytes.len()).step_by(2) {
        let high = hex_nibble(bytes[i]).ok_or_else(|| "hex: invalid digit".to_string())?;
        let low = hex_nibble(bytes[i + 1]).ok_or_else(|| "hex: invalid digit".to_string())?;
        out.push((high << 4) | low);
    }
    Ok(out)
}

fn hex_nibble(byte: u8) -> Option<u8> {
    match byte {
        b'0'..=b'9' => Some(byte - b'0'),
        b'a'..=b'f' => Some(byte - b'a' + 10),
        b'A'..=b'F' => Some(byte - b'A' + 10),
        _ => None,
    }
}

fn hex_encode(bytes: &[u8]) -> String {
    const DIGITS: &[u8; 16] = b"0123456789abcdef";
    let mut out = String::with_capacity(bytes.len() * 2);
    for &byte in bytes {
        out.push(DIGITS[(byte >> 4) as usize] as char);
        out.push(DIGITS[(byte & 0x0f) as usize] as char);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use k256::ecdsa::{RecoveryId, Signature};

    const ZERO_ENTROPY: [u8; 16] = [0u8; 16];
    const ZERO_ADDRESS_LOWER: &str = "0x9858effd232b4033e47d90003d41ec34ecaeda94";
    const ZERO_ADDRESS_EIP55: &str = "0x9858EfFD232B4033E47d90003D41EC34EcaEda94";

    fn transport_hex() -> String {
        let bytes: Vec<u8> = (0..48u8).map(|i| i.wrapping_mul(7).wrapping_add(1)).collect();
        format!("0x{}", hex_encode(&bytes))
    }

    fn v1_json(address: &str, chain_id: u64, domain: &str) -> String {
        format!(
            r#"{{"types":{{"EIP712Domain":[{{"name":"name","type":"string"}},{{"name":"chainId","type":"uint256"}},{{"name":"verifyingContract","type":"address"}}],"GateRequest":[{{"name":"evmAddress","type":"address"}},{{"name":"transportPublicKey","type":"bytes"}},{{"name":"nonce","type":"uint256"}}]}},"primaryType":"GateRequest","domain":{{"name":"{domain}","chainId":{chain_id},"verifyingContract":"0x0000000000000000000000000000000000000000"}},"message":{{"evmAddress":"{address}","transportPublicKey":"{}","nonce":"1"}}}}"#,
            transport_hex()
        )
    }

    fn v3_json(address: &str, chain_id: u64, nonce_decimal: &str) -> String {
        format!(
            r#"{{"types":{{"EIP712Domain":[{{"name":"name","type":"string"}},{{"name":"chainId","type":"uint256"}},{{"name":"verifyingContract","type":"address"}}],"GateRequestV3":[{{"name":"evmAddress","type":"address"}},{{"name":"transportPublicKey","type":"bytes"}},{{"name":"epoch","type":"uint256"}},{{"name":"nonce","type":"uint256"}}]}},"primaryType":"GateRequestV3","domain":{{"name":"HavenAOL","chainId":{chain_id},"verifyingContract":"0x0000000000000000000000000000000000000000"}},"message":{{"evmAddress":"{address}","transportPublicKey":"{}","epoch":"670","nonce":"{nonce_decimal}"}}}}"#,
            transport_hex()
        )
    }

    fn v4_json(address: &str, chain_id: u64) -> String {
        format!(
            r#"{{"types":{{"EIP712Domain":[{{"name":"name","type":"string"}},{{"name":"chainId","type":"uint256"}},{{"name":"verifyingContract","type":"address"}}],"GateRequestV4":[{{"name":"evmAddress","type":"address"}},{{"name":"transportPublicKey","type":"bytes"}},{{"name":"epoch","type":"uint256"}},{{"name":"marketCapTarget","type":"uint256"}},{{"name":"nonce","type":"uint256"}}]}},"primaryType":"GateRequestV4","domain":{{"name":"HavenAOL","chainId":{chain_id},"verifyingContract":"0x0000000000000000000000000000000000000000"}},"message":{{"evmAddress":"{address}","transportPublicKey":"{}","epoch":"670","marketCapTarget":"5000000","nonce":"42"}}}}"#,
            transport_hex()
        )
    }

    #[test]
    fn zero_entropy_gives_standard_abandon_about_phrase_and_address() {
        let words = device_wallet_words(&ZERO_ENTROPY).unwrap();
        assert_eq!(
            words.as_str(),
            "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
        );
        let address = device_wallet_address(&ZERO_ENTROPY).unwrap();
        assert_eq!(format!("0x{}", hex_encode(&address)), ZERO_ADDRESS_LOWER);
        assert_eq!(
            std::str::from_utf8(&eip55_address(&address)).unwrap(),
            ZERO_ADDRESS_EIP55
        );
    }

    #[test]
    fn signatures_recover_to_signer_and_match_canister_digest() {
        let max_nonce = "115792089237316195423570985008687907853269984665640564039457584007913129639935";
        for json in [
            v1_json(ZERO_ADDRESS_LOWER, 1, "HavenAOL"),
            v1_json(ZERO_ADDRESS_EIP55, 8453, "HavenAOL"),
            v3_json(ZERO_ADDRESS_LOWER, 1, max_nonce),
            v4_json(ZERO_ADDRESS_EIP55, 8453),
        ] {
            let root: Value = serde_json::from_str(&json).unwrap();
            let chain_id = root["domain"]["chainId"].as_u64().unwrap();
            let sig_bytes =
                device_wallet_sign_typed_data(&ZERO_ENTROPY, chain_id, json.as_bytes()).unwrap();
            assert!(sig_bytes[64] == 27 || sig_bytes[64] == 28);

            let digest = eip712_digest(&root).unwrap();
            let sig = Signature::from_slice(&sig_bytes[..64]).unwrap();
            let recid = RecoveryId::from_byte(sig_bytes[64] - 27).unwrap();
            let recovered = VerifyingKey::recover_from_prehash(&digest, &sig, recid).unwrap();
            let address = verifying_key_address(&recovered);
            assert_eq!(format!("0x{}", hex_encode(&address)), ZERO_ADDRESS_LOWER);
        }
    }

    #[test]
    fn typehashes_match_canister_constants() {
        assert_eq!(
            hex_encode(&keccak256(
                b"EIP712Domain(string name,uint256 chainId,address verifyingContract)"
            )),
            "8cad95687ba82c2ce50e74f7b754645e5117c3a5bec8151c0726d5857980a866"
        );
        assert_eq!(
            hex_encode(&keccak256(
                b"GateRequest(address evmAddress,bytes transportPublicKey,uint256 nonce)"
            )),
            "88160239aa0076952ec94d7cf6b6b51da1765acd803b051b6d06b3f27623f2c0"
        );
        assert_eq!(
            hex_encode(&keccak256(
                b"GateRequestV3(address evmAddress,bytes transportPublicKey,uint256 epoch,uint256 nonce)"
            )),
            "bf3ae9382ccda27b087c12bfb5fd82fa7ccc60857623462a4c7fec696bc7d7af"
        );
        assert_eq!(
            hex_encode(&keccak256(
                b"GateRequestV4(address evmAddress,bytes transportPublicKey,uint256 epoch,uint256 marketCapTarget,uint256 nonce)"
            )),
            "b9d5f143468a4d6e11bd1d2ff3eb546445b99a1e871adde2cd2c6008e2980afd"
        );
        assert_eq!(
            hex_encode(&keccak256(
                b"BatchGateRequest(address evmAddress,bytes32 transportKeyHash,bytes32 cidsCommitment,uint256 nonce)"
            )),
            "b4633d97ed58755b24090d30395e8a391cb37f4e9c10d3478dc052697cf78394"
        );
    }

    #[test]
    fn policy_refuses_non_haven_or_mismatched_requests() {
        let permit = format!(
            r#"{{"types":{{"EIP712Domain":[],"Permit":[]}},"primaryType":"Permit","domain":{{"name":"USD Coin","chainId":1}},"message":{{"evmAddress":"{ZERO_ADDRESS_LOWER}"}}}}"#
        );
        assert!(device_wallet_sign_typed_data(&ZERO_ENTROPY, 1, permit.as_bytes()).is_err());
        assert!(device_wallet_sign_typed_data(
            &ZERO_ENTROPY,
            1,
            v1_json(ZERO_ADDRESS_LOWER, 1, "Seaport").as_bytes()
        )
        .is_err());
        assert!(device_wallet_sign_typed_data(
            &ZERO_ENTROPY,
            1,
            v1_json(ZERO_ADDRESS_LOWER, 10, "HavenAOL").as_bytes()
        )
        .is_err());
        assert!(device_wallet_sign_typed_data(
            &ZERO_ENTROPY,
            1,
            v1_json("0x1111111111111111111111111111111111111111", 1, "HavenAOL").as_bytes()
        )
        .is_err());
    }
}
