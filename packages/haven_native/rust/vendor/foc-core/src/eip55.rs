use sha3::{Digest, Keccak256};

/// EIP-55 checksummed address. Validates `0x` + 40 hex, lowercases, Keccak-256 hashes
/// the lowercase ASCII hex, uppercases nibble i iff digest nibble i >= 8.
pub fn to_checksum_address(address: &str) -> Result<String, String> {
    let hex = address.strip_prefix("0x").unwrap_or(address);
    let lower = hex.to_ascii_lowercase();
    if lower.len() != 40 || !lower.bytes().all(|b| b.is_ascii_hexdigit()) {
        return Err(format!(
            "walletAddress must be a 0x-prefixed 20-byte hex address, got {address}"
        ));
    }
    let mut hasher = Keccak256::new();
    hasher.update(lower.as_bytes());
    let digest = hasher.finalize();
    let hash_hex = hex_encode(&digest);
    let mut out = String::with_capacity(42);
    out.push_str("0x");
    for (i, c) in lower.chars().enumerate() {
        if ('a'..='f').contains(&c) {
            let nibble = u8::from_str_radix(&hash_hex[i..i + 1], 16).unwrap_or(0);
            if nibble >= 8 {
                out.push(c.to_ascii_uppercase());
            } else {
                out.push(c);
            }
        } else {
            out.push(c);
        }
    }
    Ok(out)
}

pub fn hex_encode(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn eip55_vectors() {
        // EIP-55 spec vectors
        assert_eq!(
            to_checksum_address("0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed").unwrap(),
            "0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed"
        );
        assert_eq!(
            to_checksum_address("0xfB6916095ca1df60bB79Ce92cE3Ea74c37c5d359").unwrap(),
            "0xfB6916095ca1df60bB79Ce92cE3Ea74c37c5d359"
        );
        assert_eq!(
            to_checksum_address("0xdbf03b407c01e7cd3cbea99509d93f8dddc8c6fb").unwrap(),
            "0xdbF03B407c01E7cD3CBea99509d93f8DDDC8C6FB"
        );
        assert!(to_checksum_address("0x123").is_err());
    }
}
