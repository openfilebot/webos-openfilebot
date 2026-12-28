//! Generic strict CBOR for COSE/FEE structures (int-keyed maps, tags, null).
//! Separate from `cbor.rs` (DAG-CBOR links): FEE envelopes need tags 16/96,
//! integer map keys, and simple values. Shortest-form only, bounded depth.

#[derive(Debug, Clone, PartialEq)]
pub enum Value {
    Int(i64),
    Bytes(Vec<u8>),
    Text(String),
    List(Vec<Value>),
    Map(Vec<(Value, Value)>),
    Tag(u64, Box<Value>),
    Null,
    Bool(bool),
}

impl Value {
    pub fn as_int(&self) -> Option<i64> {
        match self {
            Value::Int(i) => Some(*i),
            _ => None,
        }
    }
    pub fn as_bytes(&self) -> Option<&[u8]> {
        match self {
            Value::Bytes(b) => Some(b),
            _ => None,
        }
    }
    pub fn map_get<'a>(&'a self, key: &Value) -> Option<&'a Value> {
        match self {
            Value::Map(entries) => entries.iter().find(|(k, _)| k == key).map(|(_, v)| v),
            _ => None,
        }
    }
    pub fn map_get_int<'a>(&'a self, key: i64) -> Option<&'a Value> {
        self.map_get(&Value::Int(key))
    }
}

/// Truncated input (caller may retry with more bytes, mirroring Dart `CborTruncated`).
#[derive(Debug)]
pub struct Truncated;

pub fn decode(data: &[u8]) -> Result<(Value, usize), String> {
    let mut r = Reader { data, pos: 0 };
    let v = r.read_value(0).map_err(|e| e)?;
    Ok((v, r.pos))
}

pub fn decode_all(data: &[u8]) -> Result<Value, String> {
    let (v, pos) = decode(data)?;
    if pos != data.len() {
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
        if depth > 16 {
            return Err("CBOR nesting too deep".into());
        }
        if self.pos >= self.data.len() {
            return Err("truncated CBOR".into());
        }
        let (major, arg) = self.read_head()?;
        match major {
            0 => Ok(Value::Int(to_i64(arg)?)),
            1 => Ok(Value::Int(-1i64 - to_i64(arg)?)),
            2 | 3 => {
                let len = to_i64(arg)?;
                if len < 0 || self.pos + len as usize > self.data.len() {
                    return Err("truncated CBOR string".into());
                }
                let raw = self.data[self.pos..self.pos + len as usize].to_vec();
                self.pos += len as usize;
                if major == 2 {
                    Ok(Value::Bytes(raw))
                } else {
                    String::from_utf8(raw).map(Value::Text).map_err(|e| e.to_string())
                }
            }
            4 => {
                let count = to_i64(arg)?;
                if !(0..=1_000_000).contains(&count) {
                    return Err("CBOR list too large".into());
                }
                let mut items = Vec::with_capacity((count as usize).min(1024));
                for _ in 0..count {
                    items.push(self.read_value(depth + 1)?);
                }
                Ok(Value::List(items))
            }
            5 => {
                let count = to_i64(arg)?;
                if !(0..=1_000_000).contains(&count) {
                    return Err("CBOR map too large".into());
                }
                let mut items = Vec::new();
                for _ in 0..count {
                    let k = self.read_value(depth + 1)?;
                    let v = self.read_value(depth + 1)?;
                    items.push((k, v));
                }
                Ok(Value::Map(items))
            }
            6 => {
                let inner = self.read_value(depth + 1)?;
                Ok(Value::Tag(arg, Box::new(inner)))
            }
            7 => match arg {
                20 => Ok(Value::Bool(false)),
                21 => Ok(Value::Bool(true)),
                22 => Ok(Value::Null),
                _ => Err(format!("unsupported CBOR simple/float arg {arg}")),
            },
            _ => Err(format!("unsupported CBOR major {major}")),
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
        // major 7 with info 24 = simple unassigned, 25/26/27 = floats: reject
        if major == 7 {
            return Err("unsupported CBOR simple/float".into());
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
                encode_into(k, out);
                encode_into(v, out);
            }
        }
        Value::Tag(tag, inner) => {
            write_head(out, 6, *tag);
            encode_into(inner, out);
        }
        Value::Null => out.push(0xF6),
        Value::Bool(b) => out.push(if *b { 0xF5 } else { 0xF4 }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cose_roundtrip() {
        let v = Value::Tag(
            16,
            Box::new(Value::List(vec![
                Value::Bytes(vec![1, 2, 3]),
                Value::Map(vec![(Value::Int(1), Value::Int(-65793))]),
                Value::Null,
            ])),
        );
        assert_eq!(decode_all(&encode(&v)).unwrap(), v);
        assert!(decode_all(&[0x1f]).is_err());
    }
}
