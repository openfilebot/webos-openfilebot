//! HTTP representation validation for `/piece/{pieceCid}` responses.
//! Port of `PieceResponseValidation.kt`.

use crate::piece_cid::piece_cid_v2_raw_size;

const REJECTED_MEDIA_TYPES: &[&str] = &[
    "text/html",
    "text/plain",
    "text/xml",
    "application/xhtml+xml",
    "application/json",
    "application/xml",
];

pub fn is_rejected_piece_content_type(content_type: Option<&str>) -> bool {
    let Some(ct) = content_type else { return false };
    let media = ct.split(';').next().unwrap_or("").trim().to_ascii_lowercase();
    REJECTED_MEDIA_TYPES.contains(&media.as_str())
}

/// Validate headers of a full-piece response. Returns `Some(reason)` on rejection.
pub fn validate_piece_response_headers(
    status: u16,
    content_type: Option<&str>,
    content_encoding: Option<&str>,
    content_length: Option<i64>,
    piece_cid: &str,
) -> Option<String> {
    if !(200..300).contains(&status) {
        return Some(format!("non-2xx ({status})"));
    }
    if is_rejected_piece_content_type(content_type) {
        return Some(format!("unexpected Content-Type ({})", content_type.unwrap_or("")));
    }
    if let Some(enc) = content_encoding {
        let e = enc.trim().to_ascii_lowercase();
        if e != "identity" {
            return Some(format!("unexpected Content-Encoding ({enc})"));
        }
    }
    if let Some(expected) = piece_cid_v2_raw_size(piece_cid) {
        if let Some(cl) = content_length {
            if cl >= 0 && cl as u64 != expected {
                return Some(format!("Content-Length mismatch (got {cl}, expected {expected})"));
            }
        }
    }
    None
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedContentRange {
    pub start: u64,
    pub end_inclusive: u64,
    pub total: Option<u64>,
}

pub fn parse_content_range_header(header: &str) -> Option<ParsedContentRange> {
    let h = header.trim();
    // bytes <start>-<end>/<total|*>
    let rest = h.get(5..)?.trim_start();
    // case-insensitive "bytes"
    if !h[..5].eq_ignore_ascii_case("bytes") {
        return None;
    }
    let (range, total_raw) = rest.split_once('/')?;
    let (s, e) = range.split_once('-')?;
    let start: u64 = s.trim().parse().ok()?;
    let end: u64 = e.trim().parse().ok()?;
    if end < start {
        return None;
    }
    let total = if total_raw.trim() == "*" {
        None
    } else {
        Some(total_raw.trim().parse::<u64>().ok()?)
    };
    if let Some(t) = total {
        if end >= t {
            return None;
        }
    }
    Some(ParsedContentRange { start, end_inclusive: end, total })
}

/// Validate a ranged response for `[expected_start..expected_end]` of `expected_total`.
pub fn validate_piece_range_headers(
    status: u16,
    content_type: Option<&str>,
    content_encoding: Option<&str>,
    content_length: Option<i64>,
    content_range: Option<&str>,
    piece_cid: &str,
    expected_start: u64,
    expected_end_inclusive: u64,
    expected_total: u64,
) -> Option<String> {
    assert!(expected_end_inclusive >= expected_start && expected_total > expected_end_inclusive);
    if is_rejected_piece_content_type(content_type) {
        return Some(format!("unexpected Content-Type ({})", content_type.unwrap_or("")));
    }
    if let Some(enc) = content_encoding {
        let e = enc.trim().to_ascii_lowercase();
        if e != "identity" {
            return Some(format!("unexpected Content-Encoding ({enc})"));
        }
    }
    if let Some(cid_size) = piece_cid_v2_raw_size(piece_cid) {
        if cid_size != expected_total {
            return Some(format!(
                "expectedTotal ({expected_total}) disagrees with PieceCIDv2 size ({cid_size})"
            ));
        }
    }
    let is_full = expected_start == 0 && expected_end_inclusive == expected_total - 1;
    if status == 200 {
        if !is_full {
            return Some(format!(
                "unexpected 200 OK for sub-range [{expected_start}-{expected_end_inclusive}] (expected 206 Partial Content)"
            ));
        }
        if let Some(cl) = content_length {
            if cl >= 0 && cl as u64 != expected_total {
                return Some(format!("Content-Length mismatch (got {cl}, expected {expected_total})"));
            }
        }
        return None;
    }
    if status != 206 {
        return Some(format!("expected 206 Partial Content, got {status}"));
    }
    let cr = content_range.ok_or_else(|| "missing Content-Range on 206 response".to_string());
    let cr = match cr {
        Ok(v) => v,
        Err(e) => return Some(e),
    };
    let parsed = match parse_content_range_header(cr) {
        Some(p) => p,
        None => return Some(format!("malformed Content-Range ({cr})")),
    };
    if parsed.start != expected_start || parsed.end_inclusive != expected_end_inclusive {
        return Some(format!(
            "Content-Range offset mismatch (got {}-{}, expected {expected_start}-{expected_end_inclusive})",
            parsed.start, parsed.end_inclusive
        ));
    }
    if let Some(t) = parsed.total {
        if t != expected_total {
            return Some(format!("Content-Range total mismatch (got {t}, expected {expected_total})"));
        }
    }
    let expected_len = expected_end_inclusive - expected_start + 1;
    if let Some(cl) = content_length {
        if cl >= 0 && cl as u64 != expected_len {
            return Some(format!("206 Content-Length mismatch (got {cl}, expected {expected_len})"));
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::piece_cid::compute_piece_cid_v2;

    #[test]
    fn range_validation() {
        let cid = compute_piece_cid_v2(&vec![0x2Au8; 2048]);
        assert!(validate_piece_range_headers(206, Some("application/octet-stream"), None, Some(512), Some("bytes 512-1023/2048"), &cid, 512, 1023, 2048).is_none());
        assert!(validate_piece_range_headers(200, Some("application/octet-stream"), None, Some(2048), None, &cid, 512, 1023, 2048).is_some());
        assert!(validate_piece_range_headers(206, Some("text/html"), None, Some(512), Some("bytes 512-1023/2048"), &cid, 512, 1023, 2048).is_some());
        assert!(parse_content_range_header("bytes 0-99/*").is_some());
        assert!(parse_content_range_header("bytes 99-0/100").is_none());
    }

    #[test]
    fn full_validation() {
        let cid = compute_piece_cid_v2(&vec![1u8; 100]);
        assert!(validate_piece_response_headers(200, Some("application/octet-stream"), None, Some(100), &cid).is_none());
        assert!(validate_piece_response_headers(200, Some("text/html"), None, Some(100), &cid).is_some());
        assert!(validate_piece_response_headers(200, Some("application/octet-stream"), Some("gzip"), Some(100), &cid).is_some());
        assert!(validate_piece_response_headers(200, Some("application/octet-stream"), None, Some(99), &cid).is_some());
        assert!(validate_piece_response_headers(404, Some("application/octet-stream"), None, None, &cid).is_some());
    }
}
