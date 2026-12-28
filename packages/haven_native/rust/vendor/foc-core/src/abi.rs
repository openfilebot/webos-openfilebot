//! Minimal Solidity ABI decoder for `ServiceProviderRegistry.getProvidersByProductType`.
//! Port of `FilecoinAbi.kt`. Verified against live eth_call bytes in tests.

pub const GET_PROVIDERS_BY_PRODUCT_TYPE_SELECTOR: &str = "0x6ba44226";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Provider {
    pub id: u64,
    pub service_url: String,
    pub name: String,
}

#[derive(Debug, Clone)]
pub struct Page {
    pub providers: Vec<Provider>,
    pub has_more: bool,
}

#[derive(Debug, thiserror::Error)]
#[error("malformed ABI return: {0}")]
pub struct MalformedReturn(pub String);

const WORD: usize = 32;
const MAX_ITEMS: i64 = 1_000_000;
const MAX_OFFSET: i64 = 1_000_000_000;

pub fn encode_get_providers_by_product_type(
    product_type: u64,
    only_active: bool,
    offset: u64,
    limit: u64,
) -> String {
    let words = [
        product_type,
        if only_active { 1 } else { 0 },
        offset,
        limit,
    ];
    let mut s = GET_PROVIDERS_BY_PRODUCT_TYPE_SELECTOR.to_string();
    for w in words {
        s.push_str(&format!("{w:064x}"));
    }
    s
}

pub fn decode_providers_page(raw_hex: &str) -> Result<Page, MalformedReturn> {
    decode_inner(raw_hex).map_err(|e: String| MalformedReturn(e))
}

fn decode_inner(raw_hex: &str) -> Result<Page, String> {
    let bytes = decode_hex(raw_hex)?;
    let reader = Reader { bytes: &bytes };
    let tuple_off = reader.uint(0)? as usize;
    let root = decode_tuple(&reader, tuple_off, &root_ty())?;
    let providers_val = root
        .iter()
        .find(|(k, _)| k == "providers")
        .map(|(_, v)| v)
        .ok_or("missing providers")?;
    let has_more = root
        .iter()
        .find(|(k, _)| k == "hasMore")
        .and_then(|(_, v)| if let AbiValue::Bool(b) = v { Some(*b) } else { None })
        .ok_or("missing hasMore")?;
    let list = match providers_val {
        AbiValue::List(l) => l,
        _ => return Err("providers not a list".into()),
    };
    let mut providers = Vec::new();
    for item in list {
        let m = match item {
            AbiValue::Tuple(m) => m,
            _ => return Err("provider not a tuple".into()),
        };
        providers.push(decode_provider(m)?);
    }
    Ok(Page { providers, has_more })
}

fn decode_provider(raw: &[(String, AbiValue)]) -> Result<Provider, String> {
    let get = |k: &str| raw.iter().find(|(n, _)| n == k).map(|(_, v)| v);
    let id = match get("providerId") {
        Some(AbiValue::Word(v)) => *v,
        _ => return Err("missing providerId".into()),
    };
    let info = match get("providerInfo") {
        Some(AbiValue::Tuple(m)) => m,
        _ => return Err("missing providerInfo".into()),
    };
    let name = info
        .iter()
        .find(|(k, _)| k == "name")
        .and_then(|(_, v)| if let AbiValue::Str(s) = v { Some(s.clone()) } else { None })
        .unwrap_or_default();
    let product = match get("product") {
        Some(AbiValue::Tuple(m)) => m,
        _ => return Err("missing product".into()),
    };
    let keys = match product.iter().find(|(k, _)| k == "capabilityKeys").map(|(_, v)| v) {
        Some(AbiValue::List(l)) => l
            .iter()
            .filter_map(|v| if let AbiValue::Str(s) = v { Some(s.clone()) } else { None })
            .collect::<Vec<_>>(),
        _ => Vec::new(),
    };
    let values = match get("productCapabilityValues") {
        Some(AbiValue::List(l)) => l
            .iter()
            .filter_map(|v| if let AbiValue::Bytes(b) = v { Some(b.clone()) } else { None })
            .collect::<Vec<_>>(),
        _ => Vec::new(),
    };
    let mut service_url = String::new();
    for (k, v) in keys.iter().zip(values.iter()) {
        if k == "serviceURL" {
            service_url = String::from_utf8_lossy(v).to_string();
            break;
        }
    }
    Ok(Provider { id, service_url, name })
}

fn decode_hex(hex: &str) -> Result<Vec<u8>, String> {
    let h = hex.strip_prefix("0x").unwrap_or(hex);
    if h.len() % 2 != 0 {
        return Err("odd-length hex string".into());
    }
    let mut out = vec![0u8; h.len() / 2];
    for i in 0..out.len() {
        out[i] = u8::from_str_radix(&h[i * 2..i * 2 + 2], 16).map_err(|e| e.to_string())?;
    }
    Ok(out)
}

struct Reader<'a> {
    bytes: &'a [u8],
}

impl<'a> Reader<'a> {
    fn uint(&self, offset: usize) -> Result<u64, String> {
        if offset + WORD > self.bytes.len() {
            return Err(format!("read out of bounds: offset={offset} size={}", self.bytes.len()));
        }
        let mut value: u64 = 0;
        for i in (offset + WORD - 8)..(offset + WORD) {
            value = (value << 8) | self.bytes[i] as u64;
        }
        Ok(value)
    }
    fn string_at(&self, offset: usize) -> Result<String, String> {
        let len = self.uint(offset)? as usize;
        let start = offset + WORD;
        if start + len > self.bytes.len() {
            return Err("string out of bounds".into());
        }
        Ok(String::from_utf8_lossy(&self.bytes[start..start + len]).to_string())
    }
    fn slice(&self, offset: usize, len: usize) -> Result<Vec<u8>, String> {
        if offset + len > self.bytes.len() {
            return Err("slice out of bounds".into());
        }
        Ok(self.bytes[offset..offset + len].to_vec())
    }
}

#[derive(Debug, Clone)]
enum AbiValue {
    Word(u64),
    Bool(bool),
    Str(String),
    Bytes(Vec<u8>),
    List(Vec<AbiValue>),
    Tuple(Vec<(String, AbiValue)>),
}

#[derive(Debug, Clone)]
enum Ty {
    Word,
    Bool,
    Str,
    Bytes,
    Array(Box<Ty>),
    Tuple(Vec<(String, Ty)>),
}

impl Ty {
    fn dynamic(&self) -> bool {
        matches!(self, Ty::Str | Ty::Bytes | Ty::Array(_)) || {
            if let Ty::Tuple(fields) = self {
                fields.iter().any(|(_, t)| t.dynamic())
            } else {
                false
            }
        }
    }
}

fn provider_info_ty() -> Ty {
    Ty::Tuple(vec![
        ("serviceProvider".into(), Ty::Word),
        ("payee".into(), Ty::Word),
        ("name".into(), Ty::Str),
        ("description".into(), Ty::Str),
        ("isActive".into(), Ty::Bool),
    ])
}
fn product_ty() -> Ty {
    Ty::Tuple(vec![
        ("productType".into(), Ty::Word),
        ("capabilityKeys".into(), Ty::Array(Box::new(Ty::Str))),
        ("isActive".into(), Ty::Bool),
    ])
}
fn provider_ty() -> Ty {
    Ty::Tuple(vec![
        ("providerId".into(), Ty::Word),
        ("providerInfo".into(), provider_info_ty()),
        ("product".into(), product_ty()),
        ("productCapabilityValues".into(), Ty::Array(Box::new(Ty::Bytes))),
    ])
}
fn root_ty() -> Ty {
    Ty::Tuple(vec![
        ("providers".into(), Ty::Array(Box::new(provider_ty()))),
        ("hasMore".into(), Ty::Bool),
    ])
}

fn static_size(ty: &Ty) -> usize {
    match ty {
        Ty::Word | Ty::Bool => WORD,
        Ty::Tuple(fields) => fields.iter().map(|(_, t)| static_size(t)).sum(),
        _ => 0,
    }
}

fn decode_value(reader: &Reader, offset: usize, ty: &Ty) -> Result<AbiValue, String> {
    match ty {
        Ty::Word => Ok(AbiValue::Word(reader.uint(offset)?)),
        Ty::Bool => Ok(AbiValue::Bool(reader.uint(offset)? != 0)),
        Ty::Str => Ok(AbiValue::Str(reader.string_at(offset)?)),
        Ty::Bytes => {
            let len = reader.uint(offset)? as usize;
            Ok(AbiValue::Bytes(reader.slice(offset + WORD, len)?))
        }
        Ty::Array(elem) => {
            let count = reader.uint(offset)? as i64;
            if !(0..=MAX_ITEMS).contains(&count) {
                return Err(format!("array length out of range: {count}"));
            }
            let count = count as usize;
            let body = offset + WORD;
            let mut out = Vec::with_capacity(count.min(4096));
            if elem.dynamic() {
                for i in 0..count {
                    let rel = reader.uint(body + i * WORD)? as usize;
                    out.push(decode_value(reader, body + rel, elem)?);
                }
            } else {
                let esz = static_size(elem);
                for i in 0..count {
                    out.push(decode_value(reader, body + i * esz, elem)?);
                }
            }
            Ok(AbiValue::List(out))
        }
        Ty::Tuple(_) => Ok(AbiValue::Tuple(decode_tuple(reader, offset, ty)?)),
    }
}

fn decode_tuple(reader: &Reader, offset: usize, ty: &Ty) -> Result<Vec<(String, AbiValue)>, String> {
    let fields = match ty {
        Ty::Tuple(f) => f,
        _ => return Err("not a tuple".into()),
    };
    let mut out: Vec<(String, AbiValue)> = Vec::new();
    let mut slot = offset;
    let mut deferred: Vec<(String, Ty, usize)> = Vec::new();
    for (name, fty) in fields {
        if fty.dynamic() {
            let rel = reader.uint(slot)? as usize;
            deferred.push((name.clone(), fty.clone(), rel));
            slot += WORD;
        } else {
            let size = static_size(fty);
            let v = decode_value(reader, slot, fty)?;
            out.push((name.clone(), v));
            slot += size;
        }
    }
    for (name, fty, rel) in deferred {
        if (rel as i64) > MAX_OFFSET {
            return Err(format!("offset out of range: {rel}"));
        }
        let v = decode_value(reader, offset + rel, &fty)?;
        out.push((name, v));
    }
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn encode_calldata() {
        let enc = encode_get_providers_by_product_type(0, true, 0, 50);
        assert!(enc.starts_with("0x6ba44226"));
        assert_eq!(enc.len(), 10 + 64 * 4);
    }

    #[test]
    fn decode_fixture() {
        // fixtures copied from foc-local-first-android test resources if present
        let candidates = [
            "/root/workspace/foc-local-first-android/foc-cache/src/test/resources/calibration_getProvidersByProductType.hex",
            "/root/workspace/foc-local-first-android/foc-cache/src/test/resources/mainnet_getProvidersByProductType.hex",
        ];
        let mut decoded = 0;
        for path in candidates {
            if let Ok(hex) = std::fs::read_to_string(path) {
                let page = decode_providers_page(hex.trim()).unwrap();
                assert!(!page.providers.is_empty(), "path={path}");
                for p in &page.providers {
                    assert!(p.service_url.starts_with("http"), "url={}", p.service_url);
                }
                decoded += 1;
            }
        }
        assert_eq!(decoded, 2);
    }
}
