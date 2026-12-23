// Copyright (c) The PlexariDB Authors
//
// This file is part of PlexariDB and is licensed under
// the Apache License 2.0. See LICENSE and NOTICE in the repository root.
//
// SPDX-License-Identifier: Apache-2.0

//! plexaridb-bolt: the Bolt protocol server.  Neo4j's drivers connect here,
//! and each statement runs in PostgreSQL through the extension's
//! pdb_cypher_bolt.

#![allow(dead_code)]

mod auth;
mod config;
mod json;
mod limits;
#[macro_use]
mod log;
mod metrics;
mod packstream;
mod pgtls;
mod pool;
mod session;
mod sql;
#[cfg(test)]
mod testrng;
mod tls;
mod values;
mod wire;

use std::net::{IpAddr, SocketAddr};
use std::str::FromStr;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::time::Duration;

use tokio::net::{TcpListener, UnixListener};
use tokio_rustls::TlsAcceptor;

use config::{Config, ConfigError};
use session::{Peer, Shared};

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    let prog = std::env::args().next().unwrap_or_else(|| "plexaridb-bolt".into());
    // A secret on the command line is in /proc/<pid>/cmdline, which every
    // local user reads: run again with it in the environment instead.
    if let Some((kept, moved)) = config::secrets_out_of_args(&args) {
        use std::os::unix::process::CommandExt;
        let names: Vec<&str> = moved.iter().map(|(k, _)| *k).collect();
        log::write(
            log::Level::Warn,
            format_args!(
                "a secret was given on the command line, where ps shows it; it is moved to {} and the \
                 server started again. Prefer --api-key-file and --jwt-secret-file",
                names.join(", ")
            ),
        );
        let exe = std::env::current_exe().unwrap_or_else(|_| prog.clone().into());
        let mut cmd = std::process::Command::new(exe);
        cmd.arg0(&prog).args(&kept);
        for (k, v) in &moved {
            cmd.env(k, v);
        }
        let e = cmd.exec();
        log::write(log::Level::Error, format_args!("could not start again without the secret on the command line: {e}"));
        std::process::exit(1);
    }
    // A variable whose value is not UTF-8 cannot be read as any setting.
    // Read as "not set" it would drop whatever it asks for, a protection
    // among them, so it stops the server.
    let unreadable = std::cell::RefCell::new(None::<String>);
    let parsed = config::parse(&args, &|k| match std::env::var(k) {
        Ok(v) => Some(v),
        Err(std::env::VarError::NotPresent) => None,
        Err(std::env::VarError::NotUnicode(_)) => {
            unreadable.borrow_mut().get_or_insert_with(|| k.to_string());
            None
        }
    });
    if let Some(var) = unreadable.into_inner() {
        log::write(log::Level::Error, format_args!("{var}: the value is not valid UTF-8"));
        std::process::exit(1);
    }
    let cfg = match parsed {
        Ok(c) => c,
        Err(ConfigError::Help) => {
            eprint!("Usage: {prog} [options]\n\n{}", config::USAGE);
            std::process::exit(0);
        }
        Err(ConfigError::Unknown(m)) => {
            eprintln!("{prog}: {m}");
            eprint!("Usage: {prog} [options]\n\n{}", config::USAGE);
            std::process::exit(1);
        }
        Err(ConfigError::Invalid(m)) => {
            log::write(log::Level::Error, format_args!("{m}"));
            std::process::exit(1);
        }
    };
    log::set_level(cfg.log_level);
    let threads = if cfg.threads == 0 {
        (std::thread::available_parallelism().map(|n| n.get()).unwrap_or(4) / 4).clamp(1, 4)
    } else {
        cfg.threads
    };
    let rt = tokio::runtime::Builder::new_multi_thread()
        .worker_threads(threads)
        .enable_all()
        .build()
        .expect("the runtime starts");
    let code = rt.block_on(serve(cfg, threads));
    rt.shutdown_timeout(Duration::from_secs(2));
    std::process::exit(code);
}

/// Returns the connection string as the log shows it, with a key=value
/// password masked.
fn shown_connstr(c: &str) -> String {
    c.split_whitespace()
        .map(|p| if p.starts_with("password=") { "password='****'".to_string() } else { p.to_string() })
        .collect::<Vec<_>>()
        .join(" ")
}

/// Builds the PostgreSQL connection settings.  Each comes from the first
/// source that has it: the connection string; then --pg-user-file and
/// --pg-password-file (and their variables); then libpq's own variables
/// (PGHOST, PGPORT, PGUSER, PGPASSWORD, PGDATABASE); then libpq's defaults
/// (the Unix socket directory, port 5432, the OS user, a database named for
/// the user).
fn pg_config(cfg: &Config) -> Result<(tokio_postgres::Config, pgtls::PgTls), String> {
    // libpq's variables stand in for what the connection string leaves
    // out.  Two of them choose how PostgreSQL's certificate is checked:
    // one of those that cannot be read stops the server, as it would
    // lower the mode if it were taken as not set.
    for k in ["PGSSLMODE", "PGSSLROOTCERT"] {
        if matches!(std::env::var(k), Err(std::env::VarError::NotUnicode(_))) {
            return Err(format!("{k}: the value is not valid UTF-8"));
        }
    }
    let env = |k: &str| std::env::var(k).ok().filter(|v| !v.is_empty());
    let ssl = pgtls::split(&cfg.pg_connstr);
    let mut pc = tokio_postgres::Config::from_str(&ssl.rest).map_err(|e| format!("--pg-connstr: {e}"))?;
    let mode = ssl.mode.or_else(|| env("PGSSLMODE")).unwrap_or_else(|| "prefer".into());
    let rootcert = ssl.rootcert.or_else(|| env("PGSSLROOTCERT"));
    if pc.get_user().is_none() {
        let user = cfg.pg_user.clone().or_else(|| env("PGUSER")).or_else(|| env("USER")).unwrap_or_else(|| "postgres".into());
        pc.user(&user);
    }
    if pc.get_password().is_none() {
        if let Some(p) = cfg.pg_password.clone().or_else(|| env("PGPASSWORD")) {
            pc.password(p);
        }
    }
    if pc.get_hosts().is_empty() {
        let host = env("PGHOST").unwrap_or_else(|| "/var/run/postgresql".into());
        if host.starts_with('/') {
            pc.host_path(&host);
        } else {
            pc.host(&host);
        }
    }
    if pc.get_ports().is_empty() {
        if let Some(p) = env("PGPORT").and_then(|p| p.parse::<u16>().ok()) {
            pc.port(p);
        }
    }
    if pc.get_dbname().is_none() {
        let db = env("PGDATABASE").unwrap_or_else(|| pc.get_user().unwrap_or("postgres").to_string());
        pc.dbname(&db);
    }
    if pc.get_connect_timeout().is_none() {
        pc.connect_timeout(Duration::from_secs(5));
    }
    let (ssl_mode, check) = pgtls::plan(&mode, rootcert.as_deref())?;
    // A Unix socket takes no TLS, as in libpq.
    let unix_only = pc.get_hosts().iter().all(|h| matches!(h, tokio_postgres::config::Host::Unix(_)));
    let ssl_mode = if unix_only { tokio_postgres::config::SslMode::Disable } else { ssl_mode };
    pc.ssl_mode(ssl_mode);
    let enabled = ssl_mode != tokio_postgres::config::SslMode::Disable;
    let connector = pgtls::PgTls::new(check, rootcert.as_deref(), enabled)?;
    Ok((pc, connector))
}

async fn connect(pc: &tokio_postgres::Config) -> Result<tokio_postgres::Client, String> {
    let (client, conn) = pc.connect(pgtls::connector()).await.map_err(|e| match e.as_db_error() {
        Some(db) => db.message().to_string(),
        None => e.to_string(),
    })?;
    tokio::spawn(async move {
        let _ = conn.await;
    });
    Ok(client)
}

/// One Bolt connection in the count of active connections, which new
/// connections are admitted against.  Dropping it takes the connection out
/// of the count, so a task that panics or is cancelled leaves it too.
struct ActiveConnection(Arc<metrics::Metrics>);

impl ActiveConnection {
    fn count(m: Arc<metrics::Metrics>) -> Self {
        m.bolt_active.fetch_add(1, Ordering::Relaxed);
        m.bolt_total.fetch_add(1, Ordering::Relaxed);
        ActiveConnection(m)
    }
}

impl Drop for ActiveConnection {
    fn drop(&mut self) {
        self.0.bolt_active.fetch_sub(1, Ordering::Relaxed);
    }
}

async fn serve(cfg: Config, threads: usize) -> i32 {
    let pc = match pg_config(&cfg) {
        Ok((p, tls)) => {
            pgtls::install(tls);
            p
        }
        Err(e) => {
            error!("{e}");
            return 1;
        }
    };
    let auth = match auth::Auth::from_config(&cfg) {
        Ok(a) => a,
        Err(e) => {
            error!("{e}");
            return 1;
        }
    };

    // Build TLS for Bolt, and for the metrics port: the metrics port's own
    // certificate when one is given, otherwise Bolt's.
    let bolt_tls = match (&cfg.tls_cert, &cfg.tls_key) {
        (Some(c), Some(k)) => match tls::server_config(c, k, cfg.tls_ca.as_deref(), cfg.tls_client_auth, cfg.tls_min_13) {
            Ok(t) => Some(t),
            Err(e) => {
                error!("{e}");
                return 1;
            }
        },
        (None, None) => None,
        _ => {
            error!("TLS needs both --tls-cert and --tls-key");
            return 1;
        }
    };
    // A setting that asks TLS for something needs the certificate that
    // turns TLS on.  Without one the port is plaintext, and the setting
    // would be dropped without a word.
    if bolt_tls.is_none() {
        let asked = if cfg.require_tls {
            Some("--require-tls")
        } else if cfg.tls_client_auth != config::ClientAuth::None {
            Some("--tls-client-auth optional or required")
        } else if cfg.tls_ca.is_some() {
            Some("--tls-ca")
        } else {
            None
        };
        if let Some(asked) = asked {
            error!("{asked} needs --tls-cert and --tls-key");
            return 1;
        }
        // The minimum version is the floor of the metrics port's TLS too,
        // so a certificate for either port gives it something to act on.
        if cfg.tls_min_13 && (cfg.metrics_tls_cert.is_none() || cfg.metrics_tls_key.is_none()) {
            error!("--tls-min-version 1.3 needs a certificate: --tls-cert and --tls-key, or --metrics-tls-cert and --metrics-tls-key");
            return 1;
        }
    }
    // A certificate authority for client certificates is read only when
    // the server asks clients for one.
    if cfg.tls_ca.is_some() && cfg.tls_client_auth == config::ClientAuth::None {
        error!("--tls-ca needs --tls-client-auth optional or required: with none, no client certificate is asked for");
        return 1;
    }
    let metrics_tls = match (&cfg.metrics_tls_cert, &cfg.metrics_tls_key) {
        (Some(c), Some(k)) => {
            let mode = if cfg.metrics_tls_ca.is_some() { config::ClientAuth::Required } else { config::ClientAuth::None };
            match tls::server_config(c, k, cfg.metrics_tls_ca.as_deref(), mode, cfg.tls_min_13) {
                Ok(t) => Some(t),
                Err(e) => {
                    error!("{e}");
                    return 1;
                }
            }
        }
        // The metrics port's own certificate authority goes with its own
        // certificate; a port that borrows Bolt's TLS takes Bolt's
        // client-certificate setting with it.
        (None, None) if cfg.metrics_tls_ca.is_some() => {
            error!("--metrics-tls-ca needs --metrics-tls-cert and --metrics-tls-key");
            return 1;
        }
        (None, None) => bolt_tls.clone(),
        _ => {
            error!("metrics TLS needs both --metrics-tls-cert and --metrics-tls-key");
            return 1;
        }
    };

    // Choose where to listen.  With no authentication configured, the
    // server listens on loopback only, unless --insecure-open-access lets it
    // listen further; a non-loopback --bind-address without that flag is an
    // error.
    let auth_on = auth.configured();
    let mut bind = cfg.bind_address.clone();
    let loopback = |b: &Option<String>| b.as_deref().and_then(|a| IpAddr::from_str(a).ok()).is_some_and(limits::is_loopback);
    let mut nonloopback_open = false;
    if !auth_on && !loopback(&bind) {
        if cfg.insecure_open_access {
            warn!("--insecure-open-access: no authentication is configured and the server listens beyond loopback");
            nonloopback_open = true;
        } else if cfg.bind_address_given {
            error!(
                "no authentication is configured and --bind-address {} is not loopback: configure a credential, or pass --insecure-open-access to serve anyone who can reach the port",
                bind.as_deref().unwrap_or("")
            );
            return 1;
        } else {
            warn!("no authentication is configured: listening on 127.0.0.1 only. Configure a credential to listen beyond loopback.");
            bind = Some("127.0.0.1".into());
        }
    }

    info!("PlexariDB Bolt Server starting...");
    info!("  Port: {}", cfg.port);
    info!("  PostgreSQL: {}", shown_connstr(&cfg.pg_connstr));
    info!("  Max connections: {}", cfg.max_connections);
    info!("  Event loops: {threads}");
    info!("  Pool: min={}, max={}", cfg.pool_min, cfg.pool_max);
    if cfg.metrics_port > 0 {
        info!("  Metrics port: {} ({})", cfg.metrics_port, cfg.metrics_bind_address);
    } else {
        info!("  Metrics port: disabled");
    }
    if let Some(u) = &cfg.unix_socket {
        info!("  Unix socket: {u}");
    }
    info!("  TLS: {}", if bolt_tls.is_some() { "enabled" } else { "disabled" });
    if bolt_tls.is_none() {
        warn!("TLS is DISABLED — all connections use plaintext. For production, set --tls-cert and --tls-key to enable encrypted transport. Use --require-tls to enforce TLS and refuse plaintext connections.");
    }
    if cfg.client_idle_timeout > 0 {
        info!("  Client idle timeout: {}s", cfg.client_idle_timeout);
    } else {
        info!("  Client idle timeout: 0s (disabled)");
    }
    if cfg.statement_timeout > 0 {
        info!("  Statement timeout: {}s (pooled backends)", cfg.statement_timeout);
        info!("  Receive-timeout hint: {}s (statement timeout + 60)", cfg.statement_timeout + 60);
    } else {
        info!("  Statement timeout: (disabled)");
        info!("  Receive-timeout hint: none");
    }
    if cfg.cursor_ttl > 0 {
        info!("  Cursor TTL: {}s", cfg.cursor_ttl);
    } else {
        info!("  Cursor TTL: disabled");
    }
    if auth_on {
        info!("  Authentication: enabled{}", auth.describe());
    } else {
        warn!("  Authentication: DISABLED — any client that reaches the port is served");
    }

    // Connect once to check the database, find the extension's schema and
    // check the pool's login role.
    let first = match connect(&pc).await {
        Ok(c) => c,
        Err(e) => {
            error!("Cannot connect to PostgreSQL: {e}");
            return 1;
        }
    };
    let version = first
        .simple_query(sql::SERVER_VERSION)
        .await
        .ok()
        .and_then(|r| r.into_iter().find_map(|m| if let tokio_postgres::SimpleQueryMessage::Row(r) = m { r.get(0).map(String::from) } else { None }))
        .unwrap_or_default();
    info!("PostgreSQL connection verified: {version}");
    if !auth_on {
        let _ = first.batch_execute(sql::CREATE_EXTENSION).await;
    }
    let schema = first
        .simple_query(sql::EXTENSION_SCHEMA)
        .await
        .ok()
        .and_then(|r| r.into_iter().find_map(|m| if let tokio_postgres::SimpleQueryMessage::Row(r) = m { r.get(0).map(String::from) } else { None }))
        .unwrap_or_else(|| "plexaridb".into());
    if auth_on || nonloopback_open {
        match pool::pool_login_refusal(&first, auth_on, nonloopback_open).await {
            Ok(None) => {}
            Ok(Some(why)) if auth_on => {
                error!("refusing to start: {why}");
                return 1;
            }
            Ok(Some(why)) => warn!("--insecure-open-access: {why}"),
            Err(e) => {
                error!("refusing to start: {e}");
                return 1;
            }
        }
    }
    if let Err(why) = pool::session_grants(&first).await {
        warn!("{why}");
    }
    let statements = sql::Statements::for_schema(&schema);
    // Send parameters in the packed form only where the database accepts
    // them.  A database without the packed entry point (an older extension)
    // or not in UTF-8 gets them as JSON text.
    let packed = cfg.packed_params
        && match first.query_one(sql::PACKED_PROBE, &[&statements.packed_signature]).await {
            Ok(row) => row.get::<_, Option<bool>>(0).unwrap_or(false),
            Err(_) => false,
        };
    if cfg.packed_params && !packed {
        info!("parameters: JSON text (the database takes no packed parameters)");
    }
    drop(first);

    let init = pool::Init {
        create_extension: !auth_on,
        statement_timeout_ms: (cfg.statement_timeout * 1000).to_string(),
    };
    let pc2 = pc.clone();
    let pool = pool::Pool::new(
        Box::new(move || {
            let pc = pc2.clone();
            Box::pin(async move { connect(&pc).await })
        }),
        init,
        cfg.pool_min,
        cfg.pool_max,
        std::time::Duration::from_millis(cfg.pool_wait_ms),
    );
    let made = pool.fill().await;
    info!("pool: created (min={}, max={}, pre-created={made})", cfg.pool_min, cfg.pool_max);

    let metrics = metrics::Metrics::new(metrics::database_label(&cfg.pg_connstr));
    let limits = limits::Limits::new(cfg.max_conns_per_ip, cfg.rate_limit, cfg.rate_limit_burst);
    if cfg.rate_limit > 0 {
        info!("Rate limit: {} queries/sec per IP (burst: {})", cfg.rate_limit, cfg.rate_limit_burst);
    }
    let shared = Arc::new(Shared {
        cfg: cfg.clone(),
        auth,
        pool: pool.clone(),
        metrics: metrics.clone(),
        limits: Arc::new(limits),
        sql: statements,
        packed,
        next_id: AtomicU64::new(1),
        registry_missing_logged: AtomicBool::new(false),
    });

    // Open the listeners.
    let addr = bind.clone().unwrap_or_else(|| "::".into());
    let ip = match IpAddr::from_str(&addr) {
        Ok(ip) => ip,
        Err(_) => {
            error!("Invalid bind address: {addr}");
            return 1;
        }
    };
    let listener = match TcpListener::bind(SocketAddr::new(ip, cfg.port)).await {
        Ok(l) => l,
        Err(e) => {
            error!("Cannot listen on {addr} port {}: {e}", cfg.port);
            return 1;
        }
    };
    info!("Listening on {addr} port {}", cfg.port);
    let unix = match &cfg.unix_socket {
        None => None,
        Some(path) => match bind_unix(path) {
            Ok(l) => {
                info!("Listening on unix:{path}");
                Some(l)
            }
            Err(e) => {
                error!("Cannot listen on unix:{path}: {e}");
                return 1;
            }
        },
    };
    let shown = if ip.is_ipv6() { format!("[{addr}]") } else { addr.clone() };
    info!("PlexariDB Bolt Server ready on bolt{}://{shown}:{}", if bolt_tls.is_some() { "+s" } else { "" }, cfg.port);

    if cfg.metrics_port > 0 {
        let maddr = match IpAddr::from_str(&cfg.metrics_bind_address) {
            Ok(a) => a,
            Err(_) => {
                error!("Invalid metrics bind address: {}", cfg.metrics_bind_address);
                return 1;
            }
        };
        let ml = match TcpListener::bind(SocketAddr::new(maddr, cfg.metrics_port)).await {
            Ok(l) => l,
            Err(e) => {
                error!("Cannot listen on the metrics port {}: {e}", cfg.metrics_port);
                return 1;
            }
        };
        if !limits::is_loopback(maddr) && cfg.metrics_tls_ca.is_none() {
            warn!(
                "the metrics port listens on {}:{} beyond loopback without mTLS: anyone who reaches it reads the server's metrics",
                cfg.metrics_bind_address, cfg.metrics_port
            );
        }
        info!(
            "PlexariDB metrics endpoint ready on http{}://{}:{}/metrics",
            if metrics_tls.is_some() { "s" } else { "" },
            cfg.metrics_bind_address,
            cfg.metrics_port
        );
        tokio::spawn(metrics_loop(ml, metrics_tls.map(TlsAcceptor::from), shared.clone()));
        tokio::spawn(metrics::plan_cache_timer(metrics.clone(), pool.clone(), shared.sql.cache_stats.clone()));
    }

    {
        let pool = pool.clone();
        tokio::spawn(async move {
            loop {
                tokio::time::sleep(Duration::from_secs(10)).await;
                pool.maintain().await;
            }
        });
    }

    let acceptor = bolt_tls.map(TlsAcceptor::from);
    let hs_timeout = Duration::from_secs(cfg.tls_handshake_timeout);
    let max_conns = cfg.max_connections as i64;
    let mut term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()).expect("signals");
    let mut int = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::interrupt()).expect("signals");
    loop {
        tokio::select! {
            _ = term.recv() => break,
            _ = int.recv() => break,
            a = listener.accept() => {
                let Ok((sock, peer)) = a else { continue };
                if active(&metrics) >= max_conns {
                    warn!("Max connections reached, rejecting a connection from {}", peer.ip());
                    continue;
                }
                // The slot and the count of active connections are given back
                // when the task's values are dropped, however the task ends.
                let Some(slot) = shared.limits.slot(peer.ip()) else {
                    warn!("Per-IP connection limit reached for {}, rejecting", limits::client_key(peer.ip()));
                    metrics.errors.fetch_add(1, Ordering::Relaxed);
                    continue;
                };
                let _ = sock.set_nodelay(true);
                let shared = shared.clone();
                let acceptor = acceptor.clone();
                tokio::spawn(async move {
                    let _active = ActiveConnection::count(shared.metrics.clone());
                    let p = Peer::Tcp(peer.ip());
                    match acceptor {
                        None => session::serve(sock, p, Some(slot), shared.clone()).await,
                        Some(acc) => match tokio::time::timeout(hs_timeout, acc.accept(sock)).await {
                            Ok(Ok(tls)) => session::serve(tls, p, Some(slot), shared.clone()).await,
                            _ => debug!("TLS handshake failed or timed out for {}", peer.ip()),
                        },
                    }
                });
            }
            a = accept_unix(&unix) => {
                let Ok((sock, _)) = a else { continue };
                if active(&metrics) >= max_conns {
                    warn!("Max connections reached, rejecting a Unix-socket connection");
                    continue;
                }
                let shared = shared.clone();
                tokio::spawn(async move {
                    let _active = ActiveConnection::count(shared.metrics.clone());
                    session::serve(sock, Peer::Unix, None, shared.clone()).await;
                });
            }
        }
    }
    info!("Shutting down...");
    if let Some(path) = &cfg.unix_socket {
        let _ = std::fs::remove_file(path);
    }
    info!("PlexariDB Bolt Server stopped.");
    0
}

fn active(m: &metrics::Metrics) -> i64 {
    m.bolt_active.load(Ordering::Relaxed) + m.http_active.load(Ordering::Relaxed)
}

/// Binds the Unix socket under a umask that lets the owner and group
/// connect and others not, from the moment the socket exists.  A file
/// already at the path is removed only when it is a socket.
fn bind_unix(path: &str) -> std::io::Result<UnixListener> {
    use std::os::unix::fs::FileTypeExt;
    if let Ok(md) = std::fs::symlink_metadata(path) {
        if md.file_type().is_socket() {
            std::fs::remove_file(path)?;
        }
    }
    let old = unsafe_umask(0o007);
    let l = UnixListener::bind(path);
    unsafe_umask(old);
    l
}

/// Sets the process umask and returns the old one.
fn unsafe_umask(mask: u32) -> u32 {
    extern "C" {
        fn umask(mask: u32) -> u32;
    }
    // SAFETY: umask takes and returns a mode and has no other effect.
    unsafe { umask(mask) }
}

async fn accept_unix(l: &Option<UnixListener>) -> std::io::Result<(tokio::net::UnixStream, tokio::net::unix::SocketAddr)> {
    match l {
        Some(l) => l.accept().await,
        None => std::future::pending().await,
    }
}

async fn metrics_loop(l: TcpListener, tls: Option<TlsAcceptor>, shared: Arc<Shared>) {
    const METRICS_CONNECTIONS: i64 = 64;
    loop {
        let Ok((sock, _)) = l.accept().await else { continue };
        let m = shared.metrics.clone();
        if m.http_active.load(Ordering::Relaxed) >= METRICS_CONNECTIONS || active(&m) >= shared.cfg.max_connections as i64 {
            continue;
        }
        let tls = tls.clone();
        let pool = shared.pool.clone();
        tokio::spawn(async move {
            m.http_active.fetch_add(1, Ordering::Relaxed);
            m.http_total.fetch_add(1, Ordering::Relaxed);
            let deadline = Duration::from_secs(10);
            match tls {
                None => {
                    let _ = tokio::time::timeout(deadline, metrics::serve(sock, m.clone(), pool, false)).await;
                }
                Some(acc) => {
                    let _ = tokio::time::timeout(deadline, async {
                        if let Ok(s) = acc.accept(sock).await {
                            metrics::serve(s, m.clone(), pool, true).await;
                        }
                    })
                    .await;
                }
            }
            m.http_active.fetch_sub(1, Ordering::Relaxed);
        });
    }
}
