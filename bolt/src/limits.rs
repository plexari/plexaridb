// Copyright (c) The PlexariDB Authors
//
// This file is part of PlexariDB and is licensed under
// the Apache License 2.0. See LICENSE and NOTICE in the repository root.
//
// SPDX-License-Identifier: Apache-2.0

//! Per-client limits on connections per address, statements per second,
//! and failed logins.  A client is identified by its address: an IPv4
//! address whole, an IPv6 address by its /64 prefix (one host usually holds
//! a whole /64), and an IPv4-mapped IPv6 address as the IPv4 address.
//! Unix-socket clients have no address and are not limited here.  The table
//! is bounded: when it holds 4096 addresses and a new one arrives, the least
//! recently seen address with no open connection is forgotten.

use std::collections::HashMap;
use std::net::IpAddr;
use std::sync::{Arc, Mutex};
use std::time::Instant;

const MAX_ADDRESSES: usize = 4096;
/// Failed logins an address may make before it must wait.  The credentials
/// are API keys and HMAC tokens, too long to guess at any rate: this blunts a
/// client hammering the server, it does not guard a weak password.
pub const LOGIN_FAILURES_BURST: f64 = 60.0;
/// The rate, per second, at which an address's allowance of failed logins
/// refills.
pub const LOGIN_FAILURES_PER_SECOND: f64 = 1.0;
/// Connections not yet authenticated one address may hold.  Before its
/// login a connection holds no PostgreSQL connection, so this bounds sockets
/// and small buffers; --max-connections bounds them all.
pub const UNAUTHENTICATED_PER_ADDRESS: u32 = 64;

pub fn client_key(ip: IpAddr) -> IpAddr {
    match ip {
        IpAddr::V6(v6) => match v6.to_ipv4_mapped() {
            Some(v4) => IpAddr::V4(v4),
            None => {
                let s = v6.segments();
                IpAddr::V6(std::net::Ipv6Addr::new(s[0], s[1], s[2], s[3], 0, 0, 0, 0))
            }
        },
        v4 => v4,
    }
}

/// Returns whether `ip` is a loopback address, IPv4-mapped ones included.
pub fn is_loopback(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V6(v6) => v6.is_loopback() || v6.to_ipv4_mapped().is_some_and(|v4| v4.is_loopback()),
        v4 => v4.is_loopback(),
    }
}

#[derive(Default)]
struct Entry {
    conns: u32,
    unauthenticated: u32,
    tokens: f64,
    failures: f64,
    refilled: Option<Instant>,
    seen: Option<Instant>,
}

pub struct Limits {
    max_conns_per_ip: u32,
    rate: f64,
    burst: f64,
    table: Mutex<HashMap<IpAddr, Entry>>,
}

impl Limits {
    pub fn new(max_conns_per_ip: u32, rate: u32, burst: u32) -> Limits {
        Limits { max_conns_per_ip, rate: rate as f64, burst: burst as f64, table: Mutex::new(HashMap::new()) }
    }

    pub fn rate_limited(&self) -> bool {
        self.rate > 0.0
    }

    fn with<R>(&self, ip: IpAddr, now: Instant, f: impl FnOnce(&mut Entry) -> R) -> R {
        let key = client_key(ip);
        let mut t = self.table.lock().unwrap();
        if !t.contains_key(&key) && t.len() >= MAX_ADDRESSES {
            // Forget the least recently seen address with no connection.
            if let Some(old) = t
                .iter()
                .filter(|(_, e)| e.conns == 0)
                .min_by_key(|(_, e)| e.seen)
                .map(|(k, _)| *k)
            {
                t.remove(&old);
            }
        }
        let e = t.entry(key).or_insert_with(|| Entry {
            tokens: self.burst,
            failures: LOGIN_FAILURES_BURST,
            refilled: Some(now),
            ..Default::default()
        });
        let dt = e.refilled.map(|r| now.saturating_duration_since(r).as_secs_f64()).unwrap_or(0.0);
        e.tokens = (e.tokens + dt * self.rate).min(self.burst);
        e.failures = (e.failures + dt * LOGIN_FAILURES_PER_SECOND).min(LOGIN_FAILURES_BURST);
        e.refilled = Some(now);
        e.seen = Some(now);
        f(e)
    }

    /// Counts a new connection from `ip`, or returns false, counting
    /// nothing, when the address is at a connection cap.  Private, as are
    /// the functions below that change a count: the server counts a connection only through
    /// a ConnSlot, whose drop is what gives the count back.
    fn connect(&self, ip: IpAddr) -> bool {
        self.with(ip, Instant::now(), |e| {
            if (self.max_conns_per_ip > 0 && e.conns >= self.max_conns_per_ip)
                || e.unauthenticated >= UNAUTHENTICATED_PER_ADDRESS
            {
                return false;
            }
            e.conns += 1;
            e.unauthenticated += 1;
            true
        })
    }

    fn authenticated(&self, ip: IpAddr) {
        self.with(ip, Instant::now(), |e| e.unauthenticated = e.unauthenticated.saturating_sub(1));
    }

    /// Counts a connection that logged off: it is unauthenticated again.
    fn logged_off(&self, ip: IpAddr) {
        self.with(ip, Instant::now(), |e| e.unauthenticated += 1);
    }

    /// Counts a closed connection; `authenticated` says whether it had
    /// logged in, and so which count it leaves.
    fn disconnect(&self, ip: IpAddr, authenticated: bool) {
        self.with(ip, Instant::now(), |e| {
            e.conns = e.conns.saturating_sub(1);
            if !authenticated {
                e.unauthenticated = e.unauthenticated.saturating_sub(1);
            }
        });
    }

    /// Counts a new connection from `ip` and returns its slot, or None,
    /// counting nothing, when the address is at a connection cap.
    pub fn slot(self: &Arc<Self>, ip: IpAddr) -> Option<ConnSlot> {
        self.connect(ip).then(|| ConnSlot { limits: self.clone(), ip, authenticated: false })
    }

    /// Counts a RUN message from `ip`, or returns false when the address
    /// is over its statement rate.
    pub fn statement(&self, ip: IpAddr) -> bool {
        self.statement_at(ip, Instant::now())
    }

    fn statement_at(&self, ip: IpAddr, now: Instant) -> bool {
        if self.rate <= 0.0 {
            return true;
        }
        self.with(ip, now, |e| {
            if e.tokens >= 1.0 {
                e.tokens -= 1.0;
                true
            } else {
                false
            }
        })
    }

    /// Whether `ip` may try a login now.
    pub fn login_allowed(&self, ip: IpAddr) -> bool {
        self.with(ip, Instant::now(), |e| e.failures >= 1.0)
    }

    pub fn login_failed(&self, ip: IpAddr) {
        self.with(ip, Instant::now(), |e| e.failures = (e.failures - 1.0).max(0.0));
    }
}

/// One connection's place in its address's counts.  Dropping it releases
/// the place, so every way a connection can end releases it: a handshake
/// that fails, an orderly close, a cancelled task or a panic.
pub struct ConnSlot {
    limits: Arc<Limits>,
    ip: IpAddr,
    authenticated: bool,
}

impl ConnSlot {
    /// Records that the connection logged in, which moves it out of the
    /// address's count of unauthenticated connections.
    pub fn authenticated(&mut self) {
        if !self.authenticated {
            self.limits.authenticated(self.ip);
            self.authenticated = true;
        }
    }
}

impl ConnSlot {
    /// Records that the connection logged off or began a new login, which
    /// puts it back in the address's count of unauthenticated connections.
    pub fn logged_off(&mut self) {
        if self.authenticated {
            self.limits.logged_off(self.ip);
            self.authenticated = false;
        }
    }
}

impl Drop for ConnSlot {
    fn drop(&mut self) {
        self.limits.disconnect(self.ip, self.authenticated);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::time::Duration;

    #[test]
    fn addresses_group_as_hosts() {
        let a: IpAddr = "2001:db8:1:2:aaaa::1".parse().unwrap();
        let b: IpAddr = "2001:db8:1:2:bbbb::9".parse().unwrap();
        assert_eq!(client_key(a), client_key(b));
        let m: IpAddr = "::ffff:10.0.0.1".parse().unwrap();
        assert_eq!(client_key(m), "10.0.0.1".parse::<IpAddr>().unwrap());
        assert!(is_loopback("::ffff:127.0.0.1".parse().unwrap()));
        assert!(is_loopback("::1".parse().unwrap()));
        assert!(!is_loopback("10.0.0.1".parse().unwrap()));
    }

    #[test]
    fn the_rate_refuses_then_admits_again() {
        let l = Limits::new(0, 2, 2);
        let ip: IpAddr = "10.0.0.1".parse().unwrap();
        let t0 = Instant::now();
        assert!(l.statement_at(ip, t0));
        assert!(l.statement_at(ip, t0));
        assert!(!l.statement_at(ip, t0));
        assert!(l.statement_at(ip, t0 + Duration::from_millis(600)));
        let other: IpAddr = "10.0.0.2".parse().unwrap();
        assert!(l.statement_at(other, t0));
    }

    #[test]
    fn connections_and_failures_are_capped() {
        let l = Limits::new(2, 0, 100);
        let ip: IpAddr = "10.0.0.1".parse().unwrap();
        assert!(l.connect(ip) && l.connect(ip));
        assert!(!l.connect(ip));
        l.authenticated(ip);
        l.disconnect(ip, true);
        assert!(l.connect(ip));
        for _ in 0..60 {
            assert!(l.login_allowed(ip));
            l.login_failed(ip);
        }
        assert!(!l.login_allowed(ip));
    }

    #[test]
    fn a_dropped_slot_releases_its_place() {
        let l = Arc::new(Limits::new(0, 0, 100));
        let ip: IpAddr = "10.0.0.1".parse().unwrap();
        // More connections than the address may hold unauthenticated at
        // once, each ending before it logs in.
        for _ in 0..3 * UNAUTHENTICATED_PER_ADDRESS {
            assert!(l.slot(ip).is_some());
        }
        // Held, they reach the cap; a login frees a place, and so does a drop.
        let mut held: Vec<ConnSlot> = (0..UNAUTHENTICATED_PER_ADDRESS).map(|_| l.slot(ip).unwrap()).collect();
        assert!(l.slot(ip).is_none());
        held[0].authenticated();
        held[0].authenticated();
        let extra = l.slot(ip).unwrap();
        assert!(l.slot(ip).is_none());
        // Logged off, a connection counts as unauthenticated again, once.
        drop(extra);
        held[0].logged_off();
        held[0].logged_off();
        assert!(l.slot(ip).is_none());
        held[0].authenticated();
        let extra = l.slot(ip).unwrap();
        assert!(l.slot(ip).is_none());
        drop(extra);
        held.pop();
        assert!(l.slot(ip).is_some());
        drop(held);
        // A panic unwinds through the slot like any other end.
        let l2 = l.clone();
        let r = std::panic::catch_unwind(std::panic::AssertUnwindSafe(move || {
            let _slots: Vec<ConnSlot> = (0..UNAUTHENTICATED_PER_ADDRESS).map(|_| l2.slot(ip).unwrap()).collect();
            panic!("a session failed");
        }));
        assert!(r.is_err());
        assert!(l.slot(ip).is_some());
    }
}
