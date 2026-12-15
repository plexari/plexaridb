// Copyright (c) The PlexariDB Authors
//
// This file is part of PlexariDB and is licensed under
// the Apache License 2.0. See LICENSE and NOTICE in the repository root.
//
// SPDX-License-Identifier: Apache-2.0

//! PostgreSQL connections for the clients: a pool, the reset a connection
//! passes before it serves another client, and the switch to the role a
//! client's credential proves.  Every pooled connection logs in as one role,
//! called the pool login below, and switches to a client's role with SET
//! ROLE.
//!
//! A `Backend` is dirty from checkout until a reset proves it clean.  One
//! dropped while dirty -- a panic, a cancelled task, a client gone mid-
//! statement -- closes its PostgreSQL connection rather than return it, so no
//! session state can reach the next client.

use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use tokio::sync::Notify;
use tokio_postgres::types::Type;
use tokio_postgres::{Client, SimpleQueryMessage};

use crate::sql::{self, SCOPE_SETTINGS_MAX};

/// Returns whether `r` is a role name a credential may name: 1 to 63 bytes,
/// no control character or backslash, and not `none` in any case (SET ROLE
/// NONE would mean the session user).
pub fn role_name_valid(r: &str) -> bool {
    (1..=63).contains(&r.len())
        && !r.bytes().any(|b| b < 0x20 || b == 0x7F || b == b'\\')
        && !r.eq_ignore_ascii_case("none")
}

/// Returns a setting's name for a log line, or a placeholder when the name
/// holds anything but lower-case letters, digits, `_` and `.`.
fn setting_name_for_log(n: &str) -> String {
    if !n.is_empty() && n.bytes().all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_' || b == b'.') {
        n.to_string()
    } else {
        "(a name that cannot be logged)".into()
    }
}

/// Returns the first value of a simple query's first row: None when there
/// is no row, Some(None) when the value is NULL.
fn first_value(msgs: &[SimpleQueryMessage]) -> Option<Option<String>> {
    msgs.iter().find_map(|m| match m {
        SimpleQueryMessage::Row(r) => Some(r.get(0).map(String::from)),
        _ => None,
    })
}

async fn is_true(client: &Client, statement: &str) -> bool {
    matches!(client.simple_query(statement).await.ok().as_deref().and_then(first_value), Some(Some(v)) if v == "t")
}

pub struct Stats {
    pub checkouts: AtomicU64,
}

struct Idle {
    client: Client,
    created: Instant,
    since: Instant,
}

/// What a pooled connection is given on open and after each reset.
pub struct Init {
    /// Set when no authentication is configured: the extension is then
    /// created where it is missing.
    pub create_extension: bool,
    /// The statement timeout in milliseconds, as text.
    pub statement_timeout_ms: String,
}

impl Init {
    async fn apply(&self, c: &Client) -> Result<(), tokio_postgres::Error> {
        if self.create_extension {
            c.batch_execute(sql::CREATE_EXTENSION).await?;
        }
        c.batch_execute(sql::POOL_SESSION).await?;
        c.query_typed(sql::SET_TIMEOUT, &[(&self.statement_timeout_ms, Type::TEXT)]).await?;
        Ok(())
    }
}

pub struct Pool {
    connect: Box<dyn Fn() -> futures_lite::BoxConnect + Send + Sync>,
    init: Init,
    pub min: u32,
    pub max: u32,
    /// How long a login waits for a connection when the pool is at its
    /// maximum with none idle (--pool-wait-ms).  A client that closes hands
    /// its connection back only after the reset has run, which takes a few
    /// statements, so the next client can arrive while the pool still
    /// counts that connection as taken.  The wait covers that, and short
    /// bursts above the maximum; a pool that stays full still refuses the
    /// login, with an error the client may retry.
    wait: Duration,
    inner: Mutex<Inner>,
    /// Signalled whenever a connection goes back on the idle list or leaves
    /// the count: either lets a waiting checkout go on.
    freed: Notify,
    pub stats: Stats,
}

struct Inner {
    idle: Vec<Idle>,
    total: u32,
}

/// A boxed future that opens one PostgreSQL connection.
pub mod futures_lite {
    use std::future::Future;
    use std::pin::Pin;
    pub type BoxConnect = Pin<Box<dyn Future<Output = Result<tokio_postgres::Client, String>> + Send>>;
}

const IDLE_EVICT: Duration = Duration::from_secs(300);
const MAX_LIFETIME: Duration = Duration::from_secs(3600);

pub struct Backend {
    client: Option<Client>,
    created: Instant,
    pool: Arc<Pool>,
}

impl Backend {
    pub fn client(&self) -> &Client {
        self.client.as_ref().expect("a backend in use holds its client")
    }

    /// Puts the session back to how it started: ROLLBACK, DISCARD ALL as its
    /// own statement, the pool's session settings again, then the role reset
    /// and the check that no scope setting is left.  Returns false as soon as
    /// a step fails, and the caller then closes the backend.
    pub async fn reset(&mut self) -> bool {
        let Some(c) = self.client.as_ref() else { return false };
        if c.is_closed() {
            return false;
        }
        if c.simple_query(sql::ROLLBACK).await.is_err() {
            return false;
        }
        if c.simple_query(sql::DISCARD_ALL).await.is_err() {
            return false;
        }
        if self.pool.init.apply(c).await.is_err() {
            return false;
        }
        role_reset(c).await
    }
}

impl Drop for Backend {
    fn drop(&mut self) {
        // Still holding the client here means no reset proved it clean, so
        // the connection closes with this drop.
        if self.client.take().is_some() {
            if let Ok(mut i) = self.pool.inner.lock() {
                i.total = i.total.saturating_sub(1);
            }
            self.pool.freed.notify_waiters();
        }
    }
}

impl Pool {
    pub fn new(
        connect: Box<dyn Fn() -> futures_lite::BoxConnect + Send + Sync>,
        init: Init,
        min: u32,
        max: u32,
        wait: Duration,
    ) -> Arc<Pool> {
        Arc::new(Pool {
            connect,
            init,
            min,
            max,
            wait,
            inner: Mutex::new(Inner { idle: Vec::new(), total: 0 }),
            freed: Notify::new(),
            stats: Stats { checkouts: AtomicU64::new(0) },
        })
    }

    pub fn counts(&self) -> (u32, u32) {
        let i = self.inner.lock().unwrap();
        (i.total, i.idle.len() as u32)
    }

    async fn open(self: &Arc<Self>) -> Result<Client, String> {
        let client = (self.connect)().await?;
        self.init.apply(&client).await.map_err(|e| e.to_string())?;
        Ok(client)
    }

    /// Opens connections until the pool holds its minimum, stopping at the
    /// first that fails to open.  Returns how many it opened.  It runs at
    /// start and after each maintenance pass.
    pub async fn fill(self: &Arc<Self>) -> u32 {
        let mut made = 0;
        loop {
            {
                let i = self.inner.lock().unwrap();
                if i.total >= self.min || i.total >= self.max {
                    break;
                }
            }
            match self.open().await {
                Ok(client) => {
                    let mut i = self.inner.lock().unwrap();
                    i.total += 1;
                    let now = Instant::now();
                    i.idle.push(Idle { client, created: now, since: now });
                    made += 1;
                }
                Err(e) => {
                    crate::warn!("pool: could not pre-create a connection: {e}");
                    break;
                }
            }
        }
        made
    }

    /// Returns a connection for one client: an idle one, or a new one while
    /// the pool is below its maximum.  At its maximum with none idle it
    /// waits, as long as the pool was told to, for one to come back or leave the count,
    /// and returns None when none does.  Returns an error when a new one
    /// fails to open.
    pub async fn checkout(self: &Arc<Self>) -> Result<Option<Backend>, String> {
        let deadline = tokio::time::Instant::now() + self.wait;
        loop {
            // Registered before the pool is looked at, so that a connection
            // freed between the look and the wait still ends the wait.
            let freed = self.freed.notified();
            tokio::pin!(freed);
            freed.as_mut().enable();
            let reserve;
            {
                let mut i = self.inner.lock().unwrap();
                if let Some(idle) = i.idle.pop() {
                    if idle.client.is_closed() {
                        i.total -= 1;
                        continue;
                    }
                    self.stats.checkouts.fetch_add(1, Ordering::Relaxed);
                    return Ok(Some(Backend { client: Some(idle.client), created: idle.created, pool: self.clone() }));
                }
                reserve = i.total < self.max;
                if reserve {
                    i.total += 1;
                }
            }
            if !reserve {
                if tokio::time::timeout_at(deadline, freed).await.is_err() {
                    return Ok(None);
                }
                continue;
            }
            return match self.open().await {
                Ok(client) => {
                    self.stats.checkouts.fetch_add(1, Ordering::Relaxed);
                    Ok(Some(Backend { client: Some(client), created: Instant::now(), pool: self.clone() }))
                }
                Err(e) => {
                    self.inner.lock().unwrap().total -= 1;
                    self.freed.notify_waiters();
                    Err(e)
                }
            };
        }
    }

    /// Takes a backend back from a client.  One within its maximum lifetime
    /// that resets cleanly goes back on the idle list; any other closes.
    pub async fn release(self: &Arc<Self>, mut b: Backend) {
        if b.created.elapsed() < MAX_LIFETIME && b.reset().await {
            let client = b.client.take().unwrap();
            self.inner.lock().unwrap().idle.push(Idle { client, created: b.created, since: Instant::now() });
            self.freed.notify_waiters();
        }
        // Otherwise dropping `b` closes the connection and takes it out of
        // the count.
    }

    /// One maintenance pass, which the server runs every ten seconds.  Idle
    /// connections past their maximum lifetime close, as do those idle too
    /// long beyond the minimum the pool keeps; a closed one is counted out;
    /// then the pool is filled back to its minimum.
    pub async fn maintain(self: &Arc<Self>) {
        let doomed: Vec<Client> = {
            let mut i = self.inner.lock().unwrap();
            let min = self.min as usize;
            let mut keep = Vec::new();
            let mut gone = Vec::new();
            let n = i.idle.len();
            for (k, idle) in i.idle.drain(..).enumerate() {
                let spare = n - k > min;
                if idle.client.is_closed()
                    || idle.created.elapsed() >= MAX_LIFETIME
                    || (spare && idle.since.elapsed() >= IDLE_EVICT)
                {
                    gone.push(idle.client);
                } else {
                    keep.push(idle);
                }
            }
            i.total -= gone.len() as u32;
            i.idle = keep;
            gone
        };
        if !doomed.is_empty() {
            self.freed.notify_waiters();
        }
        drop(doomed);
        self.fill().await;
    }
}

/// Returns the connection to the pool login with no scope setting in force.
/// The connection must be idle.  Returns false when that cannot be proved,
/// and the caller then closes the connection.
pub async fn role_reset(c: &Client) -> bool {
    if c.simple_query(sql::RESET_ROLE).await.is_err() {
        return false;
    }
    if is_true(c, sql::CLEAN).await {
        return true;
    }
    c.simple_query(sql::SCOPE_CLEAR).await.is_ok() && is_true(c, sql::CLEAN).await
}

pub enum SwitchError {
    /// The switch was refused for the reason given, and the session is back
    /// at the pool login.
    Refused(String),
    /// The switch was refused and the reset after it failed, so the
    /// connection must close.
    Unsafe(String),
}

/// Switches the idle connection to `role`.  The role's stored scope settings
/// are applied first, as the pool login; then SET ROLE; then the extension's
/// check of the role (plexaridb_auth.pdb_role_refusal); then each setting is
/// proved in force and out of the role's reach.  Every value goes as a bound
/// parameter.
pub async fn role_switch(c: &Client, role: &str) -> Result<(), SwitchError> {
    if !role_name_valid(role) {
        return Err(SwitchError::Refused("the credential names no valid role".into()));
    }
    let mut applied: Vec<(String, String)> = Vec::new();
    let r = switch_steps(c, role, &mut applied).await;
    for (_, v) in applied.iter_mut() {
        // Clear the applied values so they are neither logged nor kept.
        v.clear();
    }
    match r {
        Ok(()) => Ok(()),
        Err(why) => {
            if role_reset(c).await {
                Err(SwitchError::Refused(why))
            } else {
                Err(SwitchError::Unsafe(why))
            }
        }
    }
}

async fn switch_steps(c: &Client, role: &str, applied: &mut Vec<(String, String)>) -> Result<(), String> {
    let unreadable = || "the role's stored settings could not be read".to_string();
    let rows = c
        .query_typed(sql::ROLE_SETTINGS, &[(&role, Type::TEXT)])
        .await
        .map_err(|_| unreadable())?;
    if rows.is_empty() {
        return Err(unreadable());
    }
    let clean: Option<bool> = rows[0].get(0);
    if clean != Some(true) {
        return Err("the connection is not at the pool login with no scope setting".into());
    }
    let stored = !(rows.len() == 1 && rows[0].get::<_, Option<String>>(1).is_none());
    if stored {
        for r in &rows {
            let name: Option<String> = r.get(1);
            let scope: Option<bool> = r.get(2);
            let may_set: Option<bool> = r.get(3);
            let value: Option<String> = r.get(4);
            let (Some(name), Some(scope), Some(_)) = (name, scope, value) else { return Err(unreadable()) };
            let shown = setting_name_for_log(&name);
            if !scope {
                return Err(format!(
                    "the role has a stored setting this server does not apply (one of its per-role defaults): {shown}"
                ));
            }
            if may_set != Some(true) {
                return Err(format!(
                    "the role has a stored {shown} the pool login may not set: GRANT SET ON PARAMETER {shown} to the pool login"
                ));
            }
        }
        if rows.len() > SCOPE_SETTINGS_MAX {
            return Err(unreadable());
        }
        for r in &rows {
            let name: String = r.get(1);
            let value: String = r.get(4);
            let ok = c
                .query_typed(sql::SET_SETTING, &[(&name, Type::TEXT), (&value, Type::TEXT)])
                .await
                .is_ok();
            let shown = setting_name_for_log(&name);
            applied.push((name, value));
            if !ok {
                return Err(format!("the role's stored {shown} could not be applied"));
            }
        }
    }
    // The role name goes as a bound parameter, so no quoting is written
    // here.
    let set = c
        .query_typed(sql::SET_ROLE, &[(&role, Type::TEXT)])
        .await;
    let became = match set {
        Ok(_) => c.query_typed(sql::IS_CURRENT_USER, &[(&role, Type::TEXT)]).await.ok()
            .and_then(|r| r.first().map(|r| r.get::<_, bool>(0))),
        Err(_) => None,
    };
    if became != Some(true) {
        return Err("the role could not be set: it does not exist, or the pool login is not a member of it".into());
    }
    let verdict = c
        .query_typed(sql::ROLE_REFUSAL, &[(&role, Type::TEXT)])
        .await
        .map_err(|_| "the role could not be verified".to_string())?;
    match verdict.first().map(|r| r.get::<_, Option<String>>(0)) {
        Some(None) => {}
        Some(Some(why)) => return Err(why),
        None => return Err("the role could not be verified".into()),
    }
    for (name, value) in applied.iter() {
        let bound = c
            .query_typed(sql::ROLE_SETTING_BOUND, &[(name, Type::TEXT), (value, Type::TEXT)])
            .await
            .ok()
            .and_then(|r| r.first().map(|r| r.get::<_, Option<bool>>(0)));
        if bound != Some(Some(true)) {
            return Err("a stored scope setting does not bind the role: it is not in force, or the role or a role it is a member of may set it".into());
        }
    }
    Ok(())
}

/// Asks the extension, at startup, whether the pool login may serve clients.
/// Returns None when it may, otherwise the reason it may not.
pub async fn pool_login_refusal(c: &Client, auth: bool, nonloopback_open: bool) -> Result<Option<String>, String> {
    let rows = c
        .query_typed(
            "SELECT plexaridb_auth.pdb_pool_login_refusal($1, $2)",
            &[(&auth, Type::BOOL), (&nonloopback_open, Type::BOOL)],
        )
        .await
        .map_err(|_| "the pool login could not be checked".to_string())?;
    Ok(rows.first().and_then(|r| r.get::<_, Option<String>>(0)))
}

/// Checks, at startup, that the pool login may execute the session
/// registry's functions, and returns the GRANTs to run when it may not.
pub async fn session_grants(c: &Client) -> Result<(), String> {
    let ok = is_true(
        c,
        "SELECT count(*) = 2 AND coalesce(bool_and( \
                has_schema_privilege(n.oid, 'USAGE') \
                AND has_function_privilege(p.oid, 'EXECUTE')), false) \
           FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace \
          WHERE n.nspname = 'plexaridb' \
            AND p.proname IN ('_pdb_session_connect', '_pdb_session_forget')",
    )
    .await;
    if ok {
        Ok(())
    } else {
        Err("the pool login cannot execute the session registry's functions, so sessions go unregistered: \
             run GRANT USAGE ON SCHEMA plexaridb TO <pool login>; GRANT EXECUTE ON FUNCTION \
             plexaridb._pdb_session_connect(text, text, text), plexaridb._pdb_session_forget(text) TO <pool login>;"
            .into())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn role_names_are_checked_as_the_c_server_did() {
        assert!(role_name_valid("tenant_a"));
        assert!(role_name_valid(&"r".repeat(63)));
        assert!(!role_name_valid(&"r".repeat(64)));
        assert!(!role_name_valid(""));
        assert!(!role_name_valid("None"));
        assert!(!role_name_valid("a\\b"));
        assert!(!role_name_valid("a\nb"));
        assert_eq!(setting_name_for_log("plexaridb.tenant_id"), "plexaridb.tenant_id");
        assert_eq!(setting_name_for_log("Bad Name"), "(a name that cannot be logged)");
    }
}
