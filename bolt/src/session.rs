// Copyright (c) The PlexariDB Authors
//
// This file is part of PlexariDB and is licensed under
// the Apache License 2.0. See LICENSE and NOTICE in the repository root.
//
// SPDX-License-Identifier: Apache-2.0

//! One client connection: the handshake, then its requests, one at a time
//! and answered in order.
//!
//! A reader task parses what the client sends into a queue bounded by count
//! and bytes.  It sees a RESET as it arrives: the running statement is
//! cancelled, and every request queued ahead of the RESET is answered
//! IGNORED, as the protocol has it.  The session task makes every state
//! change.  Before a login succeeds a connection holds no PostgreSQL
//! connection, may send only small messages, and must finish within the
//! authentication deadline.

use std::collections::VecDeque;
use std::net::IpAddr;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};
use tokio::sync::{mpsc, watch, OwnedSemaphorePermit, Semaphore};
use tokio_postgres::types::Type;

use crate::auth::{Auth, Refusal};
use crate::config::Config;
use crate::json::{self, Json};
use crate::limits::{ConnSlot, Limits};
use crate::metrics::{Metrics, OP_BOLT};
use crate::packstream::{self, Decoder, Value};
use crate::pool::{self, Backend, Pool, SwitchError};
use crate::values::{self, Encoder};
use crate::wire::{self, Version};

pub const SERVER_AGENT: &str = "Neo4j/5.26.0";

mod tag {
    pub const HELLO: u8 = 0x01;
    pub const GOODBYE: u8 = 0x02;
    pub const RESET: u8 = 0x0F;
    pub const RUN: u8 = 0x10;
    pub const BEGIN: u8 = 0x11;
    pub const COMMIT: u8 = 0x12;
    pub const ROLLBACK: u8 = 0x13;
    pub const DISCARD: u8 = 0x2F;
    pub const PULL: u8 = 0x3F;
    pub const TELEMETRY: u8 = 0x54;
    pub const ROUTE: u8 = 0x66;
    pub const LOGON: u8 = 0x6A;
    pub const LOGOFF: u8 = 0x6B;
    pub const SUCCESS: u8 = 0x70;
    pub const RECORD: u8 = 0x71;
    pub const IGNORED: u8 = 0x7E;
    pub const FAILURE: u8 = 0x7F;
}

const QUEUE_MESSAGES: usize = 64;
const QUEUE_BYTES: usize = 16 << 20;
const MAX_PENDING_RESULTS: usize = 8;
const MAX_LOGIN_FAILURES: u32 = 3;
const FLUSH_AT: usize = 64 << 10;
/// How long a closing connection waits to send what it queued, and after a
/// message it refuses unread, for the client to close its side.
const LINGER: Duration = Duration::from_secs(2);

const UNAUTHORIZED: &str = "Neo.ClientError.Security.Unauthorized";
const INVALID: &str = "Neo.ClientError.Request.Invalid";
const UNKNOWN: &str = "Neo.DatabaseError.General.UnknownError";

/// A statement's parameters as they go to PostgreSQL.
enum Params {
    Json(String),
    Packed(Vec<u8>),
}

pub struct Shared {
    pub cfg: Config,
    pub auth: Auth,
    pub pool: Arc<Pool>,
    pub metrics: Arc<Metrics>,
    pub limits: Arc<Limits>,
    /// The statements that name the extension's schema.
    pub sql: crate::sql::Statements,
    /// Whether parameters go in the packed form: set when --packed-params is
    /// on and the database has the packed entry point and stores UTF-8, as
    /// checked at start.
    pub packed: bool,
    pub next_id: AtomicU64,
    pub registry_missing_logged: AtomicBool,
}

#[derive(Clone, Copy)]
pub enum Peer {
    Tcp(IpAddr),
    Unix,
}

impl Peer {
    fn ip(&self) -> Option<IpAddr> {
        match self {
            Peer::Tcp(ip) => Some(*ip),
            Peer::Unix => None,
        }
    }

    fn text(&self) -> String {
        match self {
            Peer::Tcp(ip) => crate::limits::client_key(*ip).to_string(),
            Peer::Unix => "unix".into(),
        }
    }
}

struct Incoming {
    seq: u64,
    tag: u8,
    fields: Vec<Value>,
    _budget: OwnedSemaphorePermit,
}

enum Event {
    Msg(Incoming),
    /// The client sent something that is not a message, and the connection
    /// closes.
    Malformed(String),
    Closed,
}

/// What the reader and the session share.
struct Link {
    authenticated: AtomicBool,
    /// The sequence number of a RESET the reader has seen and the session not
    /// yet served; u64::MAX for none.
    reset_seq: AtomicU64,
    cancel: Mutex<Option<tokio_postgres::CancelToken>>,
    /// Set while a statement runs on the backend; only then may a RESET, or
    /// the client leaving, cancel it.
    executing: AtomicBool,
    /// A cancel request in flight.  The session waits for it before its next
    /// statement: a cancel delivered to an idle backend is dropped there, so
    /// a late one never reaches the statement after.
    cancel_sent: Mutex<Option<tokio::task::JoinHandle<()>>>,
    /// One past the sequence number of the last login-shaped message (HELLO,
    /// LOGON, LOGOFF) the session has served.  The reader waits on it after
    /// it reads one: the size limit of the message behind a login depends on
    /// the login's verdict, and a client may pipeline both in one write.
    served_login: watch::Sender<u64>,
}

#[derive(Clone, Copy, PartialEq, Debug)]
enum State {
    Authentication,
    Ready,
    Streaming,
    TxReady,
    TxStreaming,
    Failed,
}

struct QueryResult {
    qid: i64,
    fields: Vec<String>,
    /// Each row's JSON text as the engine wrote it, encoded only when
    /// pulled.
    rows: Vec<String>,
    pos: usize,
    stats: Option<Json>,
}

enum Flow {
    Go,
    Close,
}

struct Session<W> {
    shared: Arc<Shared>,
    link: Arc<Link>,
    out: Vec<u8>,
    writer: W,
    v: Version,
    id: u64,
    peer: Peer,
    /// The connection's place in its address's counts; None for a Unix
    /// socket, which has no address, and after finish() gave it back.
    slot: Option<ConnSlot>,
    state: State,
    hello_done: bool,
    authenticated: bool,
    failures: u32,
    backend: Option<Backend>,
    session_id: Option<String>,
    in_tx: bool,
    begin_deferred: bool,
    timeout_changed: bool,
    current: Option<QueryResult>,
    pending: VecDeque<QueryResult>,
    next_qid: i64,
    deadline: tokio::time::Instant,
    last_read: Instant,
    /// Set when the connection ends with the client's bytes unread (after a
    /// message it refused, or a refusal that closes it), so it must close in
    /// order: shut down its side and wait for the client to close.
    linger: bool,
}

fn now_secs() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64).unwrap_or(0)
}

fn meta(entries: Vec<(&str, Value)>) -> Value {
    Value::Map(entries.into_iter().map(|(k, v)| (k.to_string(), v)).collect())
}

/// Maps an error from PostgreSQL to Neo4j's status code and a message, plus
/// the engine's own code when the DETAIL carries one.  The message is the
/// primary message only, because a DETAIL or HINT may echo data.
fn map_error(e: &tokio_postgres::Error) -> (String, String, Option<String>) {
    let Some(db) = e.as_db_error() else {
        return (UNKNOWN.into(), e.to_string(), None);
    };
    let state = db.code().code();
    let msg = db.message().to_string();
    let pdb = db.detail().and_then(|d| d.strip_prefix("PDB_ERROR: ")).map(|s| s.trim().to_string());
    if let Some(p) = &pdb {
        for (prefix, code) in [
            ("PDB.ParameterMissing.", "Neo.ClientError.Statement.ParameterMissing"),
            ("PDB.TypeError.", "Neo.ClientError.Statement.TypeError"),
            ("PDB.SyntaxError.", "Neo.ClientError.Statement.SyntaxError"),
            ("PDB.Parse.", "Neo.ClientError.Statement.SyntaxError"),
            ("PDB.EntityNotFound.", "Neo.ClientError.Statement.EntityNotFound"),
            ("PDB.Argument.", "Neo.ClientError.Statement.ArgumentError"),
            ("PDB.Arithmetic.", "Neo.ClientError.Statement.ArithmeticError"),
        ] {
            if p.starts_with(prefix) {
                return (code.into(), msg, pdb.clone());
            }
        }
    }
    let code = match state {
        "42501" => "Neo.ClientError.Security.Forbidden",
        s if s.starts_with("42") => "Neo.ClientError.Statement.SyntaxError",
        s if s.starts_with("23") => "Neo.ClientError.Schema.ConstraintValidationFailed",
        "22012" => "Neo.ClientError.Statement.ArithmeticError",
        s if s.starts_with("22") => "Neo.ClientError.Statement.TypeError",
        "40P01" => "Neo.TransientError.Transaction.DeadlockDetected",
        s if s.starts_with("40") => "Neo.TransientError.Transaction.TransactionTimedOut",
        s if s.starts_with("25") => "Neo.ClientError.Transaction.TransactionAccessedConcurrently",
        s if s.starts_with("53") => "Neo.TransientError.General.OutOfMemoryError",
        s if s.starts_with("57") || s.starts_with("08") => "Neo.TransientError.General.DatabaseUnavailable",
        "P0001" if msg.contains("not found") || msg.contains("does not exist") => {
            "Neo.ClientError.Statement.EntityNotFound"
        }
        "P0001" => "Neo.ClientError.Statement.ExternalResourceError",
        s if s.starts_with("28") => "Neo.ClientError.Security.AuthorizationExpired",
        _ => UNKNOWN,
    };
    (code.into(), msg, pdb)
}

/// A result row's jsonb read as JSON text.  jsonb's binary form is a version
/// byte (1) followed by the text.
struct JsonText(String);

impl<'a> tokio_postgres::types::FromSql<'a> for JsonText {
    fn from_sql(ty: &Type, raw: &'a [u8]) -> Result<Self, Box<dyn std::error::Error + Sync + Send>> {
        let text = if *ty == Type::JSONB {
            match raw.split_first() {
                Some((1, rest)) => rest,
                _ => return Err("jsonb in an unknown binary version".into()),
            }
        } else {
            raw
        };
        Ok(JsonText(std::str::from_utf8(text)?.to_string()))
    }

    fn accepts(ty: &Type) -> bool {
        matches!(*ty, Type::JSONB | Type::JSON | Type::TEXT)
    }
}

/// Parses a row's text.  The engine writes every row as jsonb text, so a
/// row that does not parse is an error for the client, never a value made
/// from the text: reshaped, it would arrive as one string column.
fn row_json(text: &str) -> Result<Json, json::ParseError> {
    json::parse(text)
}

const UNREADABLE_ROW: &str = "The engine's row could not be read";

/// Returns the result's column names: the list under the `""` key when the
/// first row has one, otherwise the first row's keys, and for a first row
/// that is not an object, one column named `result`.
fn fields_of(rows: &[Json]) -> Vec<String> {
    match rows.first() {
        Some(Json::Object(o)) => match o.iter().find(|(k, _)| k.is_empty()) {
            Some((_, Json::Array(a))) => a.iter().filter_map(|x| x.as_str().map(String::from)).collect(),
            _ => o.iter().filter(|(k, _)| !k.is_empty()).map(|(k, _)| k.clone()).collect(),
        },
        Some(_) => vec!["result".into()],
        None => vec![],
    }
}

/// Writes the RECORD message for a row's text, encoding from the text in
/// place.  A row the in-place reader cannot read is parsed whole; one that
/// does not parse either is an error (row_json).
fn write_record_text(out: &mut Vec<u8>, text: &str, fields: &[String], enc: &Encoder) -> Result<(), json::ParseError> {
    let start = out.len();
    if record_in_place(out, text, fields, enc).is_err() {
        out.truncate(start);
        write_record(out, &row_json(text)?, fields, enc);
    }
    Ok(())
}

fn record_in_place(out: &mut Vec<u8>, text: &str, fields: &[String], enc: &Encoder) -> Result<(), ()> {
    let t = text.trim_matches(|c| matches!(c, ' ' | '\t' | '\n' | '\r'));
    if !t.starts_with('{') {
        if t == "null" {
            write_record(out, &Json::Null, fields, enc);
            return Ok(());
        }
        out.push(0xB1);
        out.push(tag::RECORD);
        out.push(0x91);
        return enc.write_text(out, t);
    }
    let m = values::members(t)?;
    let find = |f: &str| m.iter().find(|x| x.key == f).map(|x| x.value);
    out.push(0xB1);
    out.push(tag::RECORD);
    if fields.len() == 1 {
        out.push(0x91);
        return enc.write_text(out, find(&fields[0]).unwrap_or(t));
    }
    packstream::encode_header(out, fields.len(), 0x90, 0xD4);
    for f in fields {
        match find(f) {
            Some(v) => enc.write_text(out, v)?,
            None => out.push(0xC0),
        }
    }
    Ok(())
}

/// Writes the RECORD message for a parsed row into `out`, its fields in
/// order.
fn write_record(out: &mut Vec<u8>, row: &Json, fields: &[String], enc: &Encoder) {
    out.push(0xB1);
    out.push(tag::RECORD);
    match row {
        Json::Null => {
            packstream::encode_header(out, fields.len(), 0x90, 0xD4);
            for _ in fields {
                out.push(0xC0);
            }
        }
        Json::Object(_) if fields.len() == 1 => {
            out.push(0x91);
            enc.write(out, row.get(&fields[0]).unwrap_or(row));
        }
        Json::Object(_) => {
            packstream::encode_header(out, fields.len(), 0x90, 0xD4);
            for f in fields {
                match row.get(f) {
                    Some(v) => enc.write(out, v),
                    None => out.push(0xC0),
                }
            }
        }
        other => {
            out.push(0x91);
            enc.write(out, other);
        }
    }
}

fn stats_map(stats: &Json) -> Value {
    let mut out = Vec::new();
    let mut any = false;
    for (j, w) in [
        ("nodes_created", "nodes-created"),
        ("nodes_deleted", "nodes-deleted"),
        ("relationships_created", "relationships-created"),
        ("relationships_deleted", "relationships-deleted"),
        ("properties_set", "properties-set"),
        ("labels_added", "labels-added"),
        ("labels_removed", "labels-removed"),
    ] {
        let n = stats.get(j).and_then(Json::as_i64).unwrap_or(0);
        any |= n > 0;
        out.push((w.to_string(), Value::Int(n)));
    }
    out.push(("contains-updates".into(), Value::Bool(any)));
    Value::Map(out)
}

/// A client's socket that counts its reads, for
/// plexaridb_bolt_socket_reads_total.
struct Counted<R> {
    inner: R,
    metrics: Arc<Metrics>,
}

impl<R: AsyncRead + Unpin> AsyncRead for Counted<R> {
    fn poll_read(
        mut self: std::pin::Pin<&mut Self>,
        cx: &mut std::task::Context<'_>,
        buf: &mut tokio::io::ReadBuf<'_>,
    ) -> std::task::Poll<std::io::Result<()>> {
        let before = buf.filled().len();
        let p = std::pin::Pin::new(&mut self.inner).poll_read(cx, buf);
        if matches!(p, std::task::Poll::Ready(Ok(()))) && buf.filled().len() > before {
            self.metrics.reads.fetch_add(1, Ordering::Relaxed);
        }
        p
    }
}

/// Overwrites `b` with zeros, so a credential it held is not left in freed
/// memory (black_box keeps the stores).
fn wipe(b: &mut [u8]) {
    b.fill(0);
    std::hint::black_box(b);
}

/// Overwrites a login message's credential once the login has used it.
fn wipe_credentials(fields: &mut [Value]) {
    for v in fields.iter_mut() {
        if let Value::Map(m) = v {
            for (k, x) in m.iter_mut() {
                if k == "credentials" {
                    if let Value::String(s) = x {
                        let mut b = std::mem::take(s).into_bytes();
                        wipe(&mut b);
                    }
                }
            }
        }
    }
}

/// Returns whether a message is one whose outcome decides whether the
/// client is logged in.
fn is_login(t: u8) -> bool {
    matches!(t, tag::HELLO | tag::LOGON | tag::LOGOFF)
}

/// Reads the client's messages into the queue: one read takes all the
/// socket holds (up to 64 KiB), however many messages that is.
async fn reader<R: AsyncRead + Unpin>(
    r: R,
    tx: mpsc::Sender<Event>,
    link: Arc<Link>,
    budget: Arc<Semaphore>,
    metrics: Arc<Metrics>,
) {
    let mut r = tokio::io::BufReader::with_capacity(64 << 10, Counted { inner: r, metrics: metrics.clone() });
    let mut seq = 0u64;
    let mut served = link.served_login.subscribe();
    loop {
        let max = if link.authenticated.load(Ordering::Relaxed) { wire::MAX_MESSAGE } else { wire::MAX_MESSAGE_BEFORE_AUTH };
        let bytes = match wire::read_message(&mut r, max).await {
            Ok(b) => b,
            Err(wire::ReadError::TooLarge(n)) => {
                return refuse_unread(&mut r, &tx, format!("message exceeds {n} byte limit")).await;
            }
            Err(_) => {
                // The client left: its running statement is cancelled, not
                // left to finish for no one.
                if link.executing.load(Ordering::SeqCst) {
                    if let Some(tok) = link.cancel.lock().unwrap().clone() {
                        let h = tokio::spawn(async move {
                            let _ = tok.cancel_query(crate::pgtls::connector()).await;
                        });
                        *link.cancel_sent.lock().unwrap() = Some(h);
                    }
                }
                let _ = tx.send(Event::Closed).await;
                return;
            }
        };
        let mut bytes = bytes;
        let mut d = Decoder::new(&bytes);
        let parsed = d.struct_header().and_then(|(t, n)| {
            let mut f = Vec::with_capacity(n.min(16));
            for _ in 0..n {
                f.push(d.value()?);
            }
            Ok((t, f))
        });
        // A login's bytes hold its credential, so they are wiped rather
        // than left in freed memory.
        if matches!(parsed, Ok((tag::HELLO | tag::LOGON, _))) {
            wipe(&mut bytes);
        }
        let (t, fields) = match parsed {
            Ok(x) if x.0 != 0 => x,
            Ok(_) => {
                return refuse_unread(&mut r, &tx, "a message with no tag".into()).await;
            }
            Err(e) => {
                return refuse_unread(&mut r, &tx, format!("a message that does not decode: {e}")).await;
            }
        };
        if t == tag::GOODBYE {
            let _ = tx.send(Event::Closed).await;
            return;
        }
        let Ok(permit) = budget.clone().acquire_many_owned(bytes.len().max(1).min(QUEUE_BYTES) as u32).await else {
            return;
        };
        if t == tag::RESET {
            link.reset_seq.store(seq, Ordering::SeqCst);
            if link.executing.load(Ordering::SeqCst) {
                if let Some(tok) = link.cancel.lock().unwrap().clone() {
                    let h = tokio::spawn(async move {
                        let _ = tok.cancel_query(crate::pgtls::connector()).await;
                    });
                    *link.cancel_sent.lock().unwrap() = Some(h);
                }
            }
        }
        if tx.send(Event::Msg(Incoming { seq, tag: t, fields, _budget: permit })).await.is_err() {
            return;
        }
        if is_login(t) {
            let this = seq;
            if served.wait_for(|v| *v > this).await.is_err() {
                return;
            }
        }
        seq += 1;
    }
}

/// Handles a message the connection will not serve: the session is told,
/// and the client's bytes behind it are read and dropped until the client
/// closes.
/// A socket closed with bytes unread sends a reset, and a reset can discard
/// at the client the replies sent before it (a refused login's FAILURE);
/// read to the end, the connection closes in order.  The session waits for
/// this at most LINGER, then ends it.
async fn refuse_unread<R: AsyncRead + Unpin>(r: &mut R, tx: &mpsc::Sender<Event>, why: String) {
    let _ = tx.send(Event::Malformed(why)).await;
    let mut sink = [0u8; 8192];
    while let Ok(n) = r.read(&mut sink).await {
        if n == 0 {
            break;
        }
    }
}

/// Serves one client from its first byte to its last.
pub async fn serve<S>(stream: S, peer: Peer, slot: Option<ConnSlot>, shared: Arc<Shared>)
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    let id = shared.next_id.fetch_add(1, Ordering::Relaxed);
    let deadline = tokio::time::Instant::now() + Duration::from_secs(shared.cfg.auth_timeout);
    let (mut rd, mut wr) = tokio::io::split(stream);

    // Read the handshake within the authentication deadline.
    let mut hs = [0u8; 20];
    if tokio::time::timeout_at(deadline, rd.read_exact(&mut hs)).await.map(|r| r.is_ok()) != Ok(true) {
        return;
    }
    if hs[..4] != wire::MAGIC {
        crate::error!("handshake: bad magic from {}", peer.text());
        return;
    }
    let mut props = [0u8; 16];
    props.copy_from_slice(&hs[4..]);
    let v = wire::negotiate(&props);
    if wr.write_all(&wire::handshake_reply(v)).await.is_err() {
        return;
    }
    let Some(v) = v else {
        crate::warn!("handshake: no compatible version found");
        return;
    };
    crate::info!("handshake: negotiated version {}.{}", v.major, v.minor);

    let link = Arc::new(Link {
        authenticated: AtomicBool::new(false),
        reset_seq: AtomicU64::new(u64::MAX),
        cancel: Mutex::new(None),
        executing: AtomicBool::new(false),
        cancel_sent: Mutex::new(None),
        served_login: watch::Sender::new(0),
    });
    let (tx, mut rx) = mpsc::channel(QUEUE_MESSAGES);
    let budget = Arc::new(Semaphore::new(QUEUE_BYTES));
    let mut reader_task = tokio::spawn(reader(rd, tx, link.clone(), budget, shared.metrics.clone()));

    let mut s = Session {
        shared: shared.clone(),
        link,
        out: Vec::new(),
        writer: wr,
        v,
        id,
        peer,
        slot,
        state: State::Authentication,
        hello_done: false,
        authenticated: false,
        failures: 0,
        backend: None,
        session_id: None,
        in_tx: false,
        begin_deferred: false,
        timeout_changed: false,
        current: None,
        pending: VecDeque::new(),
        next_qid: 0,
        deadline,
        last_read: Instant::now(),
        linger: false,
    };
    s.run(&mut rx).await;
    // Whatever way the session ended, what it queued is sent: an event
    // that ends it can arrive before the replies queued ahead of it were
    // flushed.  One LINGER bound covers this flush and the orderly close
    // below.
    let until = tokio::time::Instant::now() + LINGER;
    let _ = tokio::time::timeout_at(until, s.flush()).await;
    // The backend and the address's count go back before the close: a
    // connection closing in order holds its socket and its reader, nothing
    // another client waits for.
    s.finish().await;
    if s.linger {
        let _ = tokio::time::timeout_at(until, s.writer.shutdown()).await;
        let _ = tokio::time::timeout_at(until, &mut reader_task).await;
    }
    reader_task.abort();
}

impl<W: AsyncWrite + Unpin> Session<W> {
    async fn run(&mut self, rx: &mut mpsc::Receiver<Event>) {
        loop {
            let ev = if !self.authenticated {
                match tokio::time::timeout_at(self.deadline, rx.recv()).await {
                    Ok(e) => e,
                    Err(_) => {
                        crate::info!("fd={}: closing a connection not authenticated in time", self.id);
                        return;
                    }
                }
            } else {
                let idle = self.shared.cfg.client_idle_timeout;
                let ttl = self.shared.cfg.cursor_ttl;
                let has_results = self.current.is_some() || !self.pending.is_empty();
                let wait = match (idle, has_results && ttl > 0) {
                    (0, false) => None,
                    (0, true) => Some(ttl),
                    (i, true) => Some(i.min(ttl)),
                    (i, false) => Some(i),
                };
                match wait {
                    None => rx.recv().await,
                    Some(w) => match tokio::time::timeout(Duration::from_secs(w), rx.recv()).await {
                        Ok(e) => e,
                        Err(_) => {
                            if has_results && ttl > 0 && self.last_read.elapsed() >= Duration::from_secs(ttl) {
                                self.expire_results();
                            }
                            if idle > 0 && self.last_read.elapsed() >= Duration::from_secs(idle) {
                                crate::info!("fd={}: closing idle connection", self.id);
                                return;
                            }
                            continue;
                        }
                    },
                }
            };
            let flow = match ev {
                None | Some(Event::Closed) => return,
                Some(Event::Malformed(why)) => {
                    crate::error!("fd={}: {why}; closing", self.id);
                    self.linger = true;
                    return;
                }
                Some(Event::Msg(m)) => {
                    self.last_read = Instant::now();
                    let login = is_login(m.tag).then_some(m.seq);
                    let flow = self.dispatch(m).await;
                    if let Some(seq) = login {
                        self.link.served_login.send_replace(seq + 1);
                    }
                    flow
                }
            };
            if rx.is_empty() || self.out.len() >= FLUSH_AT || matches!(flow, Flow::Close) {
                if !self.flush().await {
                    return;
                }
            }
            if matches!(flow, Flow::Close) {
                // A refusal that ends the connection, such as too many
                // failed logins, leaves the client's bytes behind it unread.
                self.linger = true;
                return;
            }
        }
    }

    async fn flush(&mut self) -> bool {
        if self.out.is_empty() {
            return true;
        }
        let ok = self.writer.write_all(&self.out).await.is_ok() && self.writer.flush().await.is_ok();
        self.shared.metrics.writes.fetch_add(1, Ordering::Relaxed);
        self.out.clear();
        ok
    }

    fn send(&mut self, t: u8, fields: Vec<Value>) {
        let mut body = Vec::new();
        packstream::encode(&mut body, &Value::Struct(t, fields));
        wire::frame(&mut self.out, &body);
    }

    fn success(&mut self, m: Value) {
        self.send(tag::SUCCESS, vec![m]);
    }

    fn failure(&mut self, code: &str, msg: &str, pdb: Option<&str>) {
        let mut m = vec![("code", Value::str(code)), ("message", Value::str(msg))];
        if let Some(p) = pdb {
            m.push(("pdb_code", Value::str(p)));
        }
        self.send(tag::FAILURE, vec![meta(m)]);
    }

    fn fail(&mut self, code: &str, msg: &str) -> Flow {
        self.failure(code, msg, None);
        self.state = State::Failed;
        Flow::Go
    }

    fn ready_state(&self) -> State {
        if self.in_tx { State::TxReady } else { State::Ready }
    }

    fn clear_results(&mut self) {
        self.current = None;
        self.pending.clear();
    }

    /// Drops results left unread past the cursor time-to-live (TTL); the
    /// client is not told.
    fn expire_results(&mut self) {
        crate::info!("fd={}: expiring idle cursor results", self.id);
        self.clear_results();
        if matches!(self.state, State::Streaming | State::TxStreaming) {
            self.state = self.ready_state();
        }
    }

    async fn dispatch(&mut self, m: Incoming) -> Flow {
        // A RESET queued behind this request means it is answered IGNORED
        // without being served.
        let reset = self.link.reset_seq.load(Ordering::SeqCst);
        if m.tag != tag::RESET && reset != u64::MAX && m.seq < reset {
            self.send(tag::IGNORED, vec![]);
            return Flow::Go;
        }
        if m.tag == tag::RESET {
            if self.link.reset_seq.load(Ordering::SeqCst) == m.seq {
                self.link.reset_seq.store(u64::MAX, Ordering::SeqCst);
            }
            return self.reset().await;
        }
        // Before a login succeeds, only a login message is served; anything
        // else closes the connection.
        if !self.authenticated && m.tag != tag::HELLO && m.tag != tag::LOGON {
            self.failure(UNAUTHORIZED, "Authentication is required before any request", None);
            return Flow::Close;
        }
        if self.state == State::Failed {
            self.send(tag::IGNORED, vec![]);
            return Flow::Go;
        }
        let mut f = m.fields;
        match (self.state, m.tag) {
            (State::Authentication, tag::HELLO) if !self.hello_done => {
                let flow = self.hello(&f).await;
                wipe_credentials(&mut f);
                flow
            }
            (State::Authentication, tag::LOGON) if self.hello_done && self.v.split_logon() => {
                let flow = self.logon(&f).await;
                wipe_credentials(&mut f);
                flow
            }
            (State::Authentication, t) => {
                crate::error!("fd={}: expected HELLO/LOGON, got 0x{t:02X}", self.id);
                Flow::Close
            }
            (State::Ready, tag::RUN) | (State::TxReady, tag::RUN) | (State::Streaming, tag::RUN) | (State::TxStreaming, tag::RUN) => {
                self.run_statement(&f).await
            }
            (State::Ready, tag::BEGIN) => self.begin(&f).await,
            (State::Ready, tag::ROUTE) => self.route(),
            (State::Ready, tag::LOGON) => {
                let flow = self.logon(&f).await;
                wipe_credentials(&mut f);
                flow
            }
            (State::Ready, tag::LOGOFF) if self.v.split_logon() => self.logoff().await,
            (State::Ready, tag::TELEMETRY) | (State::TxReady, tag::TELEMETRY) if self.v.v5() => {
                self.success(meta(vec![]));
                Flow::Go
            }
            (State::Streaming | State::TxStreaming, tag::PULL) => self.pull(&f, true),
            (State::Streaming | State::TxStreaming, tag::DISCARD) => self.pull(&f, false),
            (State::TxReady, tag::COMMIT) => self.end_tx(true).await,
            (State::TxReady, tag::ROLLBACK) => self.end_tx(false).await,
            (State::Ready, _) => self.fail(INVALID, "Unexpected message in READY state"),
            (State::Streaming, _) => self.fail(INVALID, "Expected PULL, DISCARD, or RUN in STREAMING state"),
            (State::TxReady, _) => self.fail(INVALID, "Unexpected message in TX_READY state"),
            (State::TxStreaming, _) => self.fail(INVALID, "Expected PULL, DISCARD, or RUN in TX_STREAMING state"),
            (State::Failed, _) => unreachable!(),
        }
    }

    fn server_meta(&self, hints: bool) -> Value {
        let mut m = vec![("server", Value::str(SERVER_AGENT)), ("connection_id", Value::str(format!("bolt-{}", self.id)))];
        if hints {
            let st = self.shared.cfg.statement_timeout;
            let h = if st > 0 {
                meta(vec![("connection.recv_timeout_seconds", Value::Int(st as i64 + 60))])
            } else {
                meta(vec![])
            };
            m.push(("hints", h));
        }
        meta(m)
    }

    async fn hello(&mut self, f: &[Value]) -> Flow {
        let empty = Value::Map(vec![]);
        let extra = f.first().unwrap_or(&empty);
        let ua = extra.get("user_agent").and_then(Value::as_str).unwrap_or("");
        crate::info!("HELLO: user_agent={}", crate::log::sanitize(ua));
        if self.v.split_logon() {
            self.hello_done = true;
            let m = self.server_meta(true);
            self.success(m);
            return Flow::Go;
        }
        match self.login(extra).await {
            Ok(()) => {
                let m = self.server_meta(false);
                self.success(m);
                self.state = State::Ready;
                Flow::Go
            }
            Err(flow) => flow,
        }
    }

    async fn logon(&mut self, f: &[Value]) -> Flow {
        let empty = Value::Map(vec![]);
        let auth = f.first().unwrap_or(&empty);
        // A new login starts from nothing the last one held.
        self.authenticated = false;
        if let Some(slot) = self.slot.as_mut() {
            slot.logged_off();
        }
        self.link.authenticated.store(false, Ordering::Relaxed);
        self.clear_results();
        self.next_qid = 0;
        if let Some(b) = self.backend.as_ref() {
            if !pool::role_reset(b.client()).await {
                crate::warn!("fd={}: the role could not be reset; closing", self.id);
                return Flow::Close;
            }
        }
        match self.login(auth).await {
            Ok(()) => {
                self.success(meta(vec![]));
                self.state = State::Ready;
                Flow::Go
            }
            Err(flow) => flow,
        }
    }

    async fn logoff(&mut self) -> Flow {
        self.forget().await;
        if let Some(b) = self.backend.take() {
            self.shared.pool.release(b).await;
        }
        self.authenticated = false;
        if let Some(slot) = self.slot.as_mut() {
            slot.logged_off();
        }
        self.link.authenticated.store(false, Ordering::Relaxed);
        self.clear_results();
        self.next_qid = 0;
        self.in_tx = false;
        self.begin_deferred = false;
        self.deadline = tokio::time::Instant::now() + Duration::from_secs(self.shared.cfg.auth_timeout);
        self.success(meta(vec![]));
        self.state = State::Authentication;
        Flow::Go
    }

    /// Proves the login's credential, takes a PostgreSQL connection, and runs
    /// as the role the credential proves.  On a refusal it sends the FAILURE,
    /// and for a refused credential it also sets the state to FAILED; the
    /// returned Flow says whether the connection stays.
    async fn login(&mut self, auth: &Value) -> Result<(), Flow> {
        let shared = self.shared.clone();
        let scheme = auth.get("scheme").and_then(Value::as_str).unwrap_or("none").to_string();
        let principal = auth.get("principal").and_then(Value::as_str).unwrap_or("").to_string();
        let refuse = |s: &mut Self, why: &str, client_msg: &str| -> Flow {
            crate::warn!(
                "authentication failed for unverified principal='{}' scheme='{}' (fd={}, ip={}): {why}",
                crate::log::sanitize(&principal), crate::log::sanitize(&scheme), s.id, s.peer.text()
            );
            if let Some(ip) = s.peer.ip() {
                shared.limits.login_failed(ip);
            }
            s.failures += 1;
            s.failure(UNAUTHORIZED, client_msg, None);
            s.state = State::Failed;
            if s.failures >= MAX_LOGIN_FAILURES { Flow::Close } else { Flow::Go }
        };
        if let Some(ip) = self.peer.ip() {
            if !shared.limits.login_allowed(ip) {
                return Err(refuse(self, "too many failed logins from this address", "Too many failed logins. Wait before trying again."));
            }
        }
        let role = if shared.auth.configured() {
            match shared.auth.verify(auth, now_secs()) {
                Ok(r) => Some(r),
                Err(Refusal::NoneScheme) => {
                    return Err(refuse(self, "the none scheme", "Authentication is required. The 'none' scheme is not permitted when the server has authentication enabled."));
                }
                Err(Refusal::UnknownScheme) => {
                    return Err(refuse(self, "unknown scheme", "Authentication failed. Supported schemes: basic, bearer."));
                }
                Err(Refusal::Expired) => return Err(refuse(self, "the token has expired or is not yet valid", "Invalid credentials.")),
                Err(Refusal::Invalid) => return Err(refuse(self, "invalid credentials", "Invalid credentials.")),
            }
        } else {
            None
        };
        if self.backend.is_none() {
            match shared.pool.checkout().await {
                Ok(Some(b)) => self.backend = Some(b),
                Ok(None) => {
                    crate::warn!("pool: exhausted");
                    self.failure("Neo.TransientError.General.DatabaseUnavailable", "No database connection is free; retry later.", None);
                    return Err(Flow::Close);
                }
                Err(e) => {
                    crate::error!("pool: could not connect: {e}");
                    self.failure("Neo.TransientError.General.DatabaseUnavailable", "The database cannot be reached; retry later.", None);
                    return Err(Flow::Close);
                }
            }
            *self.link.cancel.lock().unwrap() = Some(self.backend.as_ref().unwrap().client().cancel_token());
        }
        self.register().await;
        if let Some(role) = role {
            let r = pool::role_switch(self.backend.as_ref().unwrap().client(), &role).await;
            match r {
                Ok(()) => crate::info!("auth: fd={} runs as its credential's role", self.id),
                Err(SwitchError::Refused(why)) => {
                    crate::warn!("auth: the credential's role was refused (fd={}): {why}", self.id);
                    return Err(refuse(self, "the role cannot serve", "The role this credential proves cannot serve a session."));
                }
                Err(SwitchError::Unsafe(why)) => {
                    crate::warn!("auth: the credential's role was refused and the session could not be reset (fd={}): {why}", self.id);
                    self.failure(UNAUTHORIZED, "The role this credential proves cannot serve a session.", None);
                    self.backend = None; // closes
                    return Err(Flow::Close);
                }
            }
        }
        if let Some(slot) = self.slot.as_mut() {
            slot.authenticated();
        }
        self.authenticated = true;
        self.link.authenticated.store(true, Ordering::Relaxed);
        self.failures = 0;
        Ok(())
    }

    /// Registers the session in the extension's session registry, running
    /// as the pool's login role.  The registry is optional: when it is
    /// missing or not granted, sessions go unregistered.
    async fn register(&mut self) {
        if self.session_id.is_some() {
            return;
        }
        let nanos = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_nanos()).unwrap_or(0);
        let sid = format!("bolt-{}-{}", self.id, nanos);
        let ip = self.peer.text();
        let empty = String::new();
        let r = self
            .backend
            .as_ref()
            .unwrap()
            .client()
            .query_typed(&self.shared.sql.session_connect, &[(&sid, Type::TEXT), (&ip, Type::TEXT), (&empty, Type::TEXT)])
            .await;
        match r {
            Ok(_) => self.session_id = Some(sid),
            Err(e) => {
                // The registry is not installed or not granted.  The
                // start-up check already warned, so this logs it once, at
                // debug level.
                let missing = e.as_db_error().map(|d| matches!(d.code().code(), "42883" | "42501" | "3F000")).unwrap_or(false);
                if missing {
                    if !self.shared.registry_missing_logged.swap(true, Ordering::Relaxed) {
                        crate::debug!("the session registry is not installed; sessions go unregistered");
                    }
                } else {
                    crate::warn!("fd={}: session registration failed: {}", self.id, map_error(&e).1);
                }
            }
        }
    }

    async fn forget(&mut self) {
        let (Some(sid), Some(b)) = (self.session_id.take(), self.backend.as_ref()) else { return };
        if !pool::role_reset(b.client()).await {
            return;
        }
        if let Err(e) = b.client().query_typed(&self.shared.sql.session_forget, &[(&sid, Type::TEXT)]).await {
            crate::warn!("fd={}: session forget failed: {}", self.id, map_error(&e).1);
        }
    }

    fn route(&mut self) -> Flow {
        let adv = Value::str(self.shared.cfg.advertised_address.clone());
        let mut reads = vec![adv.clone()];
        reads.extend(self.shared.cfg.read_addresses.iter().map(|a| Value::str(a.clone())));
        let server = |role: &str, addrs: Vec<Value>| meta(vec![("role", Value::str(role)), ("addresses", Value::List(addrs))]);
        let rt = meta(vec![
            ("ttl", Value::Int(300)),
            ("servers", Value::List(vec![
                server("WRITE", vec![adv.clone()]),
                server("READ", reads),
                server("ROUTE", vec![adv]),
            ])),
        ]);
        self.success(meta(vec![("rt", rt)]));
        Flow::Go
    }

    fn tx_timeout_ms(extra: Option<&Value>) -> Option<i64> {
        extra.and_then(|e| e.get("tx_timeout")).and_then(Value::as_int).filter(|t| *t > 0)
    }

    /// Runs one of the fixed statements (sql::BEGIN, COMMIT, ROLLBACK).
    async fn simple(&self, statement: &'static str) -> Result<(), tokio_postgres::Error> {
        self.backend.as_ref().unwrap().client().batch_execute(statement).await
    }

    /// Sets the statement timeout, as a bound parameter, for the transaction
    /// (`local`) or for the session.
    async fn set_timeout(&self, ms: i64, local: bool) -> Result<(), tokio_postgres::Error> {
        let text = ms.to_string();
        let c = self.backend.as_ref().unwrap().client();
        let r = if local {
            c.query_typed(crate::sql::SET_TIMEOUT_LOCAL, &[(&text, Type::TEXT)]).await
        } else {
            c.query_typed(crate::sql::SET_TIMEOUT, &[(&text, Type::TEXT)]).await
        };
        r.map(|_| ())
    }

    fn default_timeout_ms(&self) -> i64 {
        self.shared.cfg.statement_timeout as i64 * 1000
    }

    async fn begin(&mut self, f: &[Value]) -> Flow {
        let timeout = Self::tx_timeout_ms(f.first());
        if self.shared.cfg.eager_begin || timeout.is_some() {
            let mut r = self.simple(crate::sql::BEGIN).await;
            if let (Ok(()), Some(ms)) = (&r, timeout) {
                r = self.set_timeout(ms, true).await;
            }
            if let Err(e) = r {
                return self.fail("Neo.DatabaseError.Transaction.TransactionStartFailed", &map_error(&e).1);
            }
            self.begin_deferred = false;
        } else {
            self.begin_deferred = true;
        }
        self.in_tx = true;
        self.success(meta(vec![]));
        self.state = State::TxReady;
        Flow::Go
    }

    async fn end_tx(&mut self, commit: bool) -> Flow {
        let deferred = self.begin_deferred;
        self.begin_deferred = false;
        self.in_tx = false;
        self.clear_results();
        if !deferred {
            if let Err(e) = self.simple(if commit { crate::sql::COMMIT } else { crate::sql::ROLLBACK }).await {
                let code = if commit {
                    "Neo.DatabaseError.Transaction.TransactionCommitFailed"
                } else {
                    "Neo.DatabaseError.Transaction.TransactionRollbackFailed"
                };
                let msg = map_error(&e).1;
                self.failure(code, &msg, None);
                self.state = State::Failed;
                return if self.backend.as_ref().unwrap().client().is_closed() { Flow::Close } else { Flow::Go };
            }
        }
        self.success(meta(vec![]));
        self.state = State::Ready;
        Flow::Go
    }

    async fn reset(&mut self) -> Flow {
        let sent = self.link.cancel_sent.lock().unwrap().take();
        if let Some(h) = sent {
            let _ = h.await;
        }
        self.clear_results();
        self.next_qid = 0;
        self.in_tx = false;
        self.begin_deferred = false;
        if let Some(b) = self.backend.as_ref() {
            let c = b.client();
            let mut ok = !c.is_closed() && c.batch_execute(crate::sql::ROLLBACK).await.is_ok();
            if ok && self.timeout_changed {
                ok = self.set_timeout(self.default_timeout_ms(), false).await.is_ok();
                self.timeout_changed = false;
            }
            if !ok {
                self.failure(UNKNOWN, "Failed to reset transaction state", None);
                return Flow::Close;
            }
        }
        self.success(meta(vec![]));
        self.state = if self.authenticated { State::Ready } else { State::Authentication };
        Flow::Go
    }

    async fn run_statement(&mut self, f: &[Value]) -> Flow {
        let Some(query) = f.first().and_then(Value::as_str).map(String::from) else {
            self.failure(INVALID, "Failed to decode query string", None);
            return Flow::Close;
        };
        if let Some(ip) = self.peer.ip() {
            if !self.shared.limits.statement(ip) {
                let rate = self.shared.cfg.rate_limit;
                return self.fail(
                    "Neo.TransientError.Request.ResourceExhaustion",
                    &format!("This client is over its rate limit of {rate} statements a second; retry after a short wait."),
                );
            }
        }
        let params = f.get(1).cloned().unwrap_or(Value::Map(vec![]));
        let params = match &params {
            Value::Map(m) if m.is_empty() => None,
            p => match self.shared.packed.then(|| values::params_packed(p)).flatten() {
                Some(b) => {
                    self.shared.metrics.params_packed.fetch_add(1, Ordering::Relaxed);
                    Some(Params::Packed(b))
                }
                None => match values::params_to_json(p) {
                    Ok(j) => {
                        self.shared.metrics.params_json.fetch_add(1, Ordering::Relaxed);
                        Some(Params::Json(j))
                    }
                    Err(why) => return self.fail("Neo.ClientError.Statement.TypeError", why),
                },
            },
        };
        let timeout = Self::tx_timeout_ms(f.get(2));
        // A deferred BEGIN is pipelined with the statement, in one round
        // trip.  When a timeout must be set between them, the BEGIN goes
        // first on its own.
        let begin_with = self.in_tx && self.begin_deferred && timeout.is_none();
        if self.in_tx && self.begin_deferred && !begin_with {
            if let Err(e) = self.simple(crate::sql::BEGIN).await {
                return self.fail("Neo.DatabaseError.Transaction.TransactionStartFailed", &map_error(&e).1);
            }
            self.begin_deferred = false;
        }
        if let Some(ms) = timeout {
            if !self.in_tx {
                self.timeout_changed = true;
            }
            if let Err(e) = self.set_timeout(ms, self.in_tx).await {
                let (c, m, p) = map_error(&e);
                self.failure(&c, &m, p.as_deref());
                self.state = State::Failed;
                return Flow::Go;
            }
        }
        let started = Instant::now();
        let client = self.backend.as_ref().unwrap().client();
        self.link.executing.store(true, Ordering::SeqCst);
        let statement = async {
            match &params {
                None => client.query_typed(&self.shared.sql.cypher, &[(&query, Type::TEXT)]).await,
                Some(Params::Json(p)) => client.query_typed(&self.shared.sql.cypher_params, &[(&query, Type::TEXT), (p, Type::TEXT)]).await,
                Some(Params::Packed(b)) => client.query_typed(&self.shared.sql.cypher_packed, &[(&query, Type::TEXT), (b, Type::BYTEA)]).await,
            }
        };
        let (began, r) = if begin_with {
            // join! polls the BEGIN first, so it is sent first.
            let (b, r) = tokio::join!(client.batch_execute(crate::sql::BEGIN), statement);
            (Some(b), r)
        } else {
            (None, statement.await)
        };
        self.link.executing.store(false, Ordering::SeqCst);
        if let Some(b) = began {
            if let Err(e) = b {
                return self.fail("Neo.DatabaseError.Transaction.TransactionStartFailed", &map_error(&e).1);
            }
            self.begin_deferred = false;
        }
        if !self.in_tx && self.timeout_changed && self.set_timeout(self.default_timeout_ms(), false).await.is_ok() {
            self.timeout_changed = false;
        }
        let ms = started.elapsed().as_secs_f64() * 1000.0;
        let threshold = self.shared.cfg.slow_log_threshold_ms;
        if threshold > 0 && ms >= threshold as f64 {
            let q = if self.shared.cfg.slow_log_no_query { String::new() } else { format!(" query={}", crate::log::sanitize(&query)) };
            crate::warn!("SLOW_QUERY: {ms:.1} ms (threshold={threshold} ms) client={} fd={}{q}", self.peer.text(), self.id);
        }
        let rows = match r {
            Ok(rows) => rows,
            Err(e) => {
                self.shared.metrics.op(OP_BOLT, false, ms);
                let (c, m, p) = map_error(&e);
                crate::error!("RUN failed [{}]: {}", e.as_db_error().map(|d| d.code().code()).unwrap_or("?"), m);
                self.failure(&c, &m, p.as_deref());
                self.state = State::Failed;
                return Flow::Go;
            }
        };
        self.shared.metrics.op(OP_BOLT, true, ms);
        let mut texts: Vec<String> = Vec::with_capacity(rows.len());
        for r in &rows {
            match r.try_get::<_, Option<JsonText>>(0) {
                Ok(t) => texts.push(t.map(|t| t.0).unwrap_or_else(|| "null".into())),
                Err(e) => return self.fail(UNKNOWN, &format!("The engine's row could not be read: {e}")),
            }
        }
        let bytes: u64 = texts.iter().map(|t| t.len() as u64).sum();
        if bytes > self.shared.cfg.max_result_bytes {
            return self.fail(
                "Neo.TransientError.General.MemoryPoolOutOfMemoryError",
                "The result is larger than this server buffers for one statement (--max-result-bytes).",
            );
        }
        let mut stats = None;
        if texts.last().is_some_and(|t| t.contains("\"_mutation_stats\"")) {
            // The last row holds the engine's write counters, at its top
            // level beside the `_mutation_stats` marker.
            match row_json(&texts.pop().unwrap()) {
                Ok(s) => stats = Some(s),
                Err(e) => return self.fail(UNKNOWN, &format!("{UNREADABLE_ROW}: {}", e.0)),
            }
        }
        let fields = match texts.first().map(|t| row_json(t)) {
            Some(Ok(first)) => fields_of(&[first]),
            Some(Err(e)) => return self.fail(UNKNOWN, &format!("{UNREADABLE_ROW}: {}", e.0)),
            None => vec![],
        };
        let rows = texts;
        let qid = self.next_qid;
        self.next_qid += 1;
        let result = QueryResult { qid, fields: fields.clone(), rows, pos: 0, stats };
        if let Some(prev) = self.current.take() {
            if self.pending.len() >= MAX_PENDING_RESULTS {
                return self.fail(INVALID, "Too many open results: pull or discard one before running another statement.");
            }
            self.pending.push_back(prev);
        }
        self.current = Some(result);
        self.success(meta(vec![
            ("fields", Value::List(fields.into_iter().map(Value::String).collect())),
            ("qid", Value::Int(qid)),
        ]));
        self.state = if self.in_tx { State::TxStreaming } else { State::Streaming };
        Flow::Go
    }

    fn pull(&mut self, f: &[Value], records: bool) -> Flow {
        let extra = f.first();
        let n = extra.and_then(|e| e.get("n")).and_then(Value::as_int).unwrap_or(-1);
        let qid = extra.and_then(|e| e.get("qid")).and_then(Value::as_int).unwrap_or(-1);
        let what = if records { "PULL" } else { "DISCARD" };
        if qid >= 0 && self.current.as_ref().map(|r| r.qid) != Some(qid) {
            match self.pending.iter().position(|r| r.qid == qid) {
                Some(i) => {
                    let r = self.pending.remove(i).unwrap();
                    if let Some(c) = self.current.take() {
                        self.pending.push_front(c);
                    }
                    self.current = Some(r);
                }
                None => return self.fail(INVALID, &format!("Unknown query ID in {what}")),
            }
        }
        let Some(mut r) = self.current.take() else {
            return self.fail(INVALID, if records { "No result to pull from" } else { "No result to discard" });
        };
        let total = r.rows.len();
        let take = if n < 0 { total - r.pos } else { (n as usize).min(total - r.pos) };
        if records {
            let enc = Encoder { v5: self.v.v5() };
            let mut body = Vec::with_capacity(256);
            for i in r.pos..r.pos + take {
                body.clear();
                if let Err(e) = write_record_text(&mut body, &r.rows[i], &r.fields, &enc) {
                    return self.fail(UNKNOWN, &format!("{UNREADABLE_ROW}: {}", e.0));
                }
                wire::frame(&mut self.out, &body);
            }
        }
        r.pos += take;
        if r.pos < total {
            let qid = r.qid;
            self.current = Some(r);
            self.success(meta(vec![("has_more", Value::Bool(true)), ("qid", Value::Int(qid))]));
            return Flow::Go;
        }
        let mut m = vec![
            ("type", Value::str(if r.stats.is_some() { "w" } else { "r" })),
            ("t_last", Value::Int(0)),
        ];
        if let Some(s) = &r.stats {
            m.push(("stats", stats_map(s)));
        }
        self.success(meta(m));
        self.current = self.pending.pop_front();
        self.state = if self.current.is_some() {
            if self.in_tx { State::TxStreaming } else { State::Streaming }
        } else {
            self.ready_state()
        };
        Flow::Go
    }

    /// Ends the connection: waits for a cancel request in flight, releases
    /// the address's connection count, rolls back an open or failed
    /// transaction, and returns the backend to the pool, reset, or closes
    /// it.
    async fn finish(&mut self) {
        let sent = self.link.cancel_sent.lock().unwrap().take();
        if let Some(h) = sent {
            let _ = h.await;
        }
        self.slot = None;
        let Some(b) = self.backend.as_ref() else { return };
        let c = b.client();
        if self.in_tx || self.state == State::Failed {
            if c.batch_execute(crate::sql::ROLLBACK).await.is_ok() {
                crate::info!("fd={}: implicit ROLLBACK on disconnect", self.id);
            }
        }
        self.forget().await;
        if let Some(b) = self.backend.take() {
            self.shared.pool.release(b).await;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fields_follow_the_engines_order() {
        let rows = vec![json::parse(r#"{"b": 1, "a": 2, "": ["a", "b"]}"#).unwrap()];
        assert_eq!(fields_of(&rows), vec!["a", "b"]);
        let rows = vec![json::parse(r#"{"b": 1, "a": 2}"#).unwrap()];
        assert_eq!(fields_of(&rows), vec!["b", "a"]);
        assert_eq!(fields_of(&[Json::Number("1".into())]), vec!["result"]);
        assert!(fields_of(&[]).is_empty());
        let enc = Encoder { v5: true };
        let mut out = Vec::new();
        write_record(&mut out, &rows[0], &["a".into(), "zz".into()], &enc);
        let mut want = Vec::new();
        packstream::encode(&mut want, &Value::Struct(tag::RECORD, vec![Value::List(vec![Value::Int(2), Value::Null])]));
        assert_eq!(out, want);
        for text in [
            r#"{"b": 1, "a": 2, "": ["a", "b"]}"#,
            r#"{"": ["n"], "n": {"_id": 4, "_labels": ["L"], "p": [1, "x"]}}"#,
            r#"null"#,
            r#"[1, 2]"#,
            r#"{"a": 1, "zz": "q\"r"}"#,
            r#"{"": ["n", "l"], "n": NaN, "l": [Infinity, -Infinity, 1.5]}"#,
        ] {
            let fields = fields_of(&[row_json(text).unwrap()]);
            let mut a = Vec::new();
            write_record(&mut a, &row_json(text).unwrap(), &fields, &enc);
            let mut b = Vec::new();
            write_record_text(&mut b, text, &fields, &enc).unwrap();
            assert_eq!(a, b, "{text}");
        }
        // A NaN row's values are floats in their own columns, not the row's text.
        let text = r#"{"": ["n", "i"], "n": NaN, "i": -Infinity}"#;
        let mut out = Vec::new();
        write_record_text(&mut out, text, &fields_of(&[row_json(text).unwrap()]), &enc).unwrap();
        let mut want = Vec::new();
        packstream::encode(&mut want, &Value::Struct(tag::RECORD, vec![Value::List(vec![
            Value::Float(f64::NAN), Value::Float(f64::NEG_INFINITY)])]));
        assert_eq!(out, want);
        // Text no reader takes is an error, not a string column.
        assert!(row_json("not json").is_err());
        assert!(write_record_text(&mut Vec::new(), "not json", &["result".into()], &enc).is_err());
    }

    #[test]
    fn stats_carry_every_counter() {
        let s = stats_map(&json::parse(r#"{"nodes_created": 2}"#).unwrap());
        assert_eq!(s.get("nodes-created"), Some(&Value::Int(2)));
        assert_eq!(s.get("labels-removed"), Some(&Value::Int(0)));
        assert_eq!(s.get("contains-updates"), Some(&Value::Bool(true)));
    }
}
