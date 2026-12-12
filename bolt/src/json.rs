// Copyright (c) The PlexariDB Authors
//
// This file is part of PlexariDB and is licensed under
// the Apache License 2.0. See LICENSE and NOTICE in the repository root.
//
// SPDX-License-Identifier: Apache-2.0

//! JSON, as far as the server needs it: reading the engine's result rows
//! (PostgreSQL's jsonb text) and writing a client's parameters.
//!
//! Objects keep their keys in order.  Numbers keep their text, so an integer
//! beyond 64 bits or a float's exact digits are decided where the value is
//! used.  Escapes are decoded, surrogate pairs included.

use std::fmt::Write;

pub const MAX_DEPTH: usize = 256;

#[derive(Clone, Debug, PartialEq)]
pub enum Json {
    Null,
    Bool(bool),
    /// The number's text, as written.
    Number(String),
    String(String),
    Array(Vec<Json>),
    Object(Vec<(String, Json)>),
}

impl Json {
    pub fn get(&self, key: &str) -> Option<&Json> {
        match self {
            Json::Object(m) => m.iter().find(|(k, _)| k == key).map(|(_, v)| v),
            _ => None,
        }
    }

    pub fn as_str(&self) -> Option<&str> {
        match self {
            Json::String(s) => Some(s),
            _ => None,
        }
    }

    /// An integer number, if this is one that fits in 64 bits.
    pub fn as_i64(&self) -> Option<i64> {
        match self {
            Json::Number(n) if is_integer(n) => n.parse().ok(),
            _ => None,
        }
    }
}

pub fn is_integer(n: &str) -> bool {
    !n.contains(['.', 'e', 'E']) && !is_nonfinite(n)
}

/// Whether a number's text is NaN or an infinity (the words the parser takes).
pub fn is_nonfinite(n: &str) -> bool {
    matches!(n, "NaN" | "Infinity" | "-Infinity")
}

#[derive(Debug, PartialEq)]
pub struct ParseError(pub &'static str);

pub fn parse(text: &str) -> Result<Json, ParseError> {
    let mut p = Parser { b: text.as_bytes(), i: 0, strict: false, escaped: false, top_escaped: Vec::new(), top: 0 };
    p.ws();
    let v = p.value(0)?;
    p.ws();
    if p.i != p.b.len() {
        return Err(ParseError("text after the value"));
    }
    Ok(v)
}

struct Parser<'a> {
    b: &'a [u8],
    i: usize,
    /// Set when parsing a token's claims: an escape in any key is refused,
    /// and top-level keys whose value held an escape are recorded.
    strict: bool,
    /// Set by string() when the string held an escape.
    escaped: bool,
    /// Top-level keys whose value held an escaped string.
    top_escaped: Vec<String>,
    /// The depth the outermost value is parsed at: claims start deep, so
    /// MAX_DEPTH caps their nesting at their own limit.
    top: usize,
}

/// Parses a token's claims: an object whose keys hold no escape, with no
/// duplicate top-level key, at most `max_members` top-level members and
/// nesting at most `max_depth`.  Also returns the top-level keys whose value
/// held an escaped string, which a claim the server compares exactly must
/// not hold.
pub fn parse_claims(text: &str, max_members: usize, max_depth: usize) -> Result<(Json, Vec<String>), ParseError> {
    let top = MAX_DEPTH - max_depth.min(MAX_DEPTH);
    let mut p = Parser { b: text.as_bytes(), i: 0, strict: true, escaped: false, top_escaped: Vec::new(), top };
    p.ws();
    if p.peek() != Some(b'{') {
        return Err(ParseError("claims are not an object"));
    }
    let v = p.value(top)?;
    p.ws();
    if p.i != p.b.len() {
        return Err(ParseError("text after the claims"));
    }
    let Json::Object(m) = &v else { return Err(ParseError("claims are not an object")) };
    if m.len() > max_members {
        return Err(ParseError("too many claims"));
    }
    for (i, (k, _)) in m.iter().enumerate() {
        if m[..i].iter().any(|(x, _)| x == k) {
            return Err(ParseError("a claim appears twice"));
        }
    }
    Ok((v, p.top_escaped))
}

impl Parser<'_> {
    fn ws(&mut self) {
        while self.i < self.b.len() && matches!(self.b[self.i], b' ' | b'\t' | b'\n' | b'\r') {
            self.i += 1;
        }
    }

    fn peek(&self) -> Option<u8> {
        self.b.get(self.i).copied()
    }

    fn lit(&mut self, s: &[u8], v: Json) -> Result<Json, ParseError> {
        if self.b[self.i..].starts_with(s) {
            self.i += s.len();
            Ok(v)
        } else {
            Err(ParseError("unknown literal"))
        }
    }

    fn value(&mut self, depth: usize) -> Result<Json, ParseError> {
        if depth > MAX_DEPTH {
            return Err(ParseError("nested too deep"));
        }
        match self.peek() {
            Some(b'n') => self.lit(b"null", Json::Null),
            Some(b't') => self.lit(b"true", Json::Bool(true)),
            Some(b'f') => self.lit(b"false", Json::Bool(false)),
            Some(b'"') => self.string().map(Json::String),
            Some(b'[') => {
                self.i += 1;
                let mut a = Vec::new();
                self.ws();
                if self.peek() == Some(b']') {
                    self.i += 1;
                    return Ok(Json::Array(a));
                }
                loop {
                    self.ws();
                    a.push(self.value(depth + 1)?);
                    self.ws();
                    match self.peek() {
                        Some(b',') => self.i += 1,
                        Some(b']') => {
                            self.i += 1;
                            return Ok(Json::Array(a));
                        }
                        _ => return Err(ParseError("expected , or ]")),
                    }
                }
            }
            Some(b'{') => {
                self.i += 1;
                let mut o = Vec::new();
                self.ws();
                if self.peek() == Some(b'}') {
                    self.i += 1;
                    return Ok(Json::Object(o));
                }
                loop {
                    self.ws();
                    if self.peek() != Some(b'"') {
                        return Err(ParseError("expected a key"));
                    }
                    self.escaped = false;
                    let k = self.string()?;
                    if self.strict && self.escaped {
                        return Err(ParseError("an escape in a claim's name"));
                    }
                    self.ws();
                    if self.peek() != Some(b':') {
                        return Err(ParseError("expected :"));
                    }
                    self.i += 1;
                    self.ws();
                    self.escaped = false;
                    let v = self.value(depth + 1)?;
                    if self.strict && self.escaped && depth == self.top {
                        self.top_escaped.push(k.clone());
                    }
                    o.push((k, v));
                    self.ws();
                    match self.peek() {
                        Some(b',') => self.i += 1,
                        Some(b'}') => {
                            self.i += 1;
                            return Ok(Json::Object(o));
                        }
                        _ => return Err(ParseError("expected , or }")),
                    }
                }
            }
            // NaN and the infinities: PostgreSQL's numeric text for the
            // float values JSON has no number for.  The engine's rows hold
            // them where Cypher computed one (0.0 / 0.0, 1.0 / 0).
            Some(b'N') => self.lit(b"NaN", Json::Number("NaN".into())),
            Some(b'I') => self.lit(b"Infinity", Json::Number("Infinity".into())),
            Some(b'-') if self.b[self.i..].starts_with(b"-Infinity") => {
                self.lit(b"-Infinity", Json::Number("-Infinity".into()))
            }
            Some(b'-' | b'0'..=b'9') => {
                let start = self.i;
                self.i += 1;
                while matches!(self.peek(), Some(b'0'..=b'9' | b'.' | b'e' | b'E' | b'+' | b'-')) {
                    self.i += 1;
                }
                // The span is ASCII, so it is valid UTF-8 already.
                Ok(Json::Number(String::from_utf8_lossy(&self.b[start..self.i]).into_owned()))
            }
            _ => Err(ParseError("unexpected character")),
        }
    }

    fn hex4(&mut self) -> Result<u32, ParseError> {
        if self.i + 4 > self.b.len() {
            return Err(ParseError("short \\u escape"));
        }
        let s = std::str::from_utf8(&self.b[self.i..self.i + 4]).map_err(|_| ParseError("bad \\u escape"))?;
        let v = u32::from_str_radix(s, 16).map_err(|_| ParseError("bad \\u escape"))?;
        self.i += 4;
        Ok(v)
    }

    fn string(&mut self) -> Result<String, ParseError> {
        self.i += 1; // the opening quote
        let mut out = Vec::new();
        loop {
            let c = self.peek().ok_or(ParseError("unterminated string"))?;
            self.i += 1;
            match c {
                b'"' => break,
                b'\\' => {
                    self.escaped = true;
                    let e = self.peek().ok_or(ParseError("unterminated escape"))?;
                    self.i += 1;
                    match e {
                        b'"' => out.push(b'"'),
                        b'\\' => out.push(b'\\'),
                        b'/' => out.push(b'/'),
                        b'b' => out.push(0x08),
                        b'f' => out.push(0x0C),
                        b'n' => out.push(b'\n'),
                        b'r' => out.push(b'\r'),
                        b't' => out.push(b'\t'),
                        b'u' => {
                            let mut cp = self.hex4()?;
                            if (0xD800..0xDC00).contains(&cp) {
                                if self.b[self.i..].starts_with(b"\\u") {
                                    self.i += 2;
                                    let lo = self.hex4()?;
                                    if !(0xDC00..0xE000).contains(&lo) {
                                        return Err(ParseError("unpaired surrogate"));
                                    }
                                    cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00);
                                } else {
                                    return Err(ParseError("unpaired surrogate"));
                                }
                            } else if (0xDC00..0xE000).contains(&cp) {
                                return Err(ParseError("unpaired surrogate"));
                            }
                            let ch = char::from_u32(cp).ok_or(ParseError("bad code point"))?;
                            let mut buf = [0u8; 4];
                            out.extend_from_slice(ch.encode_utf8(&mut buf).as_bytes());
                        }
                        _ => return Err(ParseError("unknown escape")),
                    }
                }
                _ => out.push(c),
            }
        }
        String::from_utf8(out).map_err(|_| ParseError("string is not UTF-8"))
    }
}

/// Appends `s` to `out` as a JSON string literal.
pub fn write_string(out: &mut String, s: &str) {
    out.push('"');
    for c in s.chars() {
        match c {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => {
                let _ = write!(out, "\\u{:04x}", c as u32);
            }
            c => out.push(c),
        }
    }
    out.push('"');
}

/// Writes a float as JSON: the shortest digits that read back as the same
/// value, always with a fraction digit so it stays a float.  The engine
/// holds a number as a PostgreSQL numeric, which is a float when it has a
/// fraction digit; a numeric keeps none through a non-negative exponent
/// (1e16 reads as an integer), so such an exponent is written out in
/// positional digits followed by ".0", as the engine writes its own
/// floats.  A negative exponent stays (1e-7 has fraction digits).  Returns
/// None for NaN and the infinities, which JSON cannot hold.
pub fn float_text(f: f64) -> Option<String> {
    if !f.is_finite() {
        return None;
    }
    let s = format!("{f:?}"); // shortest round-trip, e.g. 1.0, 1e300, -0.0
    let Some((mantissa, exp)) = s.split_once('e') else {
        return Some(s);
    };
    let exp: i32 = exp.parse().ok()?;
    if exp < 0 {
        return Some(s);
    }
    let (neg, mantissa) = match mantissa.strip_prefix('-') {
        Some(m) => (true, m),
        None => (false, mantissa),
    };
    let (int_part, frac_part) = mantissa.split_once('.').unwrap_or((mantissa, ""));
    let digits: String = format!("{int_part}{frac_part}");
    let int_len = int_part.len() + exp as usize;
    let mut out = String::with_capacity(int_len + 4);
    if neg {
        out.push('-');
    }
    if digits.len() > int_len {
        out.push_str(&digits[..int_len]);
        out.push('.');
        out.push_str(&digits[int_len..]);
    } else {
        out.push_str(&digits);
        out.push_str(&"0".repeat(int_len - digits.len()));
        out.push_str(".0");
    }
    Some(out)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn nan_and_the_infinities_parse_as_float_numbers() {
        let v = parse(r#"{"n": NaN, "i": Infinity, "m": -Infinity, "l": [NaN, -1]}"#).unwrap();
        assert_eq!(v.get("n"), Some(&Json::Number("NaN".into())));
        assert_eq!(v.get("i"), Some(&Json::Number("Infinity".into())));
        assert_eq!(v.get("m"), Some(&Json::Number("-Infinity".into())));
        assert!(!is_integer("NaN") && !is_integer("-Infinity") && is_integer("-1"));
        assert!(parse("Nan").is_err() && parse("Inf").is_err() && parse("-Inf").is_err());
    }

    #[test]
    fn values_parse_in_order_with_their_number_text() {
        let v = parse(r#"{"b": 1, "a": [true, null, -2.50e3, "x"], "": ["b", "a"]}"#).unwrap();
        let Json::Object(m) = &v else { panic!() };
        assert_eq!(m.iter().map(|(k, _)| k.as_str()).collect::<Vec<_>>(), ["b", "a", ""]);
        assert_eq!(v.get("a"), Some(&Json::Array(vec![
            Json::Bool(true), Json::Null, Json::Number("-2.50e3".into()), Json::String("x".into())])));
        assert_eq!(v.get("b").and_then(Json::as_i64), Some(1));
    }

    #[test]
    fn escapes_are_decoded_surrogates_included() {
        assert_eq!(parse(r#""a\"b\\c\n\u00e9\ud83d\ude42""#).unwrap(), Json::String("a\"b\\c\né🙂".into()));
        assert!(parse(r#""\ud83d""#).is_err());
        assert!(parse(r#""\ude42""#).is_err());
        assert!(parse(r#""\x""#).is_err());
    }

    #[test]
    fn malformed_text_is_refused() {
        for bad in ["", "{", "[1,", "{\"a\" 1}", "tru", "1 2", "{1: 2}"] {
            assert!(parse(bad).is_err(), "{bad}");
        }
        let deep = "[".repeat(MAX_DEPTH + 2) + &"]".repeat(MAX_DEPTH + 2);
        assert!(parse(&deep).is_err());
    }

    #[test]
    fn claims_are_held_to_the_strict_rules() {
        let (v, esc) = parse_claims(r#"{"role": "r", "aud": ["a", "b\u0062"], "n": {"x": 1}}"#, 64, 32).unwrap();
        assert_eq!(v.get("role").and_then(Json::as_str), Some("r"));
        assert_eq!(esc, vec!["aud".to_string()]);
        assert!(parse_claims(r#"{"a": 1, "a": 2}"#, 64, 32).is_err());
        assert!(parse_claims(r#"{"r\u006fle": "x"}"#, 64, 32).is_err());
        assert!(parse_claims(r#"[1]"#, 64, 32).is_err());
        assert!(parse_claims(r#"{"a": 1, "b": 2}"#, 1, 32).is_err());
        let deep = format!("{{\"a\": {}1{}}}", "[".repeat(33), "]".repeat(33));
        assert!(parse_claims(&deep, 64, 32).is_err());
        let ok = format!("{{\"a\": {}1{}}}", "[".repeat(30), "]".repeat(30));
        assert!(parse_claims(&ok, 64, 32).is_ok());
    }

    #[test]
    fn strings_and_floats_write_back() {
        let mut s = String::new();
        write_string(&mut s, "a\"\\\n\u{1}é");
        assert_eq!(s, "\"a\\\"\\\\\\n\\u0001é\"");
        assert_eq!(float_text(1.0).unwrap(), "1.0");
        assert_eq!(float_text(0.1).unwrap(), "0.1");
        assert_eq!(float_text(1e-7).unwrap(), "1e-7");
        // a non-negative exponent is written out, so the engine reads a float
        assert_eq!(float_text(1e16).unwrap(), "10000000000000000.0");
        assert_eq!(float_text(-1.5e17).unwrap(), "-150000000000000000.0");
        assert_eq!(float_text(1e300).unwrap(), format!("1{}.0", "0".repeat(300)));
        for f in [1e16, 1.2345e20, -9.87654321e300, f64::MAX, 1e22] {
            let t = float_text(f).unwrap();
            assert!(t.ends_with(".0") || t.contains('.'), "{t}");
            assert!(!t.contains('e'), "{t}");
            assert_eq!(t.parse::<f64>().unwrap(), f, "{t}");
        }
        assert_eq!(float_text(f64::NAN), None);
        assert_eq!(float_text(f64::INFINITY), None);
    }

    #[test]
    fn generated_and_mutated_json_never_panics() {
        let seeds = [
            r#"{"": ["a", "b"], "a": [1, 2.5e-3, -0], "b": {"s": "q\"\\é😀", "t": true, "n": null}}"#,
            r#"[{"_id": 1, "_labels": ["L"]}, {"year": 2024, "month": 1, "day": 2}]"#,
            r#""plain""#,
        ];
        let mut r = crate::testrng::Rng::new(0x150A);
        for _ in 0..40_000 {
            let k = r.below(seeds.len());
            let b = r.mutate(seeds[k].as_bytes());
            if let Ok(t) = std::str::from_utf8(&b) {
                let _ = parse(t);
                let _ = parse_claims(t, 16, 4);
            }
        }
    }
}

