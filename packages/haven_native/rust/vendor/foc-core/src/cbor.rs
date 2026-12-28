//! Minimal deterministic DAG-CBOR decoder. Port of `DagCbor.kt`.
//! Values: `Int(i64)`, `Bytes(Vec<u8>)`, `Text(String)`, `List(Vec<Value>)`,
//! `Map(Vec<(String, Value)>)`, `Link(Vec<u8>)` (tag-42 CID without 0x00 prefix).

#[derive(Debug, Clone, PartialEq)]
pub enum Value {
    Int(i64),
    Bytes(Vec<u8>),
    Text(String),
    List(Vec<Value>),
    Map(Vec<(String, Value)>),
    Link(Vec<u8>),
}

impl Value {
    pub fn as_map_get<'a>(&'a self, key: &str) -> Option<&'a Value> {
        match self {
            Value::Map(entries) => entries.iter().find(|(k, _)| k == key).map(|(_, v)| v),
            _ => None,
        }
    }
    pub fn as_int(&self) -> Option<i64> {
        match self {
            Value::Int(i) => Some(*i),
            _ => None,
        }
    }
}

pub fn decode(data: &[u8]) -> Result<Value, String> {
    let mut r = Reader { data, pos: 0 };
    let v = r.read_value(0)?;
    if r.pos != data.len() {
        return Err("trailing bytes after CBOR value".into());
    }
    Ok(v)
}

struct Reader<'a> {
    data: &'a [u8],
    pos: usize,
}

impl<'a> Reader<'a> {
    fn read_value(&mut self, depth: usize) -> Result<Value, String> {
        if depth > 64 {
            return Err("CBOR nesting too deep".into());
        }
        let (major, value) = self.read_head()?;
        match major {
            0 => Ok(Value::Int(to_i64(value)?)),
            1 => Ok(Value::Int(-1i64 - to_i64(value)?)),
            2 => {
                let len = to_i64(value)?;
                if len < 0 || self.pos + len as usize > self.data.len() {
                    return Err("truncated CBOR byte string".into());
                }
                let out = self.data[self.pos..self.pos + len as usize].to_vec();
                self.pos += len as usize;
                Ok(Value::Bytes(out))
            }
            3 => {
                let len = to_i64(value)?;
                if len < 0 || self.pos + len as usize > self.data.len() {
                    return Err("truncated CBOR text string".into());
                }
                let out = String::from_utf8(self.data[self.pos..self.pos + len as usize].to_vec())
                    .map_err(|e| e.to_string())?;
                self.pos += len as usize;
                Ok(Value::Text(out))
            }
            4 => {
                let count = to_i64(value)?;
                if !(0..=1_000_000_000).contains(&count) {
                    return Err("CBOR list too large".into());
                }
                let mut items = Vec::with_capacity((count as usize).min(4096));
                for _ in 0..count {
                    items.push(self.read_value(depth + 1)?);
                }
                Ok(Value::List(items))
            }
            5 => {
                let count = to_i64(value)?;
                if !(0..=1_000_000_000).contains(&count) {
                    return Err("CBOR map too large".into());
                }
                let mut items = Vec::new();
                for _ in 0..count {
                    let key = self.read_value(depth + 1)?;
                    let key = match key {
                        Value::Text(s) => s,
                        _ => return Err("CBOR map key is not text".into()),
                    };
                    let val = self.read_value(depth + 1)?;
                    items.push((key, val));
                }
                Ok(Value::Map(items))
            }
            6 => {
                if value != 42 {
                    return Err(format!("unsupported CBOR tag {value}"));
                }
                let raw = self.read_value(depth + 1)?;
                match raw {
                    Value::Bytes(b) if b.len() >= 2 && b[0] == 0 => Ok(Value::Link(b[1..].to_vec())),
                    _ => Err("malformed tag-42 link".into()),
                }
            }
            _ => Err(format!("unsupported CBOR major type {major}")),
        }
    }

    fn read_head(&mut self) -> Result<(u32, u64), String> {
        if self.pos >= self.data.len() {
            return Err("truncated CBOR".into());
        }
        let first = self.data[self.pos] as u32;
        self.pos += 1;
        let major = first >> 5;
        let info = first & 0x1F;
        if info < 24 {
            return Ok((major, info as u64));
        }
        let width = match info {
            24 => 1,
            25 => 2,
            26 => 4,
            27 => 8,
            _ => return Err("non-canonical or indefinite CBOR length".into()),
        };
        if self.pos + width > self.data.len() {
            return Err("truncated CBOR".into());
        }
        let mut value: u64 = 0;
        for _ in 0..width {
            value = (value << 8) | self.data[self.pos] as u64;
            self.pos += 1;
        }
        let minimum = match info {
            24 => 24,
            25 => 0x100,
            26 => 0x10000,
            _ => 0x1_0000_0000,
        };
        if value < minimum {
            return Err("non-shortest-form CBOR integer".into());
        }
        Ok((major, value))
    }
}

fn to_i64(v: u64) -> Result<i64, String> {
    if v > i64::MAX as u64 {
        return Err("CBOR integer too large".into());
    }
    Ok(v as i64)
}

pub fn to_hex_key(bytes: &[u8]) -> String {
    bytes.iter().map(|b| format!("{b:02x}")).collect()
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn roundtrip_basics() {
        // { "version": 1 }  => a1 67 'version' 01
        let data = [0xa1, 0x67, b'v', b'e', b'r', b's', b'i', b'o', b'n', 0x01];
        let v = decode(&data).unwrap();
        assert_eq!(v.as_map_get("version").unwrap().as_int(), Some(1));
        assert_eq!(decode(&encode(&v)).unwrap(), v);
        assert!(decode(&[0x18, 0x17]).is_err()); // non-shortest
        assert!(decode(&[0x1f]).is_err()); // indefinite
    }
}

// ---------------- Encoder (manifest/test fixtures; canonical shortest-form) ----------------

/// Encode a Value canonically (shortest-form heads, tag-42 links as 0x00-prefixed bytes).
pub fn encode(value: &Value) -> Vec<u8> {
    let mut out = Vec::new();
    encode_into(value, &mut out);
    out
}

fn write_head(out: &mut Vec<u8>, major: u8, n: u64) {
    let m = major << 5;
    if n < 24 {
        out.push(m | n as u8);
    } else if n <= 0xFF {
        out.push(m | 24);
        out.push(n as u8);
    } else if n <= 0xFFFF {
        out.push(m | 25);
        out.extend_from_slice(&(n as u16).to_be_bytes());
    } else if n <= 0xFFFF_FFFF {
        out.push(m | 26);
        out.extend_from_slice(&(n as u32).to_be_bytes());
    } else {
        out.push(m | 27);
        out.extend_from_slice(&n.to_be_bytes());
    }
}

fn encode_into(value: &Value, out: &mut Vec<u8>) {
    match value {
        Value::Int(i) => {
            if *i >= 0 {
                write_head(out, 0, *i as u64);
            } else {
                write_head(out, 1, (-1i64 - *i) as u64);
            }
        }
        Value::Bytes(b) => {
            write_head(out, 2, b.len() as u64);
            out.extend_from_slice(b);
        }
        Value::Text(s) => {
            write_head(out, 3, s.len() as u64);
            out.extend_from_slice(s.as_bytes());
        }
        Value::List(items) => {
            write_head(out, 4, items.len() as u64);
            for it in items {
                encode_into(it, out);
            }
        }
        Value::Map(entries) => {
            write_head(out, 5, entries.len() as u64);
            for (k, v) in entries {
                encode_into(&Value::Text(k.clone()), out);
                encode_into(v, out);
            }
        }
        Value::Link(cid) => {
            write_head(out, 6, 42);
            let mut prefixed = Vec::with_capacity(cid.len() + 1);
            prefixed.push(0u8);
            prefixed.extend_from_slice(cid);
            encode_into(&Value::Bytes(prefixed), out);
        }
    }
}
