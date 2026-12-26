// Copyright (c) The PlexariDB Authors
//
// This file is part of PlexariDB and is licensed under
// the Apache License 2.0. See LICENSE and NOTICE in the repository root.
//
// SPDX-License-Identifier: Apache-2.0

//! Converts the engine's JSON values to Bolt values, and a client's
//! parameters to the engine's JSON.  The engine is the plexaridb extension,
//! which the server calls through pdb_cypher_bolt.
//!
//! The engine returns each row as jsonb: a node is an object with `_id` and
//! `_labels`, a relationship one with `_id`, `_type`, `_start` and `_end`, a
//! path `{"_path": [node, rel, node, ...]}`, and a temporal or spatial value a
//! map of exactly one known key set.  Each becomes its PackStream structure;
//! anything else stays a plain value.  On Bolt 5 the graph structures carry
//! their element ids, the id as text.

use std::collections::HashMap;
use crate::json::{self, Json};
use crate::packstream::{self, Value};

pub const NANOS_PER_SECOND: i64 = 1_000_000_000;
pub const SECONDS_PER_DAY: i64 = 86_400;
pub const MAX_OFFSET_SECONDS: i64 = 64_800;
pub const MAX_TEMPORAL_YEAR: i64 = 999_999_999;
pub const MAX_TEMPORAL_DAYS: i64 = MAX_TEMPORAL_YEAR * 366;
pub const MAX_TEMPORAL_SECONDS: i64 = MAX_TEMPORAL_DAYS * SECONDS_PER_DAY;
pub const MAX_DURATION_PART: i64 = 1 << 40;

pub mod tag {
    pub const NODE: u8 = 0x4E;
    pub const RELATIONSHIP: u8 = 0x52;
    pub const UNBOUND_RELATIONSHIP: u8 = 0x72;
    pub const PATH: u8 = 0x50;
    pub const DATE: u8 = 0x44;
    pub const TIME: u8 = 0x54;
    pub const LOCAL_TIME: u8 = 0x74;
    pub const LOCAL_DATETIME: u8 = 0x64;
    pub const DATETIME: u8 = 0x49;
    pub const DATETIME_LEGACY: u8 = 0x46;
    pub const DATETIME_ZONED: u8 = 0x69;
    pub const DATETIME_ZONED_LEGACY: u8 = 0x66;
    pub const DURATION: u8 = 0x45;
    pub const POINT2D: u8 = 0x58;
    pub const POINT3D: u8 = 0x59;
}

/// Returns whether `k` is one of the engine's own keys, which never appear
/// among a graph value's properties.
fn is_engine_key(k: &str) -> bool {
    matches!(
        k,
        "_id" | "_labels" | "_type" | "_start" | "_end" | "_stub" | "_path" | "_neo4j_id"
            | "_neo4j_labels" | "_rev" | "_updated_at" | "_uuid" | "_ttl_expires"
    ) || k.starts_with("_meta_")
}

fn within(v: i64, bound: i64) -> bool {
    v >= -bound && v <= bound
}

/// Returns the days from 1970-01-01 to a proleptic Gregorian date, by
/// Howard Hinnant's days_from_civil algorithm; civil_from_days inverts it.
pub fn days_from_civil(y: i64, m: i64, d: i64) -> i64 {
    let y = if m <= 2 { y - 1 } else { y };
    let era = if y >= 0 { y } else { y - 399 } / 400;
    let yoe = y - era * 400;
    let doy = (153 * (if m > 2 { m - 3 } else { m + 9 }) + 2) / 5 + d - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

pub fn civil_from_days(z: i64) -> (i64, i64, i64) {
    let z = z + 719_468;
    let era = if z >= 0 { z } else { z - 146_096 } / 146_097;
    let doe = z - era * 146_097;
    let yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365;
    let doy = doe - (365 * yoe + yoe / 4 - yoe / 100);
    let mp = (5 * doy + 2) / 153;
    let d = doy - (153 * mp + 2) / 5 + 1;
    let m = if mp < 10 { mp + 3 } else { mp - 9 };
    (yoe + era * 400 + if m <= 2 { 1 } else { 0 }, m, d)
}

/// Parses a UTC offset written as "Z", "+01", "+0130", "+01:30" or
/// "+01:30:15" and returns it in seconds east of UTC.  Returns None for a
/// named zone, an offset beyond 18 hours, or anything else.
pub fn zone_offset_seconds(z: &str) -> Option<i64> {
    if z == "Z" {
        return Some(0);
    }
    // The slices below cut at byte positions, which fall inside a character
    // of more than one byte; no offset has one.
    if !z.is_ascii() {
        return None;
    }
    let (sign, rest) = match z.as_bytes().first()? {
        b'+' => (1, &z[1..]),
        b'-' => (-1, &z[1..]),
        _ => return None,
    };
    let num = |s: &str| -> Option<i64> {
        if s.len() == 2 && s.bytes().all(|b| b.is_ascii_digit()) { s.parse().ok() } else { None }
    };
    let (h, m, s) = match rest.len() {
        2 => (num(rest)?, 0, 0),
        4 => (num(&rest[..2])?, num(&rest[2..])?, 0),
        5 if &rest[2..3] == ":" => (num(&rest[..2])?, num(&rest[3..])?, 0),
        8 if &rest[2..3] == ":" && &rest[5..6] == ":" => {
            (num(&rest[..2])?, num(&rest[3..5])?, num(&rest[6..])?)
        }
        _ => return None,
    };
    if h > 18 || m > 59 || s > 59 {
        return None;
    }
    let off = sign * (h * 3600 + m * 60 + s);
    (off.abs() <= MAX_OFFSET_SECONDS).then_some(off)
}

/// Writes an offset in seconds as "+01:00", with ":ss" added when it has
/// seconds.
pub fn offset_text(offset: i64) -> String {
    let a = offset.abs();
    let sign = if offset < 0 { '-' } else { '+' };
    if a % 60 != 0 {
        format!("{sign}{:02}:{:02}:{:02}", a / 3600, a / 60 % 60, a % 60)
    } else {
        format!("{sign}{:02}:{:02}", a / 3600, a / 60 % 60)
    }
}

// ---- results: engine JSON -> Bolt ----

/// Converts a JSON number to a Bolt value: an integer when it has no
/// fraction or exponent and fits in 64 bits, otherwise a float.  PostgreSQL's jsonb writes a
/// large float in plain digits (1e100 as a 1 and a hundred zeros), so an
/// integer beyond 64 bits is the float it stands for.
fn number(n: &str) -> Value {
    if json::is_integer(n) {
        if let Ok(i) = n.parse::<i64>() {
            return Value::Int(i);
        }
    }
    Value::Float(n.parse().unwrap_or(0.0))
}

/// One member of a JSON object, borrowed from its text: the key (decoded
/// only when it holds an escape) and the value's text.
pub struct Member<'a> {
    pub key: std::borrow::Cow<'a, str>,
    pub value: &'a str,
}

/// A reader over JSON text in place.  It checks less than the full parser
/// where the engine's jsonb output cannot go wrong (it is valid JSON); on any
/// error the caller falls back to the full parser.
struct Scan<'a> {
    t: &'a str,
    b: &'a [u8],
    i: usize,
}

impl<'a> Scan<'a> {
    fn new(t: &'a str) -> Scan<'a> {
        Scan { t, b: t.as_bytes(), i: 0 }
    }

    fn ws(&mut self) {
        while self.i < self.b.len() && matches!(self.b[self.i], b' ' | b'\t' | b'\n' | b'\r') {
            self.i += 1;
        }
    }

    fn peek(&self) -> Option<u8> {
        self.b.get(self.i).copied()
    }

    /// Reads a string from its opening quote and moves past its closing
    /// quote.  Returns the contents' start and end offsets and whether they
    /// hold an escape.
    fn string(&mut self) -> Result<(usize, usize, bool), ()> {
        let start = self.i + 1;
        let mut j = start;
        let mut esc = false;
        while j < self.b.len() {
            match self.b[j] {
                b'"' => {
                    self.i = j + 1;
                    return Ok((start, j, esc));
                }
                b'\\' => {
                    esc = true;
                    j += 2;
                }
                _ => j += 1,
            }
        }
        Err(())
    }

    /// Moves past one value.
    fn skip(&mut self, depth: usize) -> Result<(), ()> {
        if depth > json::MAX_DEPTH {
            return Err(());
        }
        match self.peek().ok_or(())? {
            b'"' => self.string().map(|_| ()),
            b'[' | b'{' => {
                let close = if self.b[self.i] == b'[' { b']' } else { b'}' };
                self.i += 1;
                self.ws();
                if self.peek() == Some(close) {
                    self.i += 1;
                    return Ok(());
                }
                loop {
                    self.ws();
                    if close == b'}' {
                        if self.peek() != Some(b'"') {
                            return Err(());
                        }
                        self.string()?;
                        self.ws();
                        if self.peek() != Some(b':') {
                            return Err(());
                        }
                        self.i += 1;
                        self.ws();
                    }
                    self.skip(depth + 1)?;
                    self.ws();
                    match self.peek() {
                        Some(b',') => self.i += 1,
                        Some(c) if c == close => {
                            self.i += 1;
                            return Ok(());
                        }
                        _ => return Err(()),
                    }
                }
            }
            b'n' | b't' | b'f' | b'N' | b'I' | b'-' | b'0'..=b'9' => {
                let start = self.i;
                while matches!(self.peek(), Some(b'a'..=b'z' | b'A'..=b'Z' | b'0'..=b'9' | b'.' | b'+' | b'-')) {
                    self.i += 1;
                }
                if self.i == start {
                    return Err(());
                }
                Ok(())
            }
            _ => Err(()),
        }
    }
}

/// Returns the members of the JSON object `text` holds, in order, or an
/// error when `text` is not exactly one object.
pub fn members(text: &str) -> Result<Vec<Member<'_>>, ()> {
    let mut s = Scan::new(text);
    s.ws();
    if s.peek() != Some(b'{') {
        return Err(());
    }
    s.i += 1;
    let mut out = Vec::new();
    s.ws();
    if s.peek() == Some(b'}') {
        s.i += 1;
    } else {
        loop {
            s.ws();
            if s.peek() != Some(b'"') {
                return Err(());
            }
            let q = s.i;
            let (a, b, esc) = s.string()?;
            let key = if esc {
                match json::parse(&text[q..s.i]) {
                    Ok(Json::String(k)) => std::borrow::Cow::Owned(k),
                    _ => return Err(()),
                }
            } else {
                std::borrow::Cow::Borrowed(&text[a..b])
            };
            s.ws();
            if s.peek() != Some(b':') {
                return Err(());
            }
            s.i += 1;
            s.ws();
            let v = s.i;
            s.skip(1)?;
            out.push(Member { key, value: &text[v..s.i] });
            s.ws();
            match s.peek() {
                Some(b',') => s.i += 1,
                Some(b'}') => {
                    s.i += 1;
                    break;
                }
                _ => return Err(()),
            }
        }
    }
    s.ws();
    if s.i != text.len() {
        return Err(());
    }
    Ok(out)
}

pub struct Encoder {
    /// Set for Bolt 5, where a DateTime carries UTC seconds and graph
    /// values carry element ids.
    pub v5: bool,
}

impl Encoder {
    pub fn value(&self, j: &Json) -> Value {
        self.value_in(j, false)
    }

    /// Writes the bytes packstream::encode(&self.value(j)) would, without
    /// building the whole value: scalars, lists and plain maps straight from
    /// the JSON, and a graph value or a temporal or spatial map through its
    /// Value.
    pub fn write(&self, out: &mut Vec<u8>, j: &Json) {
        self.write_in(out, j, false)
    }

    /// Writes the bytes self.write(&json::parse(text)) would, reading the
    /// text in place, with no tree for scalars, lists and plain maps.  A map
    /// that may be a graph value (an _id or _path key) or a temporal or
    /// spatial one (every key one of FIELDS) is parsed and written through
    /// its Value, so those rules live in one place.  Returns an error on text
    /// it cannot read, and the caller then parses that text whole.
    pub fn write_text(&self, out: &mut Vec<u8>, text: &str) -> Result<(), ()> {
        self.stream(out, text.trim_matches(|c| matches!(c, ' ' | '\t' | '\n' | '\r')), 0)
    }

    fn stream(&self, out: &mut Vec<u8>, t: &str, depth: usize) -> Result<(), ()> {
        if depth > json::MAX_DEPTH {
            return Err(());
        }
        match t.as_bytes().first().ok_or(())? {
            b'n' if t == "null" => out.push(0xC0),
            b't' if t == "true" => out.push(0xC3),
            b'f' if t == "false" => out.push(0xC2),
            b'-' | b'0'..=b'9' => {
                if !t.bytes().all(|c| matches!(c, b'0'..=b'9' | b'.' | b'e' | b'E' | b'+' | b'-')) {
                    return Err(());
                }
                packstream::encode(out, &number(t));
            }
            b'"' => {
                let mut s = Scan::new(t);
                let (a, b, esc) = s.string()?;
                if s.i != t.len() {
                    return Err(());
                }
                if esc {
                    match json::parse(t) {
                        Ok(Json::String(v)) => packstream::encode_str(out, &v),
                        _ => return Err(()),
                    }
                } else {
                    packstream::encode_str(out, &t[a..b]);
                }
            }
            b'[' => {
                let mut s = Scan::new(t);
                s.i = 1;
                let at = out.len();
                let mut n = 0usize;
                s.ws();
                if s.peek() == Some(b']') {
                    s.i += 1;
                } else {
                    loop {
                        s.ws();
                        let v = s.i;
                        s.skip(depth + 1)?;
                        self.stream(out, &t[v..s.i], depth + 1)?;
                        n += 1;
                        s.ws();
                        match s.peek() {
                            Some(b',') => s.i += 1,
                            Some(b']') => {
                                s.i += 1;
                                break;
                            }
                            _ => return Err(()),
                        }
                    }
                }
                s.ws();
                if s.i != t.len() {
                    return Err(());
                }
                let mut h = Vec::with_capacity(5);
                packstream::encode_header(&mut h, n, 0x90, 0xD4);
                out.splice(at..at, h);
            }
            b'{' => {
                let m = members(t)?;
                let special = m.iter().any(|x| x.key == "_id" || x.key == "_path")
                    || (!m.is_empty() && m.iter().all(|x| FIELDS.contains(&x.key.as_ref())));
                if special {
                    let j = json::parse(t).map_err(|_| ())?;
                    self.write(out, &j);
                } else {
                    packstream::encode_header(out, m.len(), 0xA0, 0xD8);
                    for x in &m {
                        packstream::encode_str(out, &x.key);
                        self.stream(out, x.value, depth + 1)?;
                    }
                }
            }
            _ => return Err(()),
        }
        Ok(())
    }

    fn write_in(&self, out: &mut Vec<u8>, j: &Json, inside_graph: bool) {
        match j {
            Json::Null => out.push(0xC0),
            Json::Bool(b) => out.push(if *b { 0xC3 } else { 0xC2 }),
            Json::Number(n) => packstream::encode(out, &number(n)),
            Json::String(s) => packstream::encode_str(out, s),
            Json::Array(a) => {
                packstream::encode_header(out, a.len(), 0x90, 0xD4);
                for x in a {
                    self.write_in(out, x, inside_graph);
                }
            }
            Json::Object(o) => {
                if !inside_graph {
                    if let Some(v) = self.graph_value(j) {
                        return packstream::encode(out, &v);
                    }
                }
                if let Some(v) = self.temporal_or_point(o) {
                    return packstream::encode(out, &v);
                }
                packstream::encode_header(out, o.len(), 0xA0, 0xD8);
                for (k, x) in o {
                    packstream::encode_str(out, k);
                    self.write_in(out, x, inside_graph);
                }
            }
        }
    }

    /// `inside_graph` is set within a graph value's own properties, where a
    /// map is never taken for a node, a relationship or a path.
    fn value_in(&self, j: &Json, inside_graph: bool) -> Value {
        match j {
            Json::Null => Value::Null,
            Json::Bool(b) => Value::Bool(*b),
            Json::Number(n) => number(n),
            Json::String(s) => Value::String(s.clone()),
            Json::Array(a) => Value::List(a.iter().map(|x| self.value_in(x, inside_graph)).collect()),
            Json::Object(o) => {
                if !inside_graph {
                    if let Some(v) = self.graph_value(j) {
                        return v;
                    }
                }
                if let Some(v) = self.temporal_or_point(o) {
                    return v;
                }
                Value::Map(o.iter().map(|(k, x)| (k.clone(), self.value_in(x, inside_graph))).collect())
            }
        }
    }

    fn props(&self, j: &Json) -> Value {
        let Json::Object(o) = j else { return Value::Map(vec![]) };
        Value::Map(
            o.iter()
                .filter(|(k, _)| !is_engine_key(k))
                .map(|(k, x)| (k.clone(), self.value_in(x, true)))
                .collect(),
        )
    }

    fn labels(j: &Json) -> Value {
        match j.get("_labels") {
            Some(Json::Array(a)) => Value::List(
                a.iter().filter_map(|x| x.as_str().map(|s| Value::String(s.into()))).collect(),
            ),
            _ => Value::List(vec![]),
        }
    }

    fn node(&self, j: &Json) -> Option<(i64, Value)> {
        let id = j.get("_id")?.as_i64()?;
        j.get("_labels")?;
        let mut f = vec![Value::Int(id), Self::labels(j), self.props(j)];
        if self.v5 {
            f.push(Value::String(id.to_string()));
        }
        Some((id, Value::Struct(tag::NODE, f)))
    }

    fn rel_parts(j: &Json) -> Option<(i64, i64, i64, String)> {
        let id = j.get("_id")?.as_i64()?;
        let ty = j.get("_type")?.as_str().unwrap_or("").to_string();
        let s = j.get("_start")?.as_i64()?;
        let e = j.get("_end")?.as_i64()?;
        Some((id, s, e, ty))
    }

    fn relationship(&self, j: &Json) -> Option<Value> {
        let (id, s, e, ty) = Self::rel_parts(j)?;
        let mut f = vec![Value::Int(id), Value::Int(s), Value::Int(e), Value::String(ty), self.props(j)];
        if self.v5 {
            f.extend([Value::String(id.to_string()), Value::String(s.to_string()), Value::String(e.to_string())]);
        }
        Some(Value::Struct(tag::RELATIONSHIP, f))
    }

    fn graph_value(&self, j: &Json) -> Option<Value> {
        if let Some(p) = j.get("_path") {
            if let Some(v) = self.path(p) {
                return Some(v);
            }
        }
        j.get("_id")?.as_i64()?;
        if j.get("_labels").is_some() {
            return self.node(j).map(|(_, v)| v);
        }
        if j.get("_type").is_some() && j.get("_start").is_some() && j.get("_end").is_some() {
            return self.relationship(j);
        }
        None
    }

    fn path(&self, p: &Json) -> Option<Value> {
        let Json::Array(items) = p else { return None };
        if items.len() % 2 == 0 {
            return None;
        }
        let mut nodes: Vec<(i64, Value)> = Vec::new();
        let mut rels: Vec<(i64, Value)> = Vec::new();
        // Where each id sits in its list: a path of many distinct nodes is
        // then one lookup an item, not a pass over the list.
        let mut node_at: HashMap<i64, usize> = HashMap::new();
        let mut rel_at: HashMap<i64, usize> = HashMap::new();
        let mut indices = Vec::new();
        let mut prev_id = None;
        for (i, item) in items.iter().enumerate() {
            if i % 2 == 0 {
                let (id, v) = self.node(item)?;
                let at = *node_at.entry(id).or_insert_with(|| {
                    nodes.push((id, v));
                    nodes.len() - 1
                });
                if i > 0 {
                    indices.push(Value::Int(at as i64));
                }
                prev_id = Some(id);
            } else {
                let id = item.get("_id")?.as_i64()?;
                let ty = item.get("_type")?.as_str().unwrap_or("").to_string();
                let start = item.get("_start").and_then(Json::as_i64);
                let at = *rel_at.entry(id).or_insert_with(|| {
                    let mut f = vec![Value::Int(id), Value::String(ty), self.props(item)];
                    if self.v5 {
                        f.push(Value::String(id.to_string()));
                    }
                    rels.push((id, Value::Struct(tag::UNBOUND_RELATIONSHIP, f)));
                    rels.len() - 1
                });
                let one = at as i64 + 1;
                indices.push(Value::Int(if start == prev_id { one } else { -one }));
            }
        }
        Some(Value::Struct(
            tag::PATH,
            vec![
                Value::List(nodes.into_iter().map(|(_, v)| v).collect()),
                Value::List(rels.into_iter().map(|(_, v)| v).collect()),
                Value::List(indices),
            ],
        ))
    }

    fn temporal_or_point(&self, o: &[(String, Json)]) -> Option<Value> {
        let t = TemporalMap::read(o)?;
        let has = |k: &str| t.has(k);
        let date = ["year", "month", "day"];
        let clock = ["hour", "minute", "second"];
        let only = |want: &[&str], optional: &[&str]| {
            want.iter().all(|k| has(k))
                && t.keys.iter().all(|k| want.contains(&k.as_str()) || optional.contains(&k.as_str()))
        };
        let nanos = t.int("nanosecond").unwrap_or(0);
        let date_ok = || {
            within(t.int("year").unwrap_or(0), MAX_TEMPORAL_YEAR)
                && (1..=12).contains(&t.int("month").unwrap_or(0))
                && (1..=31).contains(&t.int("day").unwrap_or(0))
        };
        let clock_ok = || {
            (0..=23).contains(&t.int("hour").unwrap_or(-1))
                && (0..=59).contains(&t.int("minute").unwrap_or(-1))
                && (0..=59).contains(&t.int("second").unwrap_or(-1))
                && (0..NANOS_PER_SECOND).contains(&nanos)
        };
        let clock_s = || t.int("hour").unwrap() * 3600 + t.int("minute").unwrap() * 60 + t.int("second").unwrap();
        let local_s = || {
            days_from_civil(t.int("year").unwrap(), t.int("month").unwrap(), t.int("day").unwrap())
                * SECONDS_PER_DAY
                + clock_s()
        };
        let all_ints = |ks: &[&str]| ks.iter().all(|k| t.int(k).is_some());

        if only(&date, &[]) && all_ints(&date) && date_ok() {
            let d = days_from_civil(t.int("year")?, t.int("month")?, t.int("day")?);
            return Some(Value::Struct(tag::DATE, vec![Value::Int(d)]));
        }
        if only(&clock, &["nanosecond"]) && all_ints(&clock) && clock_ok() {
            return Some(Value::Struct(tag::LOCAL_TIME, vec![Value::Int(clock_s() * NANOS_PER_SECOND + nanos)]));
        }
        let mut clock_tz: Vec<&str> = clock.to_vec();
        clock_tz.push("timezone");
        if only(&clock_tz, &["nanosecond"]) && all_ints(&clock) && clock_ok() {
            let off = zone_offset_seconds(t.zone.as_deref()?)?;
            return Some(Value::Struct(
                tag::TIME,
                vec![Value::Int(clock_s() * NANOS_PER_SECOND + nanos), Value::Int(off)],
            ));
        }
        let dc: Vec<&str> = date.iter().chain(clock.iter()).copied().collect();
        if only(&dc, &["nanosecond"]) && all_ints(&dc) && date_ok() && clock_ok() {
            return Some(Value::Struct(tag::LOCAL_DATETIME, vec![Value::Int(local_s()), Value::Int(nanos)]));
        }
        let mut dct = dc.clone();
        dct.push("timezone");
        if only(&dct, &["nanosecond"]) && all_ints(&dc) && date_ok() && clock_ok() {
            let off = zone_offset_seconds(t.zone.as_deref()?)?;
            let (tg, secs) = if self.v5 { (tag::DATETIME, local_s() - off) } else { (tag::DATETIME_LEGACY, local_s()) };
            return Some(Value::Struct(tg, vec![Value::Int(secs), Value::Int(nanos), Value::Int(off)]));
        }
        let dur = ["years", "months", "days", "hours", "minutes", "seconds"];
        if only(&dur, &["nanosecondsOfSecond"]) && all_ints(&dur) {
            if !dur.iter().all(|k| within(t.int(k).unwrap(), MAX_DURATION_PART)) {
                return None;
            }
            let i = |k: &str| t.int(k).unwrap();
            return Some(Value::Struct(
                tag::DURATION,
                vec![
                    Value::Int(i("years") * 12 + i("months")),
                    Value::Int(i("days")),
                    Value::Int(i("hours") * 3600 + i("minutes") * 60 + i("seconds")),
                    Value::Int(t.int("nanosecondsOfSecond").unwrap_or(0)),
                ],
            ));
        }
        for (keys, geo, tg) in [
            (&["srid", "x", "y"][..], false, tag::POINT2D),
            (&["srid", "latitude", "longitude"][..], true, tag::POINT2D),
            (&["srid", "x", "y", "z"][..], false, tag::POINT3D),
            (&["srid", "latitude", "longitude", "height"][..], true, tag::POINT3D),
        ] {
            if only(keys, &[]) {
                let srid = t.int("srid")?;
                let mut f = vec![Value::Int(srid)];
                let coords: &[&str] = if geo { &["longitude", "latitude", "height"] } else { &["x", "y", "z"] };
                for c in &coords[..keys.len() - 1] {
                    f.push(Value::Float(t.float(c)?));
                }
                return Some(Value::Struct(tg, f));
            }
        }
        None
    }
}

/// A map that may be a temporal or spatial value: every key is one of
/// FIELDS and appears once, the timezone is a string shorter than 64 bytes,
/// the coordinates are finite numbers, and every other field is an integer
/// that fits in 64 bits.
struct TemporalMap {
    keys: Vec<String>,
    nums: Vec<(String, String)>,
    zone: Option<String>,
}

const FIELDS: &[&str] = &[
    "year", "month", "day", "hour", "minute", "second", "nanosecond", "timezone", "years", "months",
    "days", "hours", "minutes", "seconds", "nanosecondsOfSecond", "srid", "x", "y", "z", "latitude",
    "longitude", "height",
];
const COORDS: &[&str] = &["x", "y", "z", "latitude", "longitude", "height"];

impl TemporalMap {
    fn read(o: &[(String, Json)]) -> Option<TemporalMap> {
        if o.is_empty() {
            return None;
        }
        let mut t = TemporalMap { keys: vec![], nums: vec![], zone: None };
        for (k, v) in o {
            if !FIELDS.contains(&k.as_str()) || t.keys.contains(k) {
                return None;
            }
            if k == "timezone" {
                let z = v.as_str()?;
                if z.len() >= 64 {
                    return None;
                }
                t.zone = Some(z.to_string());
            } else {
                let Json::Number(n) = v else { return None };
                if !json::is_integer(n) && !COORDS.contains(&k.as_str()) {
                    return None;
                }
                n.parse::<f64>().ok().filter(|f| f.is_finite())?;
                if json::is_integer(n) && n.parse::<i64>().is_err() {
                    return None;
                }
                t.nums.push((k.clone(), n.clone()));
            }
            t.keys.push(k.clone());
        }
        Some(t)
    }

    fn has(&self, k: &str) -> bool {
        self.keys.iter().any(|x| x == k)
    }

    fn int(&self, k: &str) -> Option<i64> {
        self.nums.iter().find(|(x, _)| x == k).and_then(|(_, n)| if json::is_integer(n) { n.parse().ok() } else { None })
    }

    fn float(&self, k: &str) -> Option<f64> {
        self.nums.iter().find(|(x, _)| x == k).and_then(|(_, n)| n.parse().ok())
    }
}

// ---- parameters: Bolt -> engine JSON ----

pub const REFUSED_BYTES: &str = "a bytes parameter cannot be stored";
pub const REFUSED_ZONED: &str =
    "a datetime parameter in a named time zone is not supported: send it with its offset";
pub const REFUSED_STRUCT: &str = "a parameter is a structure the database cannot store, or is malformed";
pub const REFUSED_DEPTH: &str = "a parameter is nested too deeply";
/// Parameters reach the engine as JSON text, which has no NaN or infinity;
/// a query computes one instead (0.0 / 0.0, 1.0 / 0).
pub const REFUSED_FLOAT: &str =
    "a float parameter is NaN or infinite, which a parameter cannot carry: compute it in the query (0.0 / 0.0, 1.0 / 0)";
pub const REFUSED_LATITUDE: &str = "the latitude of a point must be from -90 to 90";
pub const REFUSED_NOT_MAP: &str = "the parameters are not a map";

/// Converts a client's parameter map to the engine's JSON text, or returns
/// the reason it is refused.
pub fn params_to_json(v: &Value) -> Result<String, &'static str> {
    if !matches!(v, Value::Map(_)) {
        return Err(REFUSED_NOT_MAP);
    }
    let mut out = String::new();
    param(&mut out, v, 0)?;
    Ok(out)
}

/// Returns the parameters in the packed form (PackStream, as
/// pdb_cypher_bolt_packed reads it) when every value is a null, boolean,
/// integer, string, list or map and no string or key holds a NUL.  Returns
/// None otherwise, and the parameters go as JSON text, so every refusal and
/// conversion of the other kinds of value stays in params_to_json.
pub fn params_packed(v: &Value) -> Option<Vec<u8>> {
    fn plain(v: &Value, depth: usize) -> bool {
        if depth > crate::packstream::MAX_DEPTH {
            return false;
        }
        match v {
            Value::Null | Value::Bool(_) | Value::Int(_) => true,
            Value::String(s) => !s.contains('\0'),
            Value::List(l) => l.iter().all(|x| plain(x, depth + 1)),
            Value::Map(m) => m.iter().all(|(k, x)| !k.contains('\0') && plain(x, depth + 1)),
            Value::Float(_) | Value::Bytes(_) | Value::Struct(..) => false,
        }
    }
    if !matches!(v, Value::Map(_)) || !plain(v, 0) {
        return None;
    }
    let mut out = Vec::new();
    crate::packstream::encode(&mut out, v);
    Some(out)
}

fn param(out: &mut String, v: &Value, depth: usize) -> Result<(), &'static str> {
    if depth > crate::packstream::MAX_DEPTH {
        return Err(REFUSED_DEPTH);
    }
    match v {
        Value::Null => out.push_str("null"),
        Value::Bool(b) => out.push_str(if *b { "true" } else { "false" }),
        Value::Int(i) => out.push_str(&i.to_string()),
        Value::Float(f) => out.push_str(&json::float_text(*f).ok_or(REFUSED_FLOAT)?),
        Value::Bytes(_) => return Err(REFUSED_BYTES),
        Value::String(s) => json::write_string(out, s),
        Value::List(l) => {
            out.push('[');
            for (i, x) in l.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                param(out, x, depth + 1)?;
            }
            out.push(']');
        }
        Value::Map(m) => {
            out.push('{');
            for (i, (k, x)) in m.iter().enumerate() {
                if i > 0 {
                    out.push(',');
                }
                json::write_string(out, k);
                out.push(':');
                param(out, x, depth + 1)?;
            }
            out.push('}');
        }
        Value::Struct(t, f) => struct_param(out, *t, f)?,
    }
    Ok(())
}

fn ints<const N: usize>(f: &[Value]) -> Option<[i64; N]> {
    if f.len() != N {
        return None;
    }
    let mut o = [0; N];
    for (i, x) in f.iter().enumerate() {
        o[i] = x.as_int()?;
    }
    Some(o)
}

fn moment(local_seconds: i64, nanos: i64, zone: Option<&str>, with_date: bool) -> String {
    let days = local_seconds.div_euclid(SECONDS_PER_DAY);
    let rest = local_seconds - days * SECONDS_PER_DAY;
    let mut s = String::from("{");
    if with_date {
        let (y, m, d) = civil_from_days(days);
        s += &format!("\"year\":{y},\"month\":{m},\"day\":{d},");
    }
    s += &format!("\"hour\":{},\"minute\":{},\"second\":{}", rest / 3600, rest / 60 % 60, rest % 60);
    if nanos != 0 {
        s += &format!(",\"nanosecond\":{nanos}");
    }
    if let Some(z) = zone {
        s += &format!(",\"timezone\":\"{z}\"");
    }
    s.push('}');
    s
}

/// A longitude in degrees as the same meridian's from -180 to 180, as the
/// engine's point() stores it.  The ends stay as they are sent.
fn wrap_longitude(lon: f64) -> f64 {
    if lon.abs() <= 180.0 {
        return lon;
    }
    let lon = lon % 360.0;
    if lon > 180.0 {
        lon - 360.0
    } else if lon < -180.0 {
        lon + 360.0
    } else {
        lon
    }
}

fn struct_param(out: &mut String, t: u8, f: &[Value]) -> Result<(), &'static str> {
    let bad = Err(REFUSED_STRUCT);
    match t {
        tag::DATE => {
            let Some([d]) = ints::<1>(f) else { return bad };
            if !within(d, MAX_TEMPORAL_DAYS) {
                return bad;
            }
            let (y, m, dd) = civil_from_days(d);
            out.push_str(&format!("{{\"year\":{y},\"month\":{m},\"day\":{dd}}}"));
        }
        tag::LOCAL_TIME => {
            let Some([n]) = ints::<1>(f) else { return bad };
            if !(0..SECONDS_PER_DAY * NANOS_PER_SECOND).contains(&n) {
                return bad;
            }
            out.push_str(&moment(n / NANOS_PER_SECOND, n % NANOS_PER_SECOND, None, false));
        }
        tag::TIME => {
            let Some([n, off]) = ints::<2>(f) else { return bad };
            if !(0..SECONDS_PER_DAY * NANOS_PER_SECOND).contains(&n) || !within(off, MAX_OFFSET_SECONDS) {
                return bad;
            }
            out.push_str(&moment(n / NANOS_PER_SECOND, n % NANOS_PER_SECOND, Some(&offset_text(off)), false));
        }
        tag::LOCAL_DATETIME => {
            let Some([s, n]) = ints::<2>(f) else { return bad };
            if !within(s, MAX_TEMPORAL_SECONDS) || !(0..NANOS_PER_SECOND).contains(&n) {
                return bad;
            }
            out.push_str(&moment(s, n, None, true));
        }
        tag::DATETIME | tag::DATETIME_LEGACY => {
            let Some([s, n, off]) = ints::<3>(f) else { return bad };
            if !within(s, MAX_TEMPORAL_SECONDS) || !(0..NANOS_PER_SECOND).contains(&n) || !within(off, MAX_OFFSET_SECONDS) {
                return bad;
            }
            let zone = if off == 0 { "Z".to_string() } else { offset_text(off) };
            let local = if t == tag::DATETIME { s + off } else { s };
            out.push_str(&moment(local, n, Some(&zone), true));
        }
        tag::DATETIME_ZONED | tag::DATETIME_ZONED_LEGACY => return Err(REFUSED_ZONED),
        tag::DURATION => {
            let Some([mo, d, s, n]) = ints::<4>(f) else { return bad };
            if !within(mo, MAX_DURATION_PART) || !within(d, MAX_DURATION_PART)
                || !within(s, MAX_DURATION_PART * 3600) || !within(n, NANOS_PER_SECOND - 1)
            {
                return bad;
            }
            out.push_str(&format!(
                "{{\"years\":{},\"months\":{},\"days\":{d},\"hours\":{},\"minutes\":{},\"seconds\":{}",
                mo / 12, mo % 12, s / 3600, s / 60 % 60, s % 60
            ));
            if n != 0 {
                out.push_str(&format!(",\"nanosecondsOfSecond\":{n}"));
            }
            out.push('}');
        }
        tag::POINT2D | tag::POINT3D => {
            let coords = if t == tag::POINT3D { 3 } else { 2 };
            if f.len() != coords + 1 {
                return bad;
            }
            let Some(srid) = f[0].as_int() else { return bad };
            let mut g = [0.0f64; 3];
            for i in 0..coords {
                let Value::Float(x) = f[i + 1] else { return bad };
                g[i] = x;
            }
            let geo = srid == if coords == 3 { 4979 } else { 4326 };
            if !geo && srid != if coords == 3 { 9157 } else { 7203 } {
                return bad;
            }
            // The point that point() makes from the same coordinates, so that
            // the two are equal.
            if geo {
                if g[1].abs() > 90.0 {
                    return Err(REFUSED_LATITUDE);
                }
                g[0] = wrap_longitude(g[0]);
            }
            let names: [&str; 3] = if geo { ["longitude", "latitude", "height"] } else { ["x", "y", "z"] };
            out.push_str(&format!("{{\"srid\":{srid}"));
            for i in 0..coords {
                out.push_str(&format!(",\"{}\":{}", names[i], json::float_text(g[i]).ok_or(REFUSED_FLOAT)?));
            }
            out.push('}');
        }
        _ => return bad,
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// The packed-parameter cases the backend's regress test runs
    /// (test/sql/plexaridb_packed_params.sql), one per line: the bytes, and
    /// whether the backend takes them.
    fn packed_cases() -> Vec<(Vec<u8>, bool)> {
        let text = include_str!("../../test/sql/plexaridb_packed_params.sql");
        let mut out = Vec::new();
        for line in text.lines() {
            let Some(rest) = line.strip_prefix("SELECT pk('") else { continue };
            let Some((hex, tail)) = rest.split_once('\'') else { continue };
            let taken = if tail.starts_with(", NULL);") {
                false
            } else if tail.starts_with(", '") {
                true
            } else {
                continue; // a case built in SQL rather than given as bytes
            };
            let bytes = (0..hex.len())
                .step_by(2)
                .map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap())
                .collect();
            out.push((bytes, taken));
        }
        out
    }

    #[test]
    fn the_packed_cases_agree_with_the_backend() {
        let cases = packed_cases();
        assert!(cases.len() > 50, "the case lines were not found");
        for (bytes, taken) in cases {
            let decoded = crate::packstream::Decoder::new(&bytes).value();
            if taken {
                // What the backend takes, the server decodes and would send
                // packed, in a form the cases also hold (its own encoding).
                let v = decoded.unwrap_or_else(|e| panic!("{bytes:02x?}: {e}"));
                let packed = params_packed(&v).unwrap_or_else(|| panic!("{bytes:02x?} not packable"));
                assert_eq!(crate::packstream::Decoder::new(&packed).value().unwrap(), v);
            } else if let Ok(v) = decoded {
                // What the backend refuses, the server never sends as these
                // bytes: it refuses them, keeps them on the JSON path, or
                // writes them some other way.
                if let Some(packed) = params_packed(&v) {
                    assert_ne!(packed, bytes, "the server would send bytes the backend refuses");
                }
            }
        }
    }

    #[test]
    fn packable_values() {
        let m = |v: Value| Value::Map(vec![("p".into(), v)]);
        for v in [Value::Null, Value::Bool(true), Value::Int(i64::MIN), Value::str("é"),
                  Value::List(vec![Value::Int(1), Value::Map(vec![])])] {
            assert!(params_packed(&m(v.clone())).is_some(), "{v:?}");
        }
        for v in [Value::Float(1.5), Value::Bytes(vec![1]), Value::Struct(0x44, vec![Value::Int(1)]),
                  Value::str("a\0b"), Value::List(vec![Value::Float(0.0)])] {
            assert!(params_packed(&m(v.clone())).is_none(), "{v:?}");
        }
        assert!(params_packed(&Value::Map(vec![("a\0".into(), Value::Int(1))])).is_none());
        assert!(params_packed(&Value::List(vec![])).is_none());
    }

    fn enc(text: &str, v5: bool) -> Value {
        Encoder { v5 }.value(&json::parse(text).unwrap())
    }

    #[test]
    fn calendar_round_trips() {
        for d in [-719_468i64, -1, 0, 1, 19_000, 2_932_896, MAX_TEMPORAL_DAYS / 2] {
            let (y, m, dd) = civil_from_days(d);
            assert_eq!(days_from_civil(y, m, dd), d);
        }
        assert_eq!(days_from_civil(1970, 1, 1), 0);
        assert_eq!(days_from_civil(2000, 3, 1), 11_017);
    }

    #[test]
    fn zones_parse_as_the_c_server_does() {
        assert_eq!(zone_offset_seconds("Z"), Some(0));
        assert_eq!(zone_offset_seconds("+01"), Some(3600));
        assert_eq!(zone_offset_seconds("-0530"), Some(-19_800));
        assert_eq!(zone_offset_seconds("+01:30:15"), Some(5415));
        assert_eq!(zone_offset_seconds("+18:00"), Some(64_800));
        assert_eq!(zone_offset_seconds("+18:01"), None);
        assert_eq!(zone_offset_seconds("Europe/Paris"), None);
        // Text of an offset's length in bytes with a character of several
        // bytes at each place a slice cuts.
        for z in ["+1é1", "+é1", "+é", "+1é:00", "+01:é0:00", "+01é00", "é", "+", "-", ""] {
            assert_eq!(zone_offset_seconds(z), None, "{z}");
        }
        assert_eq!(zone_offset_seconds("+1:00"), None);
        assert_eq!(offset_text(-19_800), "-05:30");
        assert_eq!(offset_text(5415), "+01:30:15");
    }

    #[test]
    fn graph_values_carry_element_ids_on_bolt_5() {
        let n = r#"{"_id": 7, "_labels": ["P"], "name": "a", "_rev": 3}"#;
        assert_eq!(enc(n, false), Value::Struct(tag::NODE, vec![
            Value::Int(7), Value::List(vec![Value::str("P")]),
            Value::Map(vec![("name".into(), Value::str("a"))])]));
        let Value::Struct(_, f) = enc(n, true) else { panic!() };
        assert_eq!(f.len(), 4);
        assert_eq!(f[3], Value::str("7"));
        let r = r#"{"_id": 9, "_type": "K", "_start": 7, "_end": 8}"#;
        let Value::Struct(t, f) = enc(r, true) else { panic!() };
        assert_eq!((t, f.len()), (tag::RELATIONSHIP, 8));
        assert_eq!(f[6..], [Value::str("7"), Value::str("8")]);
    }

    #[test]
    fn a_property_map_is_never_taken_for_a_node() {
        let n = r#"{"_id": 1, "_labels": [], "inner": {"_id": 2, "_labels": []}}"#;
        let Value::Struct(_, f) = enc(n, false) else { panic!() };
        assert!(matches!(f[2].get("inner"), Some(Value::Map(_))));
    }

    #[test]
    fn a_path_indexes_its_steps_and_directions() {
        let p = r#"{"_path": [
            {"_id": 1, "_labels": ["A"]},
            {"_id": 10, "_type": "K", "_start": 1, "_end": 2},
            {"_id": 2, "_labels": ["A"]},
            {"_id": 11, "_type": "K", "_start": 1, "_end": 2},
            {"_id": 1, "_labels": ["A"]}]}"#;
        let Value::Struct(t, f) = enc(p, false) else { panic!() };
        assert_eq!(t, tag::PATH);
        let Value::List(nodes) = &f[0] else { panic!() };
        assert_eq!(nodes.len(), 2);
        assert_eq!(f[2], Value::List(vec![Value::Int(1), Value::Int(1), Value::Int(-2), Value::Int(0)]));
        assert!(matches!(enc(r#"{"_path": [1, 2]}"#, false), Value::Map(_)));
    }

    #[test]
    fn temporal_and_spatial_maps_become_structures() {
        assert_eq!(enc(r#"{"year": 2000, "month": 3, "day": 1}"#, true), Value::Struct(tag::DATE, vec![Value::Int(11_017)]));
        assert_eq!(enc(r#"{"hour": 1, "minute": 0, "second": 2, "nanosecond": 5}"#, true),
                   Value::Struct(tag::LOCAL_TIME, vec![Value::Int(3_602_000_000_005)]));
        let dt = r#"{"year": 1970, "month": 1, "day": 1, "hour": 1, "minute": 0, "second": 0, "timezone": "+01:00"}"#;
        assert_eq!(enc(dt, true), Value::Struct(tag::DATETIME, vec![Value::Int(0), Value::Int(0), Value::Int(3600)]));
        assert_eq!(enc(dt, false), Value::Struct(tag::DATETIME_LEGACY, vec![Value::Int(3600), Value::Int(0), Value::Int(3600)]));
        let named = r#"{"year": 1970, "month": 1, "day": 1, "hour": 1, "minute": 0, "second": 0, "timezone": "Europe/Paris"}"#;
        assert!(matches!(enc(named, true), Value::Map(_)));
        assert_eq!(enc(r#"{"years": 1, "months": 2, "days": 3, "hours": 0, "minutes": 1, "seconds": 2}"#, true),
                   Value::Struct(tag::DURATION, vec![Value::Int(14), Value::Int(3), Value::Int(62), Value::Int(0)]));
        assert_eq!(enc(r#"{"srid": 4326, "latitude": 2.5, "longitude": 1}"#, true),
                   Value::Struct(tag::POINT2D, vec![Value::Int(4326), Value::Float(1.0), Value::Float(2.5)]));
        assert!(matches!(enc(r#"{"year": 2000, "month": 13, "day": 1}"#, true), Value::Map(_)));
        assert!(matches!(enc(r#"{"year": 2000.5, "month": 1, "day": 1}"#, true), Value::Map(_)));
        assert!(matches!(enc(r#"{"year": 2000, "month": 1, "day": 1, "extra": 1}"#, true), Value::Map(_)));
    }

    #[test]
    fn writing_matches_encoding_the_value() {
        let samples = [
            r#"null"#, r#"true"#, r#"-17"#, r#"123456789012"#, r#"1.5"#, r#""caf\u00e9""#,
            r#"[1, "a", null, [2.5, {"k": false}]]"#,
            r#"{"": ["a", "b"], "a": 1, "b": {"x": [1, 2]}}"#,
            r#"{"_id": 7, "_labels": ["P"], "name": "n", "_eid": 1}"#,
            r#"{"_id": 9, "_type": "R", "_start": 7, "_end": 8, "w": 1.0}"#,
            r#"{"_path": [{"_id": 1, "_labels": []}, {"_id": 5, "_type": "R", "_start": 1, "_end": 2}, {"_id": 2, "_labels": []}]}"#,
            r#"{"year": 2024, "month": 2, "day": 29}"#,
            r#"{"m": {"_id": 3, "_labels": ["Q"]}, "list": [{"_id": 4, "_labels": []}]}"#,
            &format!("[{}]", (0..300).map(|i| i.to_string()).collect::<Vec<_>>().join(",")),
            r#" { "a" : [ ] , "b\"q" : { } , "c" : "x\ny" , "d": 1e3, "e": -0.25 } "#,
            r#"{"_id": "not a number", "k": 1}"#,
            r#"{"year": 2024, "zz": 1}"#,
            r#"{"x": 1.5, "y": 2}"#,
            r#"[[[[]]], {"n": {"_id": 1, "_labels": ["A"]}}]"#,
            r#""""#,
        ];
        for v5 in [false, true] {
            let e = Encoder { v5 };
            for s in samples {
                let j = json::parse(s).unwrap();
                let mut a = Vec::new();
                packstream::encode(&mut a, &e.value(&j));
                let mut b = Vec::new();
                e.write(&mut b, &j);
                assert_eq!(a, b, "{s} (v5 {v5})");
                let mut c = Vec::new();
                e.write_text(&mut c, s).unwrap();
                assert_eq!(a, c, "streamed: {s} (v5 {v5})");
            }
        }
    }

    #[test]
    fn numbers_and_strings_come_through_decoded() {
        assert_eq!(enc("99999999999999999999", true), Value::Float(1e20));
        assert_eq!(enc(&format!("1{}", "0".repeat(100)), true), Value::Float(1e100));
        assert_eq!(enc("-1.5e2", true), Value::Float(-150.0));
        assert_eq!(enc(r#""caf\u00e9""#, true), Value::str("café"));
    }

    #[test]
    fn parameters_become_the_engines_json() {
        let m = |f: Vec<(String, Value)>| Value::Map(f);
        assert_eq!(params_to_json(&m(vec![("a".into(), Value::Float(1.0)), ("s".into(), Value::str("x\"y"))])).unwrap(),
                   r#"{"a":1.0,"s":"x\"y"}"#);
        assert_eq!(params_to_json(&m(vec![("d".into(), Value::Struct(tag::DATETIME, vec![Value::Int(0), Value::Int(0), Value::Int(3600)]))])).unwrap(),
                   r#"{"d":{"year":1970,"month":1,"day":1,"hour":1,"minute":0,"second":0,"timezone":"+01:00"}}"#);
        assert_eq!(params_to_json(&m(vec![("b".into(), Value::Bytes(vec![1]))])), Err(REFUSED_BYTES));
        assert_eq!(params_to_json(&m(vec![("z".into(), Value::Struct(tag::DATETIME_ZONED, vec![]))])), Err(REFUSED_ZONED));
        assert_eq!(params_to_json(&m(vec![("n".into(), Value::Struct(tag::NODE, vec![]))])), Err(REFUSED_STRUCT));
        assert_eq!(params_to_json(&m(vec![("f".into(), Value::Float(f64::NAN))])), Err(REFUSED_FLOAT));
        assert_eq!(params_to_json(&Value::List(vec![])), Err(REFUSED_NOT_MAP));
        assert_eq!(params_to_json(&m(vec![("p".into(), Value::Struct(tag::POINT2D, vec![Value::Int(1), Value::Float(0.0), Value::Float(0.0)]))])), Err(REFUSED_STRUCT));
    }

    #[test]
    fn a_point_parameter_is_on_the_globe() {
        let point = |t, srid, c: &[f64]| {
            let mut f = vec![Value::Int(srid)];
            f.extend(c.iter().map(|x| Value::Float(*x)));
            params_to_json(&Value::Map(vec![("p".into(), Value::Struct(t, f))]))
        };
        for (sent, stored) in [(200.0, "-160.0"), (-200.0, "160.0"), (180.0, "180.0"), (-180.0, "-180.0"),
                               (181.0, "-179.0"), (540.0, "180.0"), (-540.0, "-180.0"), (720.5, "0.5"), (18.25, "18.25")] {
            assert_eq!(point(tag::POINT2D, 4326, &[sent, 5.0]).unwrap(),
                       format!(r#"{{"p":{{"srid":4326,"longitude":{stored},"latitude":5.0}}}}"#));
        }
        assert_eq!(point(tag::POINT3D, 4979, &[200.0, -90.0, 500.0]).unwrap(),
                   r#"{"p":{"srid":4979,"longitude":-160.0,"latitude":-90.0,"height":500.0}}"#);
        for lat in [90.1, 95.0, -91.0] {
            assert_eq!(point(tag::POINT2D, 4326, &[0.0, lat]), Err(REFUSED_LATITUDE));
            assert_eq!(point(tag::POINT3D, 4979, &[0.0, lat, 1.0]), Err(REFUSED_LATITUDE));
        }
        for c in [[f64::NAN, 1.0], [f64::INFINITY, 1.0], [1.0, f64::NAN]] {
            assert_eq!(point(tag::POINT2D, 4326, &c), Err(REFUSED_FLOAT));
        }
        assert!(wrap_longitude(1e300).abs() <= 180.0);
        // A Cartesian point has no globe.
        assert_eq!(point(tag::POINT2D, 7203, &[200.0, 95.0]).unwrap(), r#"{"p":{"srid":7203,"x":200.0,"y":95.0}}"#);
    }

    #[test]
    fn the_in_place_writer_agrees_with_the_tree_on_generated_rows() {
        // Where both read a text, they write the same bytes.  Where the full
        // parser refuses a text, the in-place writer may refuse it too or
        // write a value of its own; only the first case is compared.
        let seeds = [
            r#"{"": ["a", "b"], "a": [1, "x", {"k": [true, null]}], "b": -2.5}"#,
            r#"{"n": {"_id": 3, "_labels": ["P"], "name": "z"}, "d": {"year": 2020, "month": 2, "day": 3}}"#,
            r#"[{"_path": [{"_id": 1, "_labels": []}, {"_id": 9, "_type": "R", "_start": 1, "_end": 2}, {"_id": 2, "_labels": []}]}]"#,
            r#"{"s": "esc\"aped é", "e": {}, "l": []}"#,
        ];
        let mut r = crate::testrng::Rng::new(0x7E57);
        for v5 in [false, true] {
            let e = Encoder { v5 };
            for _ in 0..20_000 {
                let k = r.below(seeds.len());
                let b = r.mutate(seeds[k].as_bytes());
                let Ok(t) = std::str::from_utf8(&b) else { continue };
                let mut streamed = Vec::new();
                let s = e.write_text(&mut streamed, t);
                if let Ok(j) = json::parse(t) {
                    let mut tree = Vec::new();
                    e.write(&mut tree, &j);
                    if s.is_ok() {
                        assert_eq!(streamed, tree, "{t}");
                    }
                }
            }
        }
    }
}

