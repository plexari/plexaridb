// Copyright (c) The PlexariDB Authors
//
// This file is part of PlexariDB and is licensed under
// the Apache License 2.0. See LICENSE and NOTICE in the repository root.
//
// SPDX-License-Identifier: Apache-2.0

//! PackStream, Bolt's value encoding.
//!
//! The decoder reads a client's bytes, so nothing it allocates is sized by a
//! length the client wrote beyond the bytes actually present, and nesting is
//! capped.  Maps keep their order and their duplicates; the caller decides
//! what a duplicate key means.

use std::fmt;

/// Deepest nesting a decoded value may have.
pub const MAX_DEPTH: usize = 256;
/// The most values one message may decode to.  A decoded value takes tens
/// of bytes where its encoding may take one, so a message's size alone does
/// not bound the memory its tree takes; this does.
pub const MAX_VALUES: usize = 4 << 20;

#[derive(Clone, Debug, PartialEq)]
pub enum Value {
    Null,
    Bool(bool),
    Int(i64),
    Float(f64),
    Bytes(Vec<u8>),
    String(String),
    List(Vec<Value>),
    Map(Vec<(String, Value)>),
    Struct(u8, Vec<Value>),
}

impl Value {
    pub fn str(s: impl Into<String>) -> Value {
        Value::String(s.into())
    }

    /// Returns the value of a map's key, at its first occurrence.  Returns
    /// None when this is not a map or the key is absent.
    pub fn get(&self, key: &str) -> Option<&Value> {
        match self {
            Value::Map(m) => m.iter().find(|(k, _)| k == key).map(|(_, v)| v),
            _ => None,
        }
    }

    pub fn as_str(&self) -> Option<&str> {
        match self {
            Value::String(s) => Some(s),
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

#[derive(Debug, PartialEq)]
pub enum DecodeError {
    Truncated,
    TooDeep,
    BadMarker(u8),
    BadUtf8,
    MapKeyNotString,
    TooMany,
}

impl fmt::Display for DecodeError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            DecodeError::Truncated => write!(f, "value ends early"),
            DecodeError::TooDeep => write!(f, "value nested deeper than {MAX_DEPTH} levels"),
            DecodeError::BadMarker(m) => write!(f, "unknown marker 0x{m:02X}"),
            DecodeError::BadUtf8 => write!(f, "string is not UTF-8"),
            DecodeError::MapKeyNotString => write!(f, "map key is not a string"),
            DecodeError::TooMany => write!(f, "more than {MAX_VALUES} values in one message"),
        }
    }
}

// ---- encoding ----

/// Encodes a string: its header, then its bytes.
pub fn encode_str(out: &mut Vec<u8>, s: &str) {
    encode_header(out, s.len(), 0x80, 0xD0);
    out.extend_from_slice(s.as_bytes());
}

pub fn encode(out: &mut Vec<u8>, v: &Value) {
    match v {
        Value::Null => out.push(0xC0),
        Value::Bool(false) => out.push(0xC2),
        Value::Bool(true) => out.push(0xC3),
        Value::Int(i) => encode_int(out, *i),
        Value::Float(f) => {
            out.push(0xC1);
            out.extend_from_slice(&f.to_bits().to_be_bytes());
        }
        Value::Bytes(b) => {
            let n = b.len();
            if n <= 0xFF {
                out.push(0xCC);
                out.push(n as u8);
            } else if n <= 0xFFFF {
                out.push(0xCD);
                out.extend_from_slice(&(n as u16).to_be_bytes());
            } else {
                out.push(0xCE);
                out.extend_from_slice(&(n as u32).to_be_bytes());
            }
            out.extend_from_slice(b);
        }
        Value::String(s) => {
            encode_header(out, s.len(), 0x80, 0xD0);
            out.extend_from_slice(s.as_bytes());
        }
        Value::List(l) => {
            encode_header(out, l.len(), 0x90, 0xD4);
            for x in l {
                encode(out, x);
            }
        }
        Value::Map(m) => {
            encode_header(out, m.len(), 0xA0, 0xD8);
            for (k, x) in m {
                encode_header(out, k.len(), 0x80, 0xD0);
                out.extend_from_slice(k.as_bytes());
                encode(out, x);
            }
        }
        Value::Struct(tag, fields) => {
            // Bolt structures have at most 15 fields.
            debug_assert!(fields.len() < 16);
            out.push(0xB0 | (fields.len() as u8 & 0x0F));
            out.push(*tag);
            for x in fields {
                encode(out, x);
            }
        }
    }
}

pub fn encode_int(out: &mut Vec<u8>, i: i64) {
    if (-16..=127).contains(&i) {
        out.push(i as i8 as u8);
    } else if (-128..-16).contains(&i) {
        out.push(0xC8);
        out.push(i as i8 as u8);
    } else if (i16::MIN as i64..=i16::MAX as i64).contains(&i) {
        out.push(0xC9);
        out.extend_from_slice(&(i as i16).to_be_bytes());
    } else if (i32::MIN as i64..=i32::MAX as i64).contains(&i) {
        out.push(0xCA);
        out.extend_from_slice(&(i as i32).to_be_bytes());
    } else {
        out.push(0xCB);
        out.extend_from_slice(&i.to_be_bytes());
    }
}

/// Encodes a sized value's header.  A size below 16 goes in the low nibble
/// of the `tiny` marker; a larger one follows marker `base8`, `base8 + 1` or
/// `base8 + 2` as 8, 16 or 32 bits.
pub fn encode_header(out: &mut Vec<u8>, n: usize, tiny: u8, base8: u8) {
    if n < 16 {
        out.push(tiny | n as u8);
    } else if n <= 0xFF {
        out.push(base8);
        out.push(n as u8);
    } else if n <= 0xFFFF {
        out.push(base8 + 1);
        out.extend_from_slice(&(n as u16).to_be_bytes());
    } else {
        out.push(base8 + 2);
        out.extend_from_slice(&(n as u32).to_be_bytes());
    }
}

// ---- decoding ----

pub struct Decoder<'a> {
    buf: &'a [u8],
    pos: usize,
    values: usize,
}

impl<'a> Decoder<'a> {
    pub fn new(buf: &'a [u8]) -> Self {
        Decoder { buf, pos: 0, values: 0 }
    }

    pub fn remaining(&self) -> usize {
        self.buf.len() - self.pos
    }

    fn take(&mut self, n: usize) -> Result<&'a [u8], DecodeError> {
        if self.remaining() < n {
            return Err(DecodeError::Truncated);
        }
        let s = &self.buf[self.pos..self.pos + n];
        self.pos += n;
        Ok(s)
    }

    fn u8(&mut self) -> Result<u8, DecodeError> {
        Ok(self.take(1)?[0])
    }

    fn be(&mut self, n: usize) -> Result<u64, DecodeError> {
        Ok(self.take(n)?.iter().fold(0u64, |a, &b| (a << 8) | b as u64))
    }

    /// Reads a structure's header and returns its tag and field count.
    pub fn struct_header(&mut self) -> Result<(u8, usize), DecodeError> {
        let m = self.u8()?;
        if m & 0xF0 != 0xB0 {
            return Err(DecodeError::BadMarker(m));
        }
        Ok((self.u8()?, (m & 0x0F) as usize))
    }

    pub fn value(&mut self) -> Result<Value, DecodeError> {
        self.value_at(0)
    }

    fn value_at(&mut self, depth: usize) -> Result<Value, DecodeError> {
        if depth > MAX_DEPTH {
            return Err(DecodeError::TooDeep);
        }
        self.values += 1;
        if self.values > MAX_VALUES {
            return Err(DecodeError::TooMany);
        }
        let m = self.u8()?;
        Ok(match m {
            0x00..=0x7F => Value::Int(m as i64),
            0xF0..=0xFF => Value::Int(m as i8 as i64),
            0xC0 => Value::Null,
            0xC2 => Value::Bool(false),
            0xC3 => Value::Bool(true),
            0xC1 => Value::Float(f64::from_bits(self.be(8)?)),
            0xC8 => Value::Int(self.u8()? as i8 as i64),
            0xC9 => Value::Int(self.be(2)? as u16 as i16 as i64),
            0xCA => Value::Int(self.be(4)? as u32 as i32 as i64),
            0xCB => Value::Int(self.be(8)? as i64),
            0xCC..=0xCE => {
                let n = self.size(m - 0xCC)?;
                Value::Bytes(self.take(n)?.to_vec())
            }
            0x80..=0x8F => self.string((m & 0x0F) as usize)?,
            0xD0..=0xD2 => {
                let n = self.size(m - 0xD0)?;
                self.string(n)?
            }
            0x90..=0x9F => self.list((m & 0x0F) as usize, depth)?,
            0xD4..=0xD6 => {
                let n = self.size(m - 0xD4)?;
                self.list(n, depth)?
            }
            0xA0..=0xAF => self.map((m & 0x0F) as usize, depth)?,
            0xD8..=0xDA => {
                let n = self.size(m - 0xD8)?;
                self.map(n, depth)?
            }
            0xB0..=0xBF => {
                let tag = self.u8()?;
                let n = (m & 0x0F) as usize;
                let mut fields = Vec::with_capacity(n);
                for _ in 0..n {
                    fields.push(self.value_at(depth + 1)?);
                }
                Value::Struct(tag, fields)
            }
            _ => return Err(DecodeError::BadMarker(m)),
        })
    }

    /// Reads a big-endian size of 8, 16 or 32 bits, for k = 0, 1 or 2.
    fn size(&mut self, k: u8) -> Result<usize, DecodeError> {
        Ok(self.be(1 << k)? as usize)
    }

    fn string(&mut self, n: usize) -> Result<Value, DecodeError> {
        let b = self.take(n)?;
        String::from_utf8(b.to_vec()).map(Value::String).map_err(|_| DecodeError::BadUtf8)
    }

    // Every element takes at least one byte: a claimed count beyond the bytes
    // left is refused before anything is allocated for it.
    fn list(&mut self, n: usize, depth: usize) -> Result<Value, DecodeError> {
        if n > self.remaining() {
            return Err(DecodeError::Truncated);
        }
        let mut l = Vec::with_capacity(n.min(MAX_VALUES - self.values.min(MAX_VALUES)));
        for _ in 0..n {
            l.push(self.value_at(depth + 1)?);
        }
        Ok(Value::List(l))
    }

    fn map(&mut self, n: usize, depth: usize) -> Result<Value, DecodeError> {
        if n.saturating_mul(2) > self.remaining() {
            return Err(DecodeError::Truncated);
        }
        let mut m = Vec::with_capacity(n.min(MAX_VALUES - self.values.min(MAX_VALUES)));
        for _ in 0..n {
            let k = match self.value_at(depth + 1)? {
                Value::String(s) => s,
                _ => return Err(DecodeError::MapKeyNotString),
            };
            m.push((k, self.value_at(depth + 1)?));
        }
        Ok(Value::Map(m))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn round(v: Value) {
        let mut b = Vec::new();
        encode(&mut b, &v);
        let mut d = Decoder::new(&b);
        assert_eq!(d.value().unwrap(), v);
        assert_eq!(d.remaining(), 0);
    }

    #[test]
    fn ints_take_their_smallest_form() {
        for (i, len) in [
            (0i64, 1), (127, 1), (-16, 1), (-17, 2), (-128, 2), (128, 3), (-129, 3),
            (32767, 3), (32768, 5), (-32769, 5), (2147483647, 5), (2147483648, 9),
            (i64::MIN, 9), (i64::MAX, 9),
        ] {
            let mut b = Vec::new();
            encode(&mut b, &Value::Int(i));
            assert_eq!(b.len(), len, "{i}");
            round(Value::Int(i));
        }
    }

    #[test]
    fn every_kind_round_trips_at_each_size_boundary() {
        for n in [0usize, 15, 16, 255, 256, 65535, 65536] {
            round(Value::String("x".repeat(n)));
            round(Value::Bytes(vec![7; n]));
            if n <= 65536 {
                round(Value::List(vec![Value::Int(1); n]));
            }
            if n <= 256 {
                round(Value::Map((0..n).map(|i| (format!("k{i}"), Value::Null)).collect()));
            }
        }
        round(Value::Float(1.5));
        round(Value::Float(-0.0));
        round(Value::Bool(true));
        round(Value::Null);
        round(Value::Struct(0x4E, vec![Value::Int(1), Value::List(vec![]), Value::Map(vec![])]));
        round(Value::String("é漢字🙂".into()));
    }

    #[test]
    fn a_claimed_length_beyond_the_bytes_present_allocates_nothing() {
        // A list of 4 billion elements in five bytes.
        assert_eq!(Decoder::new(&[0xD6, 0xFF, 0xFF, 0xFF, 0xFF]).value(), Err(DecodeError::Truncated));
        assert_eq!(Decoder::new(&[0xDA, 0xFF, 0xFF, 0xFF, 0xFF]).value(), Err(DecodeError::Truncated));
        assert_eq!(Decoder::new(&[0xD2, 0x7F, 0xFF, 0xFF, 0xFF]).value(), Err(DecodeError::Truncated));
    }

    #[test]
    fn nesting_is_capped() {
        let mut b = vec![0x91; MAX_DEPTH + 2];
        b.push(0xC0);
        assert_eq!(Decoder::new(&b).value(), Err(DecodeError::TooDeep));
        let mut ok = vec![0x91; MAX_DEPTH];
        ok.push(0xC0);
        assert!(Decoder::new(&ok).value().is_ok());
    }

    #[test]
    fn malformed_input_is_refused() {
        assert_eq!(Decoder::new(&[0xC7]).value(), Err(DecodeError::BadMarker(0xC7)));
        assert_eq!(Decoder::new(&[0x82, 0xFF, 0xFE]).value(), Err(DecodeError::BadUtf8));
        assert_eq!(Decoder::new(&[0xA1, 0x01, 0xC0]).value(), Err(DecodeError::MapKeyNotString));
        assert_eq!(Decoder::new(&[0xC9, 0x01]).value(), Err(DecodeError::Truncated));
    }

    #[test]
    fn a_map_keeps_its_order_and_duplicates() {
        let b = [0xA2, 0x81, b'a', 0x01, 0x81, b'a', 0x02];
        let v = Decoder::new(&b).value().unwrap();
        assert_eq!(v, Value::Map(vec![("a".into(), Value::Int(1)), ("a".into(), Value::Int(2))]));
        assert_eq!(v.get("a"), Some(&Value::Int(1)));
    }

    #[test]
    fn generated_and_mutated_messages_never_panic() {
        let mut seeds = Vec::new();
        for v in [
            Value::Map(vec![("q".into(), Value::str("RETURN $x")), ("p".into(), Value::List(vec![Value::Int(-1), Value::Float(0.5), Value::Null]))]),
            Value::Struct(0x10, vec![Value::str("x"), Value::Map(vec![]), Value::Map(vec![("db".into(), Value::Bytes(vec![1, 2, 3]))])]),
            Value::List((0..40).map(|i| Value::Int(i * 1_000_000)).collect()),
            Value::str(&"é".repeat(300)),
        ] {
            let mut b = Vec::new();
            encode(&mut b, &v);
            seeds.push(b);
        }
        let mut r = crate::testrng::Rng::new(0xB017);
        for i in 0..40_000 {
            let n = r.below(96);
            let k = r.below(seeds.len());
            let b = if i % 3 == 0 { r.bytes(n) } else { r.mutate(&seeds[k]) };
            let _ = Decoder::new(&b).value();
            let mut d = Decoder::new(&b);
            if d.struct_header().is_ok() {
                while d.value().is_ok() {}
            }
        }
    }

    #[test]
    fn a_message_is_held_to_its_value_budget() {
        // A list header claiming MAX_VALUES + 1 one-byte values, followed by
        // the values, is refused rather than decoded into a tree that size.
        let n = MAX_VALUES + 1;
        let mut b = vec![0xD6];
        b.extend_from_slice(&(n as u32).to_be_bytes());
        b.resize(b.len() + n, 0x01);
        assert_eq!(Decoder::new(&b).value(), Err(DecodeError::TooMany));
        // A header that claims more elements than there are bytes left
        // reserves no memory for them.
        let mut lie = vec![0xD6];
        lie.extend_from_slice(&u32::MAX.to_be_bytes());
        assert_eq!(Decoder::new(&lie).value(), Err(DecodeError::Truncated));
    }
}

