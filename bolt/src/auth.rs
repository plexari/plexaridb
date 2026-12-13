// Copyright (c) The PlexariDB Authors
//
// This file is part of PlexariDB and is licensed under
// the Apache License 2.0. See LICENSE and NOTICE in the repository root.
//
// SPDX-License-Identifier: Apache-2.0

//! Credentials: which PostgreSQL role a client's login proves.
//!
//! - basic: the credentials are an API key, compared in constant time with
//!   every configured key (no early exit); the key proves its role.  The
//!   principal is not read.
//! - bearer: an HS256 JWT.  jsonwebtoken checks only the signature; the
//!   header and claims are read here, held to these rules (exp
//!   required with no leeway, nbf with 60 s, iss and aud exact, the role claim
//!   a valid role, no duplicate or escaped claim names, size and depth caps).

use std::hint::black_box;

use crate::config::Config;
use crate::json::{self, Json};
use crate::packstream::Value;

pub const NBF_SKEW: i64 = 60;
const MAX_PAYLOAD: usize = 4095;
const MAX_CLAIMS: usize = 64;
const MAX_CLAIM_DEPTH: usize = 32;

#[derive(Debug, PartialEq)]
pub enum Refusal {
    /// The credential matches nothing this server holds; the client hears
    /// "invalid credentials".
    Invalid,
    /// A token outside its validity window: past its expiry, or not yet
    /// valid.  Only the log tells it apart: the client hears "invalid", as
    /// for any refusal before a login.
    Expired,
    /// The client chose the `none` scheme on a server that requires
    /// authentication.
    NoneScheme,
    UnknownScheme,
}

pub struct Auth {
    keys: Vec<(Vec<u8>, String)>,
    jwt: Option<Jwt>,
}

struct Jwt {
    key: jsonwebtoken::DecodingKey,
    issuer: Option<String>,
    audience: String,
    nbf: bool,
}

/// Reads the `ROLE KEY` lines of an --api-key-map file.  Blank lines and
/// lines starting with `#` are skipped; any other malformed line is refused.
pub fn read_key_map(text: &str) -> Result<Vec<(String, String)>, String> {
    let mut out = Vec::new();
    for (n, line) in text.lines().enumerate() {
        if line.len() > 1023 {
            return Err(format!("auth: --api-key-map line {} is longer than 1023 bytes", n + 1));
        }
        let fields: Vec<&str> = line.split_whitespace().collect();
        if fields.is_empty() || fields[0].starts_with('#') {
            continue;
        }
        if fields.len() != 2 {
            return Err(format!("auth: --api-key-map line {} is not ROLE KEY", n + 1));
        }
        if !crate::pool::role_name_valid(fields[0]) {
            return Err(format!("auth: --api-key-map line {} names no valid role", n + 1));
        }
        out.push((fields[0].to_string(), fields[1].to_string()));
    }
    Ok(out)
}

/// Returns whether `a` and `b` are equal, in time that depends on neither's
/// content.
fn same(a: &[u8], b: &[u8]) -> bool {
    let mut diff = (a.len() ^ b.len()) as u8 | ((a.len() ^ b.len()) >> 8) as u8;
    for i in 0..a.len().max(b.len()) {
        let x = a.get(i).copied().unwrap_or(0);
        let y = b.get(i).copied().unwrap_or(1);
        diff |= black_box(x ^ y);
    }
    black_box(diff) == 0
}

/// Decodes base64url without padding.  Any other character, padding
/// included, is refused.
fn b64url(s: &str) -> Option<Vec<u8>> {
    let val = |c: u8| -> Option<u32> {
        Some(match c {
            b'A'..=b'Z' => c - b'A',
            b'a'..=b'z' => c - b'a' + 26,
            b'0'..=b'9' => c - b'0' + 52,
            b'-' => 62,
            b'_' => 63,
            _ => return None,
        } as u32)
    };
    let b = s.as_bytes();
    if b.len() % 4 == 1 {
        return None;
    }
    let mut out = Vec::with_capacity(b.len() * 3 / 4);
    for chunk in b.chunks(4) {
        let mut acc = 0u32;
        for (i, &c) in chunk.iter().enumerate() {
            acc |= val(c)? << (18 - 6 * i);
        }
        out.push((acc >> 16) as u8);
        if chunk.len() > 2 {
            out.push((acc >> 8) as u8);
        }
        if chunk.len() > 3 {
            out.push(acc as u8);
        }
    }
    Some(out)
}

fn int_claim(j: &Json) -> Option<i64> {
    match j {
        Json::Number(n) if n.bytes().enumerate().all(|(i, b)| b.is_ascii_digit() || (i == 0 && b == b'-')) && n != "-" => n.parse().ok(),
        _ => None,
    }
}

impl Auth {
    pub fn from_config(c: &Config) -> Result<Auth, String> {
        let mut keys: Vec<(Vec<u8>, String)> = Vec::new();
        if let (Some(k), Some(r)) = (&c.api_key, &c.api_key_role) {
            if !crate::pool::role_name_valid(r) {
                return Err("--api-key-role names no valid role".into());
            }
            keys.push((k.as_bytes().to_vec(), r.clone()));
        }
        if let Some(path) = &c.api_key_map {
            let text = std::fs::read_to_string(path).map_err(|e| format!("auth: cannot read --api-key-map {path}: {e}"))?;
            for (role, key) in read_key_map(&text)? {
                keys.push((key.into_bytes(), role));
            }
        }
        for i in 0..keys.len() {
            if keys[..i].iter().any(|(k, _)| *k == keys[i].0) {
                return Err("auth: the same API key is configured twice: each key must prove one role".into());
            }
        }
        let jwt = match &c.jwt_secret {
            None => None,
            Some(s) => {
                if s.len() < 32 {
                    crate::warn!("auth: the JWT secret is shorter than 32 bytes; a longer one resists guessing");
                }
                Some(Jwt {
                    key: jsonwebtoken::DecodingKey::from_secret(s.as_bytes()),
                    issuer: c.jwt_issuer.clone(),
                    audience: c.jwt_audience.clone().ok_or("--jwt-secret needs --jwt-audience")?,
                    nbf: c.jwt_nbf_check,
                })
            }
        };
        Ok(Auth { keys, jwt })
    }

    pub fn configured(&self) -> bool {
        !self.keys.is_empty() || self.jwt.is_some()
    }

    pub fn describe(&self) -> String {
        let mut s = String::new();
        if !self.keys.is_empty() {
            s += " (API key)";
        }
        if self.jwt.is_some() {
            s += " (JWT)";
        }
        s
    }

    /// Returns the role a login's auth map proves, or why it is refused.
    pub fn verify(&self, auth: &Value, now: i64) -> Result<String, Refusal> {
        let scheme = auth.get("scheme").and_then(Value::as_str).unwrap_or("none");
        let cred = auth.get("credentials").and_then(Value::as_str);
        match scheme {
            "none" => Err(Refusal::NoneScheme),
            "basic" => {
                let cred = cred.ok_or(Refusal::Invalid)?;
                let mut found: Option<&str> = None;
                for (k, role) in &self.keys {
                    if same(k, cred.as_bytes()) && found.is_none() {
                        found = Some(role);
                    }
                }
                found.map(String::from).ok_or(Refusal::Invalid)
            }
            "bearer" => self.verify_jwt(cred.ok_or(Refusal::Invalid)?, now),
            _ => Err(Refusal::UnknownScheme),
        }
    }

    fn verify_jwt(&self, token: &str, now: i64) -> Result<String, Refusal> {
        let jwt = self.jwt.as_ref().ok_or(Refusal::Invalid)?;
        let mut parts = token.split('.');
        let (Some(h), Some(p), Some(sig), None) = (parts.next(), parts.next(), parts.next(), parts.next()) else {
            return Err(Refusal::Invalid);
        };
        // Check the signature first, over the token's own text, with the
        // algorithm pinned to HS256.
        if b64url(sig).map(|s| s.len()) != Some(32) {
            return Err(Refusal::Invalid);
        }
        let signed = &token[..h.len() + 1 + p.len()];
        if !jsonwebtoken::crypto::verify(sig, signed.as_bytes(), &jwt.key, jsonwebtoken::Algorithm::HS256).unwrap_or(false) {
            return Err(Refusal::Invalid);
        }
        let header = b64url(h).and_then(|b| String::from_utf8(b).ok()).ok_or(Refusal::Invalid)?;
        let (header, _) = json::parse_claims(&header, MAX_CLAIMS, MAX_CLAIM_DEPTH).map_err(|_| Refusal::Invalid)?;
        if header.get("alg").and_then(Json::as_str) != Some("HS256") {
            return Err(Refusal::Invalid);
        }
        let payload = b64url(p).ok_or(Refusal::Invalid)?;
        if payload.len() > MAX_PAYLOAD {
            return Err(Refusal::Invalid);
        }
        let payload = String::from_utf8(payload).map_err(|_| Refusal::Invalid)?;
        let (claims, escaped) = json::parse_claims(&payload, MAX_CLAIMS, MAX_CLAIM_DEPTH).map_err(|_| Refusal::Invalid)?;
        if ["role", "iss", "aud"].iter().any(|k| escaped.iter().any(|e| e == k)) {
            return Err(Refusal::Invalid);
        }
        let exp = claims.get("exp").and_then(int_claim).ok_or(Refusal::Invalid)?;
        if exp < now {
            return Err(Refusal::Expired);
        }
        if jwt.nbf {
            if let Some(n) = claims.get("nbf") {
                if int_claim(n).ok_or(Refusal::Invalid)? > now + NBF_SKEW {
                    return Err(Refusal::Expired);
                }
            }
        }
        if let Some(iss) = &jwt.issuer {
            if claims.get("iss").and_then(Json::as_str) != Some(iss) {
                return Err(Refusal::Invalid);
            }
        }
        let aud_ok = match claims.get("aud") {
            Some(Json::String(a)) => *a == jwt.audience,
            Some(Json::Array(l)) => l.iter().any(|a| a.as_str() == Some(&jwt.audience)),
            _ => false,
        };
        if !aud_ok {
            return Err(Refusal::Invalid);
        }
        let role = claims.get("role").and_then(Json::as_str).ok_or(Refusal::Invalid)?;
        if !crate::pool::role_name_valid(role) {
            return Err(Refusal::Invalid);
        }
        Ok(role.to_string())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn b64(b: &[u8]) -> String {
        const A: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
        let mut s = String::new();
        for c in b.chunks(3) {
            let n = (c[0] as u32) << 16 | (*c.get(1).unwrap_or(&0) as u32) << 8 | *c.get(2).unwrap_or(&0) as u32;
            for i in 0..=c.len() {
                s.push(A[(n >> (18 - 6 * i) & 63) as usize] as char);
            }
        }
        s
    }

    const SECRET: &str = "jwt-secret-for-the-unit-tests-0123456789";

    fn token(header: &str, payload: &str) -> String {
        let h = b64(header.as_bytes());
        let p = b64(payload.as_bytes());
        let msg = format!("{h}.{p}");
        let key = jsonwebtoken::EncodingKey::from_secret(SECRET.as_bytes());
        let sig = jsonwebtoken::crypto::sign(msg.as_bytes(), &key, jsonwebtoken::Algorithm::HS256).unwrap();
        format!("{msg}.{sig}")
    }

    fn auth() -> Auth {
        Auth {
            keys: vec![(b"key-a".to_vec(), "role_a".into()), (b"key-b".to_vec(), "role_b".into())],
            jwt: Some(Jwt {
                key: jsonwebtoken::DecodingKey::from_secret(SECRET.as_bytes()),
                issuer: Some("iss1".into()),
                audience: "aud1".into(),
                nbf: true,
            }),
        }
    }

    fn login(scheme: &str, cred: &str) -> Value {
        Value::Map(vec![("scheme".into(), Value::str(scheme)), ("credentials".into(), Value::str(cred))])
    }

    const H: &str = r#"{"alg":"HS256","typ":"JWT"}"#;
    const NOW: i64 = 1_800_000_000;

    #[test]
    fn keys_prove_their_role() {
        let a = auth();
        assert_eq!(a.verify(&login("basic", "key-b"), NOW), Ok("role_b".into()));
        assert_eq!(a.verify(&login("basic", "key-c"), NOW), Err(Refusal::Invalid));
        assert_eq!(a.verify(&login("basic", "key-"), NOW), Err(Refusal::Invalid));
        assert_eq!(a.verify(&login("none", ""), NOW), Err(Refusal::NoneScheme));
        assert_eq!(a.verify(&login("kerberos", "x"), NOW), Err(Refusal::UnknownScheme));
        assert!(same(b"abc", b"abc") && !same(b"abc", b"abd") && !same(b"abc", b"ab") && !same(b"", b"a"));
    }

    #[test]
    fn a_good_token_proves_its_role() {
        let t = token(H, &format!(r#"{{"role":"role_a","exp":{},"iss":"iss1","aud":["x","aud1"]}}"#, NOW + 60));
        assert_eq!(auth().verify(&login("bearer", &t), NOW), Ok("role_a".into()));
    }

    #[test]
    fn each_bad_token_is_refused() {
        let a = auth();
        let good = |extra: &str| format!(r#"{{"role":"role_a","exp":{},"iss":"iss1","aud":"aud1"{extra}}}"#, NOW + 60);
        for (what, t) in [
            ("alg none", token(r#"{"alg":"none"}"#, &good(""))),
            ("HS384", token(r#"{"alg":"HS384"}"#, &good(""))),
            ("exp float", token(H, r#"{"role":"role_a","exp":1.8e9,"iss":"iss1","aud":"aud1"}"#)),
            ("exp string", token(H, r#"{"role":"role_a","exp":"1900000000","iss":"iss1","aud":"aud1"}"#)),
            ("no exp", token(H, r#"{"role":"role_a","iss":"iss1","aud":"aud1"}"#)),
            ("nbf string", token(H, &good(r#","nbf":"1900000000""#))),
            ("nbf string in the past", token(H, &good(r#","nbf":"1""#))),
            ("nbf float", token(H, &good(r#","nbf":1.8e9"#))),
            ("nbf null", token(H, &good(r#","nbf":null"#))),
            ("no aud", token(H, &format!(r#"{{"role":"role_a","exp":{},"iss":"iss1"}}"#, NOW + 60))),
            ("wrong iss", token(H, &format!(r#"{{"role":"role_a","exp":{},"iss":"other","aud":"aud1"}}"#, NOW + 60))),
            ("duplicate", token(H, &good(r#","role":"role_b""#))),
            ("escaped role", token(H, &format!(r#"{{"role":"role{}u005fa","exp":{},"iss":"iss1","aud":"aud1"}}"#, '\\', NOW + 60))),
            ("bad role", token(H, &format!(r#"{{"role":"none","exp":{},"iss":"iss1","aud":"aud1"}}"#, NOW + 60))),
        ] {
            assert_eq!(a.verify(&login("bearer", &t), NOW), Err(Refusal::Invalid), "{what}");
        }
        let expired = token(H, &format!(r#"{{"role":"role_a","exp":{},"iss":"iss1","aud":"aud1"}}"#, NOW - 1));
        assert_eq!(a.verify(&login("bearer", &expired), NOW), Err(Refusal::Expired));
        let early = token(H, &good(&format!(r#","nbf":{}"#, NOW + 61)));
        assert_eq!(a.verify(&login("bearer", &early), NOW), Err(Refusal::Expired));
        let skew = token(H, &good(&format!(r#","nbf":{}"#, NOW + 60)));
        assert!(a.verify(&login("bearer", &skew), NOW).is_ok());
        let good_t = token(H, &good(""));
        let padded = format!("{good_t}=");
        assert_eq!(a.verify(&login("bearer", &padded), NOW), Err(Refusal::Invalid));
        let mut tampered = good_t.clone();
        let mid = tampered.find('.').unwrap() + 2;
        tampered.replace_range(mid..mid + 1, "*");
        assert_eq!(a.verify(&login("bearer", &tampered), NOW), Err(Refusal::Invalid));
    }

    #[test]
    fn a_key_map_is_read_strictly() {
        assert_eq!(read_key_map("# role key\nr1 k1\n\n  r2   k2  \n").unwrap(),
                   vec![("r1".into(), "k1".into()), ("r2".into(), "k2".into())]);
        assert!(read_key_map("r1 k1 extra").is_err());
        assert!(read_key_map("none k1").is_err());
    }

    #[test]
    fn mangled_tokens_are_refused_and_never_panic() {
        let a = auth();
        let good = token(H, &format!(r#"{{"role":"role_a","exp":{},"iss":"iss1","aud":"aud1"}}"#, NOW + 60));
        assert!(a.verify(&login("bearer", &good), NOW).is_ok());
        let mut r = crate::testrng::Rng::new(0x1A7);
        for _ in 0..20_000 {
            let b = r.mutate(good.as_bytes());
            let Ok(t) = std::str::from_utf8(&b) else { continue };
            if t == good {
                continue;
            }
            // A change to a signed token is refused, whatever part it
            // changed.
            assert!(a.verify(&login("bearer", t), NOW).is_err(), "{t}");
            let _ = a.verify(&login("basic", t), NOW);
        }
    }
}

