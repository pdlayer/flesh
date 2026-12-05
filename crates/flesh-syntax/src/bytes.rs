//! Lossless storage of arbitrary non-UTF-8 byte sequences inside Rust `String`s.
//!
//! Valid UTF-8 sequences decode to their exact Unicode scalar values.
//! Each invalid byte `b` in `0x80..=0xFF` is mapped to a Plane-16 Private Use
//! code point `U+10FE00 | b` (`U+10FE80..=U+10FEFF`, avoiding Unicode
//! noncharacters). At every OS boundary (stdout/stderr, `execve` argv/env,
//! file paths, pipes, `read`, `printf`), `encode` restores the exact original
//! bytes.

use std::ffi::{OsStr, OsString};
use std::os::unix::ffi::{OsStrExt, OsStringExt};
use std::path::PathBuf;

const RAW_BASE: u32 = 0x10FE00;
const RAW_LO: u32 = 0x10FE80;
const RAW_HI: u32 = 0x10FEFF;

/// Returns the original raw byte if `c` is a smuggled non-UTF-8 byte.
#[inline]
pub fn raw_byte(c: char) -> Option<u8> {
    let u = c as u32;
    if (RAW_LO..=RAW_HI).contains(&u) {
        Some((u & 0xFF) as u8)
    } else {
        None
    }
}

/// Decodes arbitrary bytes into a Rust `String` without losing any byte.
///
/// Valid UTF-8 sequences whose code point falls inside the marker range
/// `U+10FE80..=U+10FEFF` are escaped as four individual byte markers so
/// `encode(&decode(x)) == x` holds for every possible byte slice `x`.
pub fn decode(bytes: &[u8]) -> String {
    let push_valid = |out: &mut String, s: &str| {
        if !s.as_bytes().contains(&0xF4) {
            out.push_str(s);
            return;
        }
        let mut buf = [0u8; 4];
        for c in s.chars() {
            if raw_byte(c).is_some() {
                for &b in c.encode_utf8(&mut buf).as_bytes() {
                    out.push(char::from_u32(RAW_BASE | b as u32).unwrap());
                }
            } else {
                out.push(c);
            }
        }
    };
    if let Ok(s) = std::str::from_utf8(bytes) {
        if !bytes.contains(&0xF4) {
            return s.to_owned();
        }
        let mut out = String::with_capacity(bytes.len());
        push_valid(&mut out, s);
        return out;
    }
    let mut out = String::with_capacity(bytes.len());
    let mut rest = bytes;
    while !rest.is_empty() {
        match std::str::from_utf8(rest) {
            Ok(valid) => {
                push_valid(&mut out, valid);
                break;
            }
            Err(e) => {
                let n = e.valid_up_to();
                if n > 0 {
                    push_valid(&mut out, std::str::from_utf8(&rest[..n]).unwrap());
                }
                let b = rest[n];
                // Invalid UTF-8 bytes are always >= 0x80.
                out.push(char::from_u32(RAW_BASE | b as u32).unwrap());
                rest = &rest[n + 1..];
            }
        }
    }
    out
}

/// Encodes a shell `String` back into exact raw bytes for OS boundaries.
pub fn encode(s: &str) -> Vec<u8> {
    // Fast path: U+10FE80..=U+10FEFF always starts with 0xF4 in UTF-8.
    if !s.as_bytes().contains(&0xF4) {
        return s.as_bytes().to_vec();
    }
    let mut out = Vec::with_capacity(s.len());
    let mut buf = [0u8; 4];
    for c in s.chars() {
        if let Some(b) = raw_byte(c) {
            out.push(b);
        } else {
            out.extend_from_slice(c.encode_utf8(&mut buf).as_bytes());
        }
    }
    out
}

/// Decodes an `OsStr` losslessly into a shell `String`.
pub fn decode_os(s: &OsStr) -> String {
    decode(s.as_bytes())
}

/// Converts a shell `String` losslessly into an `OsString`.
pub fn to_os_string(s: &str) -> OsString {
    OsString::from_vec(encode(s))
}

/// Converts a shell `String` losslessly into a `PathBuf`.
pub fn to_path_buf(s: &str) -> PathBuf {
    PathBuf::from(to_os_string(s))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trip_utf8_and_raw() {
        let samples: &[&[u8]] = &[
            b"",
            b"hello world",
            "привет 🌍".as_bytes(),
            // Latin-1 "café"
            b"caf\xe9",
            // CP1251 "привет"
            b"\xef\xf0\xe8\xe2\xe5\xf2",
            // Mixed valid UTF-8 and invalid bytes
            b"ok \xd0\xbf \xff\xfe\x80 end",
            // Truncated UTF-8 sequence
            b"\xe2\x82",
        ];
        for &raw in samples {
            let s = decode(raw);
            assert_eq!(encode(&s), raw);
        }
    }

    #[test]
    fn all_256_bytes() {
        let all: Vec<u8> = (0u8..=255).collect();
        let s = decode(&all);
        assert_eq!(encode(&s), all);
    }

    #[test]
    fn marker_range_has_no_collision() {
        // Literal UTF-8 encodings of U+10FE80..=U+10FEFF must round-trip
        // back to their 4-byte UTF-8 form, not collapse to single bytes.
        for u in RAW_LO..=RAW_HI {
            let c = char::from_u32(u).unwrap();
            let mut buf = [0u8; 4];
            let raw = c.encode_utf8(&mut buf).as_bytes();
            let s = decode(raw);
            assert_eq!(encode(&s), raw);
        }
        // Mixed with invalid bytes right next to a literal marker char.
        let mixed = b"\x80\xF4\x8F\xBA\x80\xFF\xF4\x8F\xBB\xBF";
        assert_eq!(encode(&decode(mixed)), mixed);
    }
}
