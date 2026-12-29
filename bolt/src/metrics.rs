// Copyright (c) The PlexariDB Authors
//
// This file is part of PlexariDB and is licensed under
// the Apache License 2.0. See LICENSE and NOTICE in the repository root.
//
// SPDX-License-Identifier: Apache-2.0

//! The metrics port.  It answers GET /health and GET /metrics, one request
//! per connection, and nothing else.  It reads no graph data; the one value
//! it takes from the database, the plan cache's counters, is read on a
//! timer, not when a scraper asks.

use std::sync::atomic::{AtomicI64, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use tokio::io::{AsyncRead, AsyncReadExt, AsyncWrite, AsyncWriteExt};

use crate::pool::Pool;

pub const VERSION: &str = env!("CARGO_PKG_VERSION");
const MAX_REQUEST: usize = 64 * 1024;
const BOUNDS: [f64; 11] = [1.0, 5.0, 10.0, 25.0, 50.0, 100.0, 250.0, 500.0, 1000.0, 5000.0, 10000.0];
pub const OP_NAMES: [&str; 3] = ["cypher", "algorithm", "bolt"];
pub const OP_BOLT: usize = 2;

#[derive(Default)]
struct Op {
    success: u64,
    errors: u64,
    buckets: [u64; 11],
    count: u64,
    sum_ms: f64,
}

#[derive(Default, Clone)]
pub struct PlanCache {
    hits: i64,
    misses: i64,
    entries: i64,
    hit_rate: f64,
    stale: i64,
    lru: i64,
    mem: i64,
    max_kb: i64,
}

pub struct Metrics {
    start: SystemTime,
    started: Instant,
    pub db: String,
    pub bolt_active: AtomicI64,
    pub http_active: AtomicI64,
    pub bolt_total: AtomicU64,
    pub http_total: AtomicU64,
    pub errors: AtomicU64,
    pub reads: AtomicU64,
    pub writes: AtomicU64,
    /// Count the statements whose parameters went to PostgreSQL in the
    /// packed form, and those that went as JSON text.
    pub params_packed: AtomicU64,
    pub params_json: AtomicU64,
    ops: Mutex<[Op; 3]>,
    plan_cache: Mutex<Option<PlanCache>>,
    /// The default-graph departure marker as the plan cache's last answer
    /// carried it; None until read, or when it could not be read.
    default_graph_partial: Mutex<Option<bool>>,
}

fn escape_label(s: &str) -> String {
    s.replace('\\', "\\\\").replace('"', "\\\"").replace('\n', "\\n")
}

/// Returns the database a connection string names, as the client library
/// reads it, for the metrics' `database` label, or "unknown" when it names
/// none.
pub fn database_label(connstr: &str) -> String {
    let config = crate::pgtls::split(connstr).rest.parse::<tokio_postgres::Config>();
    config.ok().and_then(|c| c.get_dbname().map(String::from)).unwrap_or_else(|| "unknown".into())
}

impl Metrics {
    pub fn new(db: String) -> Arc<Metrics> {
        Arc::new(Metrics {
            start: SystemTime::now(),
            started: Instant::now(),
            db: escape_label(&db),
            bolt_active: AtomicI64::new(0),
            http_active: AtomicI64::new(0),
            bolt_total: AtomicU64::new(0),
            http_total: AtomicU64::new(0),
            errors: AtomicU64::new(0),
            reads: AtomicU64::new(0),
            writes: AtomicU64::new(0),
            params_packed: AtomicU64::new(0),
            params_json: AtomicU64::new(0),
            ops: Mutex::new(Default::default()),
            plan_cache: Mutex::new(None),
            default_graph_partial: Mutex::new(None),
        })
    }

    /// Records one operation's outcome and its time in milliseconds.
    pub fn op(&self, op: usize, ok: bool, ms: f64) {
        let mut ops = self.ops.lock().unwrap();
        let m = &mut ops[op];
        if ok {
            m.success += 1;
        } else {
            m.errors += 1;
        }
        m.count += 1;
        m.sum_ms += ms;
        for (i, b) in BOUNDS.iter().enumerate() {
            if ms <= *b {
                m.buckets[i] += 1;
            }
        }
    }

    pub fn set_plan_cache(&self, json_text: &str) {
        let j = crate::json::parse(json_text).ok();
        let int = |k: &str| j.as_ref().and_then(|j| j.get(k)).and_then(crate::json::Json::as_i64).unwrap_or(0);
        let hit_rate = j
            .as_ref()
            .and_then(|j| j.get("hit_rate"))
            .and_then(|v| if let crate::json::Json::Number(n) = v { n.parse().ok() } else { None })
            .unwrap_or(0.0);
        // The departure marker rides in the same answer: a boolean, absent
        // (or null) when the database could not say.
        *self.default_graph_partial.lock().unwrap() = match j.as_ref().and_then(|j| j.get("default_graph_partial")) {
            Some(crate::json::Json::Bool(b)) => Some(*b),
            _ => None,
        };
        *self.plan_cache.lock().unwrap() = j.as_ref().map(|_| PlanCache {
            hits: int("hits"),
            misses: int("misses"),
            entries: int("entries"),
            hit_rate,
            stale: int("stale_evictions"),
            lru: int("lru_evictions"),
            mem: int("total_memory_bytes"),
            max_kb: int("max_memory_kb"),
        });
    }

    pub fn health(&self, pool: &Pool) -> (u16, String) {
        let (total, idle) = pool.counts();
        let degraded = idle == 0 && total >= pool.max;
        let body = format!(
            "{{\"status\":\"{}\",\"uptime_seconds\":{},\"version\":\"{}\",\"connections\":{{\"bolt\":{},\"http\":{}}},\"pool\":{{\"total\":{},\"idle\":{},\"max\":{},\"checkouts\":{}}}}}",
            if degraded { "degraded" } else { "ok" },
            self.started.elapsed().as_secs(),
            VERSION,
            self.bolt_active.load(Ordering::Relaxed),
            self.http_active.load(Ordering::Relaxed),
            total,
            idle,
            pool.max,
            pool.stats.checkouts.load(Ordering::Relaxed),
        );
        (if degraded { 503 } else { 200 }, body)
    }

    pub fn render(&self, pool: &Pool, openmetrics: bool) -> String {
        let db = &self.db;
        let mut s = String::new();
        let mut metric = |name: &str, help: &str, kind: &str, lines: Vec<String>| {
            s += &format!("# HELP {name} {help}\n# TYPE {name} {kind}\n");
            for l in lines {
                s += &l;
                s.push('\n');
            }
        };
        let start = self.start.duration_since(UNIX_EPOCH).map(|d| d.as_secs()).unwrap_or(0);
        let (rss, fds) = process_stats();
        let (total, idle) = pool.counts();
        metric("plexaridb_build_info", "PlexariDB version and build information.", "gauge",
               vec![format!("plexaridb_build_info{{version=\"{VERSION}\",database=\"{db}\"}} 1")]);
        metric("process_start_time_seconds", "Start time of the process since unix epoch in seconds.", "gauge",
               vec![format!("process_start_time_seconds {start}")]);
        metric("process_resident_memory_bytes", "Resident memory size in bytes.", "gauge",
               vec![format!("process_resident_memory_bytes {rss}")]);
        metric("process_open_fds", "Number of open file descriptors.", "gauge", vec![format!("process_open_fds {fds}")]);
        metric("plexaridb_up", "Whether the server is up (1=up).", "gauge", vec!["plexaridb_up 1".into()]);
        metric("plexaridb_uptime_seconds", "Server uptime in seconds.", "gauge",
               vec![format!("plexaridb_uptime_seconds {}", self.started.elapsed().as_secs())]);
        metric("plexaridb_connections_active", "Current active connections by type.", "gauge", vec![
            format!("plexaridb_connections_active{{type=\"bolt\",database=\"{db}\"}} {}", self.bolt_active.load(Ordering::Relaxed)),
            format!("plexaridb_connections_active{{type=\"http\",database=\"{db}\"}} {}", self.http_active.load(Ordering::Relaxed)),
        ]);
        metric("plexaridb_pool_total", "Current total pool connections.", "gauge", vec![format!("plexaridb_pool_total{{database=\"{db}\"}} {total}")]);
        metric("plexaridb_pool_idle", "Current idle pool connections.", "gauge", vec![format!("plexaridb_pool_idle{{database=\"{db}\"}} {idle}")]);
        metric("plexaridb_pool_max", "Maximum pool size.", "gauge", vec![format!("plexaridb_pool_max{{database=\"{db}\"}} {}", pool.max)]);
        metric("plexaridb_pool_checkouts_total", "Total pool checkouts.", "counter",
               vec![format!("plexaridb_pool_checkouts_total{{database=\"{db}\"}} {}", pool.stats.checkouts.load(Ordering::Relaxed))]);
        metric("plexaridb_requests_total", "Total connections accepted by type.", "counter", vec![
            format!("plexaridb_requests_total{{type=\"bolt\",database=\"{db}\"}} {}", self.bolt_total.load(Ordering::Relaxed)),
            format!("plexaridb_requests_total{{type=\"http\",database=\"{db}\"}} {}", self.http_total.load(Ordering::Relaxed)),
        ]);
        metric("plexaridb_errors_total", "Total error events.", "counter",
               vec![format!("plexaridb_errors_total{{database=\"{db}\"}} {}", self.errors.load(Ordering::Relaxed))]);
        metric("plexaridb_bolt_socket_reads_total", "Reads from Bolt clients' sockets.", "counter",
               vec![format!("plexaridb_bolt_socket_reads_total{{database=\"{db}\"}} {}", self.reads.load(Ordering::Relaxed))]);
        metric("plexaridb_bolt_socket_writes_total", "Writes to Bolt clients' sockets.", "counter",
               vec![format!("plexaridb_bolt_socket_writes_total{{database=\"{db}\"}} {}", self.writes.load(Ordering::Relaxed))]);
        metric("plexaridb_bolt_loop_connections_total", "Bolt connections served, by event loop.", "counter",
               vec![format!("plexaridb_bolt_loop_connections_total{{database=\"{db}\",loop=\"0\"}} {}", self.bolt_total.load(Ordering::Relaxed))]);
        metric("plexaridb_bolt_params_total", "Statements with parameters, by the form they went to PostgreSQL in.", "counter", vec![
            format!("plexaridb_bolt_params_total{{form=\"packed\",database=\"{db}\"}} {}", self.params_packed.load(Ordering::Relaxed)),
            format!("plexaridb_bolt_params_total{{form=\"json\",database=\"{db}\"}} {}", self.params_json.load(Ordering::Relaxed)),
        ]);
        let ops = self.ops.lock().unwrap();
        metric("plexaridb_op_success_total", "Successful operations by type.", "counter",
               (0..3).map(|o| format!("plexaridb_op_success_total{{op=\"{}\",database=\"{db}\"}} {}", OP_NAMES[o], ops[o].success)).collect());
        metric("plexaridb_op_errors_total", "Failed operations by type.", "counter",
               (0..3).map(|o| format!("plexaridb_op_errors_total{{op=\"{}\",database=\"{db}\"}} {}", OP_NAMES[o], ops[o].errors)).collect());
        let mut hist = Vec::new();
        for (o, m) in ops.iter().enumerate() {
            let op = OP_NAMES[o];
            for (i, b) in BOUNDS.iter().enumerate() {
                hist.push(format!("plexaridb_op_duration_ms_bucket{{op=\"{op}\",database=\"{db}\",le=\"{b:.0}\"}} {}", m.buckets[i]));
            }
            hist.push(format!("plexaridb_op_duration_ms_bucket{{op=\"{op}\",database=\"{db}\",le=\"+Inf\"}} {}", m.count));
            hist.push(format!("plexaridb_op_duration_ms_sum{{op=\"{op}\",database=\"{db}\"}} {:.3}", m.sum_ms));
            hist.push(format!("plexaridb_op_duration_ms_count{{op=\"{op}\",database=\"{db}\"}} {}", m.count));
        }
        drop(ops);
        metric("plexaridb_op_duration_ms", "Latency histogram of operations in milliseconds.", "histogram", hist);
        if let Some(p) = self.plan_cache.lock().unwrap().clone() {
            metric("plexaridb_plan_cache_hits_total", "Total plan cache hits.", "counter", vec![format!("plexaridb_plan_cache_hits_total{{database=\"{db}\"}} {}", p.hits)]);
            metric("plexaridb_plan_cache_misses_total", "Total plan cache misses.", "counter", vec![format!("plexaridb_plan_cache_misses_total{{database=\"{db}\"}} {}", p.misses)]);
            metric("plexaridb_plan_cache_hit_ratio", "Plan cache hit ratio (0.0-1.0).", "gauge", vec![format!("plexaridb_plan_cache_hit_ratio{{database=\"{db}\"}} {:.4}", p.hit_rate)]);
            metric("plexaridb_plan_cache_entries", "Current number of cached plans.", "gauge", vec![format!("plexaridb_plan_cache_entries{{database=\"{db}\"}} {}", p.entries)]);
            metric("plexaridb_plan_cache_memory_bytes", "Memory used by plan cache.", "gauge", vec![format!("plexaridb_plan_cache_memory_bytes{{database=\"{db}\"}} {}", p.mem)]);
            metric("plexaridb_plan_cache_max_memory_bytes", "Maximum plan cache memory.", "gauge", vec![format!("plexaridb_plan_cache_max_memory_bytes{{database=\"{db}\"}} {}", p.max_kb * 1024)]);
            metric("plexaridb_plan_cache_stale_evictions_total", "Plans evicted due to schema changes.", "counter", vec![format!("plexaridb_plan_cache_stale_evictions_total{{database=\"{db}\"}} {}", p.stale)]);
            metric("plexaridb_plan_cache_lru_evictions_total", "Plans evicted due to cache capacity.", "counter", vec![format!("plexaridb_plan_cache_lru_evictions_total{{database=\"{db}\"}} {}", p.lru)]);
        }
        if let Some(partial) = *self.default_graph_partial.lock().unwrap() {
            metric("plexaridb_default_graph_partial",
                   "1 when a row was written outside the default graph: reads filter on membership and the store's single-graph tiers decline.",
                   "gauge",
                   vec![format!("plexaridb_default_graph_partial{{database=\"{db}\"}} {}", partial as u8)]);
        }
        if openmetrics {
            s += "# EOF\n";
        }
        s
    }
}

fn process_stats() -> (u64, u64) {
    let rss = std::fs::read_to_string("/proc/self/statm")
        .ok()
        .and_then(|t| t.split_whitespace().nth(1).and_then(|p| p.parse::<u64>().ok()))
        .unwrap_or(0)
        * 4096;
    let fds = std::fs::read_dir("/proc/self/fd").map(|d| d.count() as u64).unwrap_or(0);
    (rss, fds)
}

fn status_text(code: u16) -> &'static str {
    match code {
        200 => "OK",
        400 => "Bad Request",
        404 => "Not Found",
        405 => "Method Not Allowed",
        503 => "Service Unavailable",
        _ => "Error",
    }
}

fn response(code: u16, content_type: &str, body: &str, tls: bool) -> Vec<u8> {
    let mut h = format!(
        "HTTP/1.1 {code} {}\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\n\
         X-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\n\
         Cache-Control: no-store, no-cache, must-revalidate\r\nPragma: no-cache\r\n\
         Referrer-Policy: no-referrer\r\n",
        status_text(code),
        body.len()
    );
    if tls {
        h += "Strict-Transport-Security: max-age=31536000; includeSubDomains\r\n";
    }
    h += "Connection: close\r\n\r\n";
    let mut out = h.into_bytes();
    out.extend_from_slice(body.as_bytes());
    out
}

fn error_body(code: &str, msg: &str) -> String {
    format!("{{\"error\":{{\"code\":\"{code}\",\"message\":\"{msg}\"}}}}")
}

/// Parses a request's head into its method, its path without the query
/// string, and its Accept header.  An error means the request is malformed
/// and the server answers 400.
pub fn parse_request(head: &[u8]) -> Result<(String, String, String), ()> {
    let text = std::str::from_utf8(head).map_err(|_| ())?;
    let mut lines = text.split("\r\n");
    let first = lines.next().ok_or(())?;
    let mut parts = first.split(' ');
    let (Some(method), Some(target), Some(proto), None) = (parts.next(), parts.next(), parts.next(), parts.next()) else {
        return Err(());
    };
    if method.is_empty() || !target.starts_with('/') || !proto.starts_with("HTTP/") {
        return Err(());
    }
    let mut accept = String::new();
    for l in lines {
        if l.is_empty() {
            break;
        }
        let (k, v) = l.split_once(':').ok_or(())?;
        let v = v.trim();
        if k.eq_ignore_ascii_case("content-length") {
            if v.is_empty() || !v.bytes().all(|b| b.is_ascii_digit()) || v.len() > 6 || v.parse::<u32>().map_err(|_| ())? > 65536 {
                return Err(());
            }
        } else if k.eq_ignore_ascii_case("accept") {
            accept = v.to_string();
        }
    }
    let path = target.split('?').next().unwrap_or("").to_string();
    Ok((method.to_string(), path, accept))
}

/// Serves one request on a connection, then closes it.
pub async fn serve<S: AsyncRead + AsyncWrite + Unpin>(mut s: S, m: Arc<Metrics>, pool: Arc<Pool>, tls: bool) {
    let mut buf = Vec::with_capacity(1024);
    let mut tmp = [0u8; 4096];
    let head_end = loop {
        if let Some(p) = buf.windows(4).position(|w| w == b"\r\n\r\n") {
            break Some(p + 4);
        }
        if buf.len() > MAX_REQUEST {
            break None;
        }
        match s.read(&mut tmp).await {
            Ok(0) | Err(_) => return,
            Ok(n) => buf.extend_from_slice(&tmp[..n]),
        }
    };
    let reply = match head_end.map(|e| parse_request(&buf[..e])) {
        None | Some(Err(())) => response(400, "application/json", &error_body("PDB.Request.Malformed", "Malformed HTTP request"), tls),
        Some(Ok((method, path, accept))) => match path.as_str() {
            "/health" | "/metrics" if method != "GET" => {
                response(405, "application/json", &error_body("PDB.Request.MethodNotAllowed", "Use GET"), tls)
            }
            "/health" => {
                let (code, body) = m.health(&pool);
                response(code, "application/json", &body, tls)
            }
            "/metrics" => {
                let om = accept.contains("application/openmetrics-text");
                let ct = if om {
                    "application/openmetrics-text; version=1.0.0; charset=utf-8"
                } else {
                    "text/plain; version=0.0.4; charset=utf-8"
                };
                response(200, ct, &m.render(&pool, om), tls)
            }
            _ => response(
                404,
                "application/json",
                &error_body("PDB.NotFound.Entity", "This listener serves GET /health and GET /metrics only"),
                tls,
            ),
        },
    };
    let _ = s.write_all(&reply).await;
    let _ = s.shutdown().await;
}

/// Reads the plan cache's counters every ten seconds on a pooled
/// connection, for as long as the server runs.
pub async fn plan_cache_timer(m: Arc<Metrics>, pool: Arc<Pool>, statement: String) {
    loop {
        if let Ok(Some(mut b)) = pool.checkout().await {
            if let Ok(rows) = b.client().simple_query(&statement).await {
                for r in rows {
                    if let tokio_postgres::SimpleQueryMessage::Row(r) = r {
                        if let Some(t) = r.get(0) {
                            m.set_plan_cache(t);
                        }
                    }
                }
            }
            let _ = &mut b;
            pool.release(b).await;
        }
        tokio::time::sleep(Duration::from_secs(10)).await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn requests_are_read_strictly() {
        assert_eq!(parse_request(b"GET /health?probe=1 HTTP/1.1\r\nHost: x\r\n\r\n").unwrap().1, "/health");
        for v in ["-5", "abc", "99999999999999999999", "70000", "1 2", ""] {
            let r = format!("GET /health HTTP/1.1\r\nContent-Length: {v}\r\n\r\n");
            assert!(parse_request(r.as_bytes()).is_err(), "{v}");
        }
        assert!(parse_request(b"GET /health HTTP/1.1\r\ncontent-length: 0\r\n\r\n").is_ok());
        assert!(parse_request(b"GARBAGE\r\n\r\n").is_err());
        assert!(parse_request(b"GET health HTTP/1.1\r\n\r\n").is_err());
        let (_, _, acc) = parse_request(b"GET /metrics HTTP/1.1\r\nAccept: application/openmetrics-text\r\n\r\n").unwrap();
        assert!(acc.contains("openmetrics"));
    }

    #[test]
    fn labels_are_escaped_and_named() {
        assert_eq!(escape_label("a\"b\\c\nd"), "a\\\"b\\\\c\\nd");
        assert_eq!(database_label("host=/x dbname=plexaridb user=y"), "plexaridb");
        assert_eq!(database_label("host=/x"), "unknown");
        assert_eq!(database_label(r"dbname='app\'s graph' host='/x' sslmode=disable"), "app's graph");
        assert_eq!(database_label("postgresql://u@h/graph?sslmode=disable"), "graph");
    }
}
