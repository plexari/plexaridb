// Copyright (c) The PlexariDB Authors
//
// This file is part of PlexariDB and is licensed under
// the Apache License 2.0. See LICENSE and NOTICE in the repository root.
//
// SPDX-License-Identifier: Apache-2.0

//! The server's settings, from its command line and environment.
//!
//! One rule for every setting: a flag given on the command line wins over its
//! environment variable, and the variable over the default.  "Given" is
//! recorded, not inferred from the value, so an explicit 0 on the command line
//! is 0.  A value that is not a number in its range stops the server at start
//! with a message naming the setting.

use std::collections::HashMap;

pub const USAGE: &str = "\
PlexariDB Bolt Protocol Server
Makes PlexariDB a drop-in replacement for Neo4j.

Options:
  --bind-address ADDR  Bind address for the Bolt socket (default: :: dual-stack)
                       Accepts IPv4 (e.g. 0.0.0.0, 127.0.0.1) or IPv6 (e.g. ::, ::1)
                       (also reads PLEXARIDB_BIND_ADDRESS env var)
  --port PORT          Bolt listen port (default: 7687)
  --pg-connstr STR     PostgreSQL connection string
                       (default: dbname=contrib_regression)
  --unix-socket PATH   Listen on a Unix-domain socket for Bolt connections
                       (also reads PLEXARIDB_UNIX_SOCKET env var)
  --pg-user-file FILE  Read PostgreSQL user from file (Docker secrets)
                       (also reads PLEXARIDB_USER_FILE env var)
  --pg-password-file FILE
                       Read PostgreSQL password from file (Docker secrets)
                       (also reads PLEXARIDB_PASSWORD_FILE env var)
  --max-connections N  Maximum concurrent connections (default: 100)
  --pool-min N         Minimum idle pool connections (default: 2)
  --pool-max N         Maximum pool connections (default: max-connections)
  --pool-wait-ms N     How long a login waits for a pool connection when
                       none is free; 0 refuses at once (default: 3000)
  --log-level LEVEL    Log level: error, warn, info, debug, trace
                       (default: info)
  --api-key KEY        Static API key for Bolt authentication (basic scheme)
                       (also reads PLEXARIDB_API_KEY env var)
                       WARNING: visible in ps output; prefer --api-key-file
  --api-key-file FILE  Read API key from file (avoids ps -ef exposure)
                       (also reads PLEXARIDB_API_KEY_FILE env var)
  --api-key-role ROLE  The PostgreSQL role the --api-key key proves
                       (required with --api-key)
  --api-key-map FILE   API keys, one per line as ROLE KEY: each key proves
                       its role; a key may appear once
  --insecure-open-access
                       With no authentication configured, listen beyond
                       loopback (and with a privileged pool login there)
  --jwt-secret SECRET  HMAC-SHA256 secret for Bolt bearer (JWT) authentication
                       (also reads PLEXARIDB_JWT_SECRET env var)
                       WARNING: visible in ps output; prefer --jwt-secret-file
  --jwt-issuer ISS     If set, reject JWTs whose 'iss' claim != ISS
  --jwt-audience AUD   If set, reject JWTs whose 'aud' claim != AUD
                       (required with a JWT secret)
  --jwt-no-nbf-check   Don't enforce 'nbf' (not-before) claim
  --jwt-secret-file FILE
                       Read JWT secret from file (avoids ps -ef exposure)
                       (also reads PLEXARIDB_JWT_SECRET_FILE env var)
  --advertised-address HOST:PORT
                       Address returned in ROUTE responses for driver routing
                       (default: localhost:<port>, also reads BOLT_ADVERTISED_ADDRESS)
  --read-addresses LIST
                       More READ addresses for ROUTE, comma-separated
                       (also reads PLEXARIDB_READ_ADDRESSES env var)
  --rate-limit N       Max queries per second per IP (default: 0 = unlimited);
                       a RUN over the rate is refused with a transient error
                       (also reads BOLT_RATE_LIMIT env var)
  --rate-limit-burst N Burst capacity for rate limiter (default: 5x rate-limit)
                       (also reads BOLT_RATE_LIMIT_BURST env var)
  --max-conns-per-ip N Max concurrent connections per IP (default: 0 = unlimited)
                       (also reads BOLT_MAX_CONNS_PER_IP env var)
  --require-tls        Refuse plaintext connections (requires --tls-cert/--tls-key)
                       (also reads BOLT_REQUIRE_TLS=1 env var; see below)
  --threads N          Worker threads (default: 0 = a quarter of the processors,
                       1 to 4; also reads BOLT_THREADS env var)
  --eager-begin        Send a transaction's BEGIN to PostgreSQL when it arrives
                       (default: with the transaction's first statement)
  --packed-params on|off
                       Send parameters that are all nulls, booleans, integers,
                       strings, lists and maps in their PackStream form rather
                       than as JSON text (default: on; also reads
                       BOLT_PACKED_PARAMS)
  --client-idle-timeout N  Close idle client connections after N seconds (default: 300)
                           0 = disabled (also reads BOLT_CLIENT_IDLE_TIMEOUT)
  --statement-timeout N    statement_timeout for pooled backends, seconds; 0 = none (default: 30)
                           (also reads BOLT_STATEMENT_TIMEOUT)
  --cursor-ttl N           Expire idle result cursors after N seconds (default: 120)
                           TTL resets on each PULL/DISCARD. 0 = disabled
                           (also reads BOLT_CURSOR_TTL env var)
  --slow-log-threshold N   Log operations slower than N milliseconds (default: 0=off)
                           (also reads BOLT_SLOW_LOG_THRESHOLD env var)
  --slow-log-no-query      Omit query text from slow log output (privacy)
                           (also reads BOLT_SLOW_LOG_NO_QUERY=1 env var, read as
                           BOLT_REQUIRE_TLS is)
  --auth-timeout N         Close a connection not authenticated within N seconds
                           (default: 10; also reads BOLT_AUTH_TIMEOUT)
  --tls-handshake-timeout N
                           Close a connection whose TLS handshake takes longer than
                           N seconds (default: 10; also reads BOLT_TLS_HANDSHAKE_TIMEOUT)
  --max-result-bytes N     Largest result one statement may buffer, in bytes
                           (default: 268435456; also reads BOLT_MAX_RESULT_BYTES)
  --tls-cert FILE      TLS certificate file (PEM format)
  --tls-key FILE       TLS private key file (PEM format)
  --tls-ca FILE        CA certificate for client verification (mTLS)
  --tls-ciphers LIST   Not supported: the server offers only its fixed modern
                       cipher suites (AEAD, forward secrecy); refused at start
  --tls-min-version V  Minimum TLS version: 1.2 or 1.3 (default: 1.2)
  --tls-client-auth M  Client cert auth: none, optional, required
                       (default: none; optional/required need --tls-ca)
  --metrics-port PORT  HTTP port serving GET /health and GET /metrics only
                       (default: 0 = disabled; also reads PLEXARIDB_METRICS_PORT)
  --metrics-bind-address ADDR
                       Bind address for the metrics port (default: 127.0.0.1,
                       regardless of --bind-address); give 0.0.0.0 or the pod
                       address for probes and scrapers beyond loopback
                       (also reads PLEXARIDB_METRICS_BIND_ADDRESS env var)
  --metrics-tls-cert FILE  TLS certificate for the metrics port
                           (also reads PLEXARIDB_METRICS_TLS_CERT env var)
  --metrics-tls-key FILE   TLS private key for the metrics port
                           (also reads PLEXARIDB_METRICS_TLS_KEY env var)
  --metrics-tls-ca FILE    CA cert for mTLS on the metrics port: a scraper
                           must present a certificate it signed (needs
                           --metrics-tls-cert and --metrics-tls-key)
                           (also reads PLEXARIDB_METRICS_TLS_CA env var)
  --help               Show this help

TLS:
  Both --tls-cert and --tls-key must be provided to enable TLS.
  TLS applies to Bolt (bolt+s://) and, without --metrics-tls-cert/key, to the
  metrics port (https://).  Without TLS flags, both are plaintext.

Environment variables (a flag given on the command line wins over its variable):
  PLEXARIDB_API_KEY       Static API key for Bolt authentication
  PLEXARIDB_JWT_SECRET    HMAC-SHA256 secret for Bolt bearer (JWT) authentication
  BOLT_ADVERTISED_ADDRESS Address returned in ROUTE responses
  BOLT_REQUIRE_TLS        Set to '1' to refuse plaintext connections (any value that is
                          not a truth value stops the server)
  BOLT_TLS_CERT           TLS certificate file (PEM format)
  BOLT_TLS_KEY            TLS private key file (PEM format)
  BOLT_TLS_CA             CA certificate for client verification (mTLS)
  BOLT_TLS_CIPHERS        Not supported; refused at start (see --tls-ciphers)
  BOLT_TLS_MIN_VERSION    Minimum TLS version: 1.2 or 1.3
  BOLT_TLS_CLIENT_AUTH    Client cert auth mode: none, optional, required
  PLEXARIDB_METRICS_PORT      Metrics port (/health and /metrics)
  PLEXARIDB_METRICS_BIND_ADDRESS  Bind address for the metrics port
  PLEXARIDB_METRICS_TLS_CERT  TLS certificate for metrics port
  PLEXARIDB_METRICS_TLS_KEY   TLS private key for metrics port
  PLEXARIDB_METRICS_TLS_CA    CA cert for mTLS on metrics port
  PLEXARIDB_BIND_ADDRESS  Bind address for the Bolt socket
  PLEXARIDB_UNIX_SOCKET   Unix-domain socket path for Bolt connections
  PLEXARIDB_USER          PostgreSQL user (appended to connstr)
  PLEXARIDB_PASSWORD      PostgreSQL password (appended to connstr)
  PLEXARIDB_USER_FILE     Read PostgreSQL user from file (Docker secrets)
  PLEXARIDB_PASSWORD_FILE Read PostgreSQL password from file (Docker secrets)
";

/// Each option as (long name, short letter, whether it takes a value,
/// environment variable).
const OPTIONS: &[(&str, Option<char>, bool, Option<&str>)] = &[
    ("port", Some('p'), true, None),
    ("pg-connstr", Some('c'), true, None),
    ("max-connections", Some('m'), true, None),
    ("pool-min", Some('n'), true, None),
    ("pool-max", Some('x'), true, None),
    ("pool-wait-ms", None, true, None),
    ("log-level", Some('l'), true, None),
    ("api-key", Some('a'), true, Some("PLEXARIDB_API_KEY")),
    ("api-key-file", None, true, Some("PLEXARIDB_API_KEY_FILE")),
    ("api-key-role", None, true, None),
    ("api-key-map", None, true, None),
    ("jwt-secret", Some('j'), true, Some("PLEXARIDB_JWT_SECRET")),
    ("jwt-secret-file", None, true, Some("PLEXARIDB_JWT_SECRET_FILE")),
    ("jwt-issuer", None, true, None),
    ("jwt-audience", None, true, None),
    ("jwt-no-nbf-check", None, false, None),
    ("insecure-open-access", None, false, None),
    ("advertised-address", Some('A'), true, Some("BOLT_ADVERTISED_ADDRESS")),
    ("read-addresses", None, true, Some("PLEXARIDB_READ_ADDRESSES")),
    ("require-tls", None, false, Some("BOLT_REQUIRE_TLS")),
    ("client-idle-timeout", None, true, Some("BOLT_CLIENT_IDLE_TIMEOUT")),
    ("statement-timeout", None, true, Some("BOLT_STATEMENT_TIMEOUT")),
    ("cursor-ttl", None, true, Some("BOLT_CURSOR_TTL")),
    ("slow-log-threshold", None, true, Some("BOLT_SLOW_LOG_THRESHOLD")),
    ("slow-log-no-query", None, false, Some("BOLT_SLOW_LOG_NO_QUERY")),
    ("rate-limit", None, true, Some("BOLT_RATE_LIMIT")),
    ("rate-limit-burst", None, true, Some("BOLT_RATE_LIMIT_BURST")),
    ("max-conns-per-ip", None, true, Some("BOLT_MAX_CONNS_PER_IP")),
    ("auth-timeout", None, true, Some("BOLT_AUTH_TIMEOUT")),
    ("tls-handshake-timeout", None, true, Some("BOLT_TLS_HANDSHAKE_TIMEOUT")),
    ("max-result-bytes", None, true, Some("BOLT_MAX_RESULT_BYTES")),
    ("tls-cert", Some('C'), true, Some("BOLT_TLS_CERT")),
    ("tls-key", Some('K'), true, Some("BOLT_TLS_KEY")),
    ("tls-ca", Some('T'), true, Some("BOLT_TLS_CA")),
    ("tls-ciphers", Some('S'), true, Some("BOLT_TLS_CIPHERS")),
    ("tls-min-version", Some('V'), true, Some("BOLT_TLS_MIN_VERSION")),
    ("tls-client-auth", Some('R'), true, Some("BOLT_TLS_CLIENT_AUTH")),
    ("metrics-port", None, true, Some("PLEXARIDB_METRICS_PORT")),
    ("metrics-bind-address", None, true, Some("PLEXARIDB_METRICS_BIND_ADDRESS")),
    ("metrics-tls-cert", None, true, Some("PLEXARIDB_METRICS_TLS_CERT")),
    ("metrics-tls-key", None, true, Some("PLEXARIDB_METRICS_TLS_KEY")),
    ("metrics-tls-ca", None, true, Some("PLEXARIDB_METRICS_TLS_CA")),
    ("threads", None, true, Some("BOLT_THREADS")),
    ("eager-begin", None, false, None),
    ("packed-params", None, true, Some("BOLT_PACKED_PARAMS")),
    ("bind-address", None, true, Some("PLEXARIDB_BIND_ADDRESS")),
    ("unix-socket", None, true, Some("PLEXARIDB_UNIX_SOCKET")),
    ("pg-user-file", None, true, Some("PLEXARIDB_USER_FILE")),
    ("pg-password-file", None, true, Some("PLEXARIDB_PASSWORD_FILE")),
    ("help", Some('h'), false, None),
    // Kerberos (GSSAPI) is not supported.  Its options are still listed so
    // a deployment that sets them is refused at start rather than left
    // without the authentication it asked for.
    ("gssapi-keytab", Some('G'), true, Some("BOLT_GSSAPI_KEYTAB")),
    ("gssapi-service", Some('N'), true, Some("BOLT_GSSAPI_SERVICE")),
    ("gssapi-role-map", None, true, None),
];

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum ClientAuth {
    None,
    Optional,
    Required,
}

#[derive(Clone, Debug)]
pub struct Config {
    pub port: u16,
    pub pg_connstr: String,
    pub max_connections: u32,
    pub pool_min: u32,
    pub pool_max: u32,
    /// How long a login waits for a pool connection when none is free, in
    /// milliseconds.
    pub pool_wait_ms: u64,
    pub log_level: crate::log::Level,
    pub api_key: Option<String>,
    pub api_key_from_command_line: bool,
    pub api_key_role: Option<String>,
    pub api_key_map: Option<String>,
    pub jwt_secret: Option<String>,
    pub jwt_secret_from_command_line: bool,
    pub jwt_issuer: Option<String>,
    pub jwt_audience: Option<String>,
    pub jwt_nbf_check: bool,
    pub insecure_open_access: bool,
    pub advertised_address: String,
    pub read_addresses: Vec<String>,
    pub require_tls: bool,
    pub client_idle_timeout: u64,
    pub statement_timeout: u64,
    pub cursor_ttl: u64,
    pub slow_log_threshold_ms: u64,
    pub slow_log_no_query: bool,
    pub rate_limit: u32,
    pub rate_limit_burst: u32,
    pub max_conns_per_ip: u32,
    pub auth_timeout: u64,
    pub tls_handshake_timeout: u64,
    pub max_result_bytes: u64,
    pub tls_cert: Option<String>,
    pub tls_key: Option<String>,
    pub tls_ca: Option<String>,
    pub tls_min_13: bool,
    pub tls_client_auth: ClientAuth,
    pub metrics_port: u16,
    pub metrics_bind_address: String,
    pub metrics_tls_cert: Option<String>,
    pub metrics_tls_key: Option<String>,
    pub metrics_tls_ca: Option<String>,
    pub threads: usize,
    pub eager_begin: bool,
    /// Whether to send parameters in the packed form where the database
    /// accepts them.
    pub packed_params: bool,
    /// The Bolt bind address as given, or None for the default, `::`
    /// (dual-stack).
    pub bind_address: Option<String>,
    pub bind_address_given: bool,
    pub unix_socket: Option<String>,
    pub pg_user: Option<String>,
    pub pg_password: Option<String>,
}

#[derive(Debug, PartialEq)]
pub enum ConfigError {
    /// --help was given: the server prints the usage and exits with 0.
    Help,
    /// An unknown option: the server prints getopt's message for it, then
    /// the usage, and exits with 1.
    Unknown(String),
    /// Any other setting that stops the server at start; it exits with 1.
    Invalid(String),
}

/// The settings' text as given: the flags on the command line and the
/// environment variables that are set.
struct Given {
    flags: HashMap<&'static str, Option<String>>,
    env: HashMap<&'static str, String>,
}

impl Given {
    /// Returns the setting's text and the name an error message blames for
    /// it: the flag when it was given, otherwise its environment variable.
    fn text(&self, long: &'static str) -> Option<(String, String)> {
        if let Some(v) = self.flags.get(long) {
            return Some((v.clone().unwrap_or_default(), format!("--{long}")));
        }
        let spec = OPTIONS.iter().find(|o| o.0 == long).unwrap();
        let var = spec.3?;
        let v = self.env.get(var)?;
        if v.is_empty() {
            return None;
        }
        Some((v.clone(), format!("{var} (--{long})")))
    }

    fn string(&self, long: &'static str) -> Option<String> {
        self.text(long).map(|(v, _)| v)
    }

    fn flag(&self, long: &'static str) -> bool {
        self.flags.contains_key(long)
    }

    /// Whether an on/off setting is on: its flag was given, or its
    /// environment variable says so.  The variable must spell a truth
    /// value.  Any other text is an error and not "off": these settings
    /// protect something, and a misspelt "on" read as off would leave the
    /// server unprotected without a word.
    fn switch(&self, long: &'static str) -> Result<bool, ConfigError> {
        if self.flag(long) {
            return Ok(true);
        }
        let spec = OPTIONS.iter().find(|o| o.0 == long).unwrap();
        let Some(var) = spec.3 else { return Ok(false) };
        let Some(v) = self.env.get(var) else { return Ok(false) };
        match v.trim().to_ascii_lowercase().as_str() {
            "" | "0" | "false" | "off" | "no" => Ok(false),
            "1" | "true" | "on" | "yes" => Ok(true),
            _ => Err(ConfigError::Invalid(format!(
                "{var} (--{long}): '{}' is not 1 or 0 (true, on, yes, false, off and no are read too)",
                crate::log::sanitize(v)
            ))),
        }
    }

    fn number(&self, long: &'static str, min: u64, max: u64, default: u64) -> Result<u64, ConfigError> {
        let Some((v, who)) = self.text(long) else { return Ok(default) };
        match v.trim().parse::<u64>() {
            Ok(n) if (min..=max).contains(&n) => Ok(n),
            _ => Err(ConfigError::Invalid(format!(
                "{who}: '{}' is not a whole number from {min} to {max}",
                crate::log::sanitize(&v)
            ))),
        }
    }
}

/// Reads the first line of a secret file, without its line ending.
fn first_line(path: &str, what: &str) -> Result<String, ConfigError> {
    let text = std::fs::read_to_string(path)
        .map_err(|e| ConfigError::Invalid(format!("Cannot read {what} file {path}: {e}")))?;
    Ok(text.lines().next().unwrap_or("").trim_end_matches(['\r', '\n']).to_string())
}

pub fn parse(args: &[String], env: &dyn Fn(&str) -> Option<String>) -> Result<Config, ConfigError> {
    let mut flags: HashMap<&'static str, Option<String>> = HashMap::new();
    let mut i = 0;
    while i < args.len() {
        let a = &args[i];
        i += 1;
        let (spec, inline) = if let Some(rest) = a.strip_prefix("--") {
            let (name, inline) = match rest.split_once('=') {
                Some((n, v)) => (n, Some(v.to_string())),
                None => (rest, None),
            };
            match OPTIONS.iter().find(|o| o.0 == name) {
                Some(s) => (s, inline),
                None => return Err(ConfigError::Unknown(format!("unrecognized option '--{name}'"))),
            }
        } else if let Some(rest) = a.strip_prefix('-').filter(|r| !r.is_empty()) {
            let c = rest.chars().next().unwrap();
            match OPTIONS.iter().find(|o| o.1 == Some(c)) {
                Some(s) => (s, (rest.len() > c.len_utf8()).then(|| rest[c.len_utf8()..].to_string())),
                None => return Err(ConfigError::Unknown(format!("invalid option -- '{c}'"))),
            }
        } else {
            return Err(ConfigError::Unknown(format!("unrecognized argument '{}'", crate::log::sanitize(a))));
        };
        let value = if spec.2 {
            match inline {
                Some(v) => Some(v),
                None if i < args.len() => {
                    i += 1;
                    Some(args[i - 1].clone())
                }
                None => return Err(ConfigError::Invalid(format!("option '--{}' requires an argument", spec.0))),
            }
        } else {
            if inline.is_some() {
                return Err(ConfigError::Invalid(format!("option '--{}' doesn't allow an argument", spec.0)));
            }
            None
        };
        flags.insert(spec.0, value);
    }
    if flags.contains_key("help") {
        return Err(ConfigError::Help);
    }
    let mut envs = HashMap::new();
    for o in OPTIONS {
        if let Some(var) = o.3 {
            if let Some(v) = env(var) {
                envs.insert(var, v);
            }
        }
    }
    for var in ["PLEXARIDB_USER", "PLEXARIDB_PASSWORD"] {
        if let Some(v) = env(var) {
            envs.insert(var, v);
        }
    }
    let g = Given { flags, env: envs };

    for gone in ["gssapi-keytab", "gssapi-service", "gssapi-role-map"] {
        if let Some((_, who)) = g.text(gone) {
            return Err(ConfigError::Invalid(format!(
                "{who}: Kerberos (GSSAPI) authentication is not supported by this server; \
                 use basic or bearer (JWT) authentication"
            )));
        }
    }
    if let Some((_, who)) = g.text("tls-ciphers") {
        return Err(ConfigError::Invalid(format!(
            "{who}: cipher lists are not supported; the server offers only its fixed modern \
             suites (AEAD with forward secrecy). Remove the setting."
        )));
    }

    let port = g.number("port", 1, 65535, 7687)? as u16;
    let max_connections = g.number("max-connections", 1, 1_000_000, 100)? as u32;
    let pool_min = g.number("pool-min", 0, 1_000_000, 2)? as u32;
    let pool_max = g.number("pool-max", 1, 1_000_000, max_connections as u64)? as u32;
    let pool_wait_ms = g.number("pool-wait-ms", 0, 60_000, 3000)?;
    let threads = match g.text("threads") {
        None => 0,
        Some((v, _)) => match v.trim().parse::<u64>() {
            Ok(n) if n <= 64 => n as usize,
            _ => return Err(ConfigError::Invalid("--threads must be between 0 and 64".into())),
        },
    };
    let log_level = match g.string("log-level") {
        None => crate::log::Level::Info,
        Some(l) => crate::log::parse_level(&l).ok_or_else(|| {
            ConfigError::Invalid(format!("--log-level: '{}' is not error, warn, info, debug or trace", crate::log::sanitize(&l)))
        })?,
    };

    // A secret comes from the first of these that is set: its file flag,
    // its value flag, its file variable, its value variable.  An empty
    // secret is refused, never taken to mean "off".
    let secret = |file: &'static str, value: &'static str, what: &str| -> Result<(Option<String>, bool), ConfigError> {
        let s = if let Some(path) = g.flags.get(file).cloned().flatten() {
            Some((first_line(&path, what)?, false))
        } else if let Some(v) = g.flags.get(value).cloned().flatten() {
            Some((v, true))
        } else if let Some(path) = g.env.get(OPTIONS.iter().find(|o| o.0 == file).unwrap().3.unwrap()) {
            Some((first_line(path, what)?, false))
        } else {
            g.env.get(OPTIONS.iter().find(|o| o.0 == value).unwrap().3.unwrap()).map(|v| (v.clone(), false))
        };
        match s {
            Some((v, _)) if v.is_empty() => Err(ConfigError::Invalid(format!("the {what} is empty"))),
            Some((v, cl)) => Ok((Some(v), cl)),
            None => Ok((None, false)),
        }
    };
    let (api_key, api_key_from_command_line) = secret("api-key-file", "api-key", "API key")?;
    let (jwt_secret, jwt_secret_from_command_line) = secret("jwt-secret-file", "jwt-secret", "JWT secret")?;
    let api_key_role = g.string("api-key-role");
    if api_key.is_some() && api_key_role.is_none() {
        return Err(ConfigError::Invalid(
            "--api-key needs --api-key-role: name the PostgreSQL role the key proves".into(),
        ));
    }
    if api_key.is_none() && api_key_role.is_some() {
        return Err(ConfigError::Invalid("--api-key-role needs --api-key or --api-key-file".into()));
    }
    let jwt_audience = g.string("jwt-audience");
    if jwt_secret.is_some() && jwt_audience.is_none() {
        return Err(ConfigError::Invalid(
            "--jwt-secret needs --jwt-audience: a token for another service must not log in here".into(),
        ));
    }

    let pg_user = match g.flags.get("pg-user-file").cloned().flatten().or_else(|| g.env.get("PLEXARIDB_USER_FILE").cloned()) {
        Some(p) => Some(first_line(&p, "user")?),
        None => g.env.get("PLEXARIDB_USER").cloned(),
    };
    let pg_password = match g.flags.get("pg-password-file").cloned().flatten().or_else(|| g.env.get("PLEXARIDB_PASSWORD_FILE").cloned()) {
        Some(p) => Some(first_line(&p, "password")?),
        None => g.env.get("PLEXARIDB_PASSWORD").cloned(),
    };

    let tls_min_13 = match g.text("tls-min-version") {
        None => false,
        Some((v, _)) if v == "1.2" => false,
        Some((v, _)) if v == "1.3" => true,
        Some((v, who)) => return Err(ConfigError::Invalid(format!("{who}: '{}' is not 1.2 or 1.3", crate::log::sanitize(&v)))),
    };
    let tls_client_auth = match g.text("tls-client-auth") {
        None => ClientAuth::None,
        Some((v, who)) => match v.as_str() {
            "none" => ClientAuth::None,
            "optional" => ClientAuth::Optional,
            "required" => ClientAuth::Required,
            _ => return Err(ConfigError::Invalid(format!("{who}: '{}' is not none, optional or required", crate::log::sanitize(&v)))),
        },
    };
    let require_tls = g.switch("require-tls")?;
    let packed_params = match g.text("packed-params") {
        None => true,
        Some((v, who)) => match v.as_str() {
            "on" => true,
            "off" => false,
            _ => return Err(ConfigError::Invalid(format!("{who}: '{}' is not on or off", crate::log::sanitize(&v)))),
        },
    };
    let slow_log_no_query = g.switch("slow-log-no-query")?;

    let rate_limit = g.number("rate-limit", 0, 1_000_000, 0)? as u32;
    let burst_default = if rate_limit > 0 { rate_limit as u64 * 5 } else { 100 };
    let read_addresses = g
        .string("read-addresses")
        .map(|s| {
            s.split(',')
                .map(str::trim)
                .filter(|a| !a.is_empty() && a.len() < 256)
                .map(String::from)
                .collect()
        })
        .unwrap_or_default();

    Ok(Config {
        port,
        pg_connstr: g.string("pg-connstr").unwrap_or_else(|| "dbname=contrib_regression".into()),
        max_connections,
        pool_min: pool_min.min(pool_max),
        pool_max,
        pool_wait_ms,
        log_level,
        api_key,
        api_key_from_command_line,
        api_key_role,
        api_key_map: g.string("api-key-map"),
        jwt_secret,
        jwt_secret_from_command_line,
        jwt_issuer: g.string("jwt-issuer"),
        jwt_audience,
        jwt_nbf_check: !g.flag("jwt-no-nbf-check"),
        insecure_open_access: g.flag("insecure-open-access"),
        advertised_address: g.string("advertised-address").unwrap_or_else(|| format!("localhost:{port}")),
        read_addresses,
        require_tls,
        client_idle_timeout: g.number("client-idle-timeout", 0, 31_536_000, 300)?,
        statement_timeout: g.number("statement-timeout", 0, 2_147_483, 30)?,
        cursor_ttl: g.number("cursor-ttl", 0, 31_536_000, 120)?,
        slow_log_threshold_ms: g.number("slow-log-threshold", 0, 86_400_000, 0)?,
        slow_log_no_query,
        rate_limit,
        rate_limit_burst: g.number("rate-limit-burst", 0, 10_000_000, burst_default)?.max(1) as u32,
        max_conns_per_ip: g.number("max-conns-per-ip", 0, 1_000_000, 0)? as u32,
        auth_timeout: g.number("auth-timeout", 1, 3600, 10)?,
        tls_handshake_timeout: g.number("tls-handshake-timeout", 1, 3600, 10)?,
        max_result_bytes: g.number("max-result-bytes", 1 << 16, 1 << 40, 256 << 20)?,
        tls_cert: g.string("tls-cert"),
        tls_key: g.string("tls-key"),
        tls_ca: g.string("tls-ca"),
        tls_min_13,
        tls_client_auth,
        metrics_port: g.number("metrics-port", 0, 65535, 0)? as u16,
        metrics_bind_address: g.string("metrics-bind-address").unwrap_or_else(|| "127.0.0.1".into()),
        metrics_tls_cert: g.string("metrics-tls-cert"),
        metrics_tls_key: g.string("metrics-tls-key"),
        metrics_tls_ca: g.string("metrics-tls-ca"),
        threads,
        eager_begin: g.flag("eager-begin"),
        packed_params,
        bind_address_given: g.text("bind-address").is_some(),
        bind_address: g.string("bind-address"),
        unix_socket: g.string("unix-socket"),
        pg_user,
        pg_password,
    })
}

/// The secrets given on the command line, taken out of it: the arguments
/// without them, and each as (its environment variable, its value).  None
/// when there is none.  The server re-executes itself with these, so `ps`
/// and /proc/<pid>/cmdline (readable by every local user) do not show a
/// secret; the environment is readable by the process's owner alone.  A
/// flag's value replaces its variable's, as the flag would win anyway.
pub fn secrets_out_of_args(args: &[String]) -> Option<(Vec<String>, Vec<(&'static str, String)>)> {
    const SECRETS: [(&str, char, &str); 2] =
        [("api-key", 'a', "PLEXARIDB_API_KEY"), ("jwt-secret", 'j', "PLEXARIDB_JWT_SECRET")];
    let mut kept = Vec::with_capacity(args.len());
    let mut moved = Vec::new();
    let mut i = 0;
    while i < args.len() {
        let a = &args[i];
        if a == "--" {
            kept.extend(args[i..].iter().cloned());
            break;
        }
        let mut hit = None;
        for (long, short, var) in SECRETS {
            let l = format!("--{long}");
            let s = format!("-{short}");
            if *a == l || *a == s {
                hit = Some((var, args.get(i + 1).cloned(), 2));
            } else if let Some(v) = a.strip_prefix(&format!("{l}=")) {
                hit = Some((var, Some(v.to_string()), 1));
            } else if a.len() > 2 && a.starts_with(&s) && !a.starts_with("--") {
                hit = Some((var, Some(a[2..].to_string()), 1));
            }
            if hit.is_some() {
                break;
            }
        }
        match hit {
            Some((var, Some(v), step)) => {
                moved.retain(|(k, _): &(&str, String)| *k != var);
                moved.push((var, v));
                i += step;
            }
            // A secret flag with no value is left for the parser to refuse.
            _ => {
                kept.push(a.clone());
                i += 1;
            }
        }
    }
    if moved.is_empty() { None } else { Some((kept, moved)) }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(s: &str) -> Vec<String> {
        s.split_whitespace().map(String::from).collect()
    }

    fn run(cmd: &str, env: &[(&str, &str)]) -> Result<Config, ConfigError> {
        let env: Vec<(String, String)> = env.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect();
        parse(&args(cmd), &|k| env.iter().find(|(a, _)| a == k).map(|(_, b)| b.clone()))
    }

    #[test]
    fn a_flag_wins_over_its_variable_and_the_variable_over_the_default() {
        assert_eq!(run("--client-idle-timeout 30", &[("BOLT_CLIENT_IDLE_TIMEOUT", "1")]).unwrap().client_idle_timeout, 30);
        assert_eq!(run("", &[("BOLT_CLIENT_IDLE_TIMEOUT", "1")]).unwrap().client_idle_timeout, 1);
        assert_eq!(run("", &[]).unwrap().client_idle_timeout, 300);
        // An explicit 0 on the command line is 0, not "unset"
        assert_eq!(run("--metrics-port 0", &[("PLEXARIDB_METRICS_PORT", "9")]).unwrap().metrics_port, 0);
        assert_eq!(run("--cursor-ttl=5", &[("BOLT_CURSOR_TTL", "9")]).unwrap().cursor_ttl, 5);
        assert_eq!(run("-p 7000", &[]).unwrap().port, 7000);
        assert_eq!(run("-p7001", &[]).unwrap().port, 7001);
    }

    #[test]
    fn a_value_that_is_not_a_number_in_range_names_its_setting() {
        for (cmd, env, name) in [
            ("--max-connections abc", vec![], "--max-connections"),
            ("--client-idle-timeout 5m", vec![], "--client-idle-timeout"),
            ("", vec![("BOLT_CURSOR_TTL", "soon")], "BOLT_CURSOR_TTL"),
            ("--port 70000", vec![], "--port"),
            ("--rate-limit -1", vec![], "--rate-limit"),
        ] {
            match run(cmd, &env) {
                Err(ConfigError::Invalid(m)) => assert!(m.contains(name), "{m}"),
                other => panic!("{cmd}: {other:?}"),
            }
        }
        assert_eq!(run("--threads 65", &[]).unwrap_err(),
                   ConfigError::Invalid("--threads must be between 0 and 64".into()));
    }

    #[test]
    fn unknown_and_removed_options_are_refused() {
        assert!(matches!(run("--http-port 8189", &[]), Err(ConfigError::Unknown(m)) if m.contains("unrecognized option")));
        assert!(matches!(run("-g 8189", &[]), Err(ConfigError::Unknown(m)) if m.contains("invalid option")));
        assert!(matches!(run("--gssapi-keytab /k", &[]), Err(ConfigError::Invalid(m)) if m.contains("GSSAPI")));
        assert!(matches!(run("", &[("BOLT_GSSAPI_KEYTAB", "/k")]), Err(ConfigError::Invalid(m)) if m.contains("BOLT_GSSAPI_KEYTAB")));
        assert!(matches!(run("--tls-ciphers HIGH", &[]), Err(ConfigError::Invalid(m)) if m.contains("cipher")));
        assert_eq!(run("--help", &[]).unwrap_err(), ConfigError::Help);
    }

    #[test]
    fn secrets_need_their_partner_and_are_never_empty() {
        assert!(matches!(run("--api-key k", &[]), Err(ConfigError::Invalid(m)) if m.contains("--api-key-role")));
        assert!(matches!(run("--jwt-secret s", &[]), Err(ConfigError::Invalid(m)) if m.contains("--jwt-audience")));
        assert!(matches!(run("--api-key-role r", &[("PLEXARIDB_API_KEY", "")]), Err(ConfigError::Invalid(_))));
        let c = run("--api-key k --api-key-role r", &[("PLEXARIDB_API_KEY", "other")]).unwrap();
        assert_eq!((c.api_key.as_deref(), c.api_key_from_command_line), (Some("k"), true));
    }

    #[test]
    fn the_help_documents_what_the_suites_read() {
        for t in ["--metrics-port", "--metrics-bind-address", "--tls-ca", "--tls-ciphers", "--tls-min-version",
                  "--tls-client-auth", "BOLT_TLS_CA", "BOLT_TLS_CIPHERS", "BOLT_TLS_MIN_VERSION",
                  "BOLT_TLS_CLIENT_AUTH", "--metrics-tls-cert", "--metrics-tls-key", "--metrics-tls-ca",
                  "PLEXARIDB_METRICS_BIND_ADDRESS"] {
            assert!(USAGE.contains(t), "{t}");
        }
        for gone in ["--http-port", "--cors", "--public-metrics", "PUBLIC_METRICS", "CORS", "--query-timeout",
                     "--max-request-size", "REST"] {
            assert!(!USAGE.contains(gone), "{gone}");
        }
    }

    #[test]
    fn an_on_off_variable_spells_a_truth_value_or_stops_the_server() {
        for (var, on) in [("BOLT_REQUIRE_TLS", "--require-tls"), ("BOLT_SLOW_LOG_NO_QUERY", "--slow-log-no-query")] {
            let read = |c: &Config| if var == "BOLT_REQUIRE_TLS" { c.require_tls } else { c.slow_log_no_query };
            for yes in ["1", "true", "TRUE", "on", "yes", " Yes "] {
                assert!(read(&run("", &[(var, yes)]).unwrap()), "{var}={yes}");
            }
            for no in ["", "0", "false", "off", "No"] {
                assert!(!read(&run("", &[(var, no)]).unwrap()), "{var}={no}");
            }
            assert!(!read(&run("", &[]).unwrap()), "{var} unset");
            // The flag turns the setting on whatever the variable says.
            assert!(read(&run(on, &[(var, "0")]).unwrap()), "{on} with {var}=0");
            // A value that is neither is refused and names the variable:
            // read as off, it would start a server without the protection.
            for bad in ["enabled", "y", "2", "10", "tru"] {
                match run("", &[(var, bad)]) {
                    Err(ConfigError::Invalid(m)) => assert!(m.contains(var), "{m}"),
                    _ => panic!("{var}={bad} was accepted"),
                }
            }
        }
    }

    #[test]
    fn secrets_leave_the_command_line() {
        let a = |v: &[&str]| v.iter().map(|s| s.to_string()).collect::<Vec<_>>();
        assert_eq!(secrets_out_of_args(&a(&["--port", "7687"])), None);
        let (kept, moved) = secrets_out_of_args(&a(&[
            "--api-key", "k1", "--port", "1", "--jwt-secret=s1", "-ak2", "--metrics-port", "2",
        ]))
        .unwrap();
        assert_eq!(kept, a(&["--port", "1", "--metrics-port", "2"]));
        // The last one given wins, as it would in the parser.
        assert_eq!(moved, vec![("PLEXARIDB_JWT_SECRET", "s1".to_string()), ("PLEXARIDB_API_KEY", "k2".to_string())]);
        let (kept, moved) = secrets_out_of_args(&a(&["-j", "s", "--api-key-file", "/f"])).unwrap();
        assert_eq!((kept, moved), (a(&["--api-key-file", "/f"]), vec![("PLEXARIDB_JWT_SECRET", "s".to_string())]));
        // A flag with no value stays, for the parser to refuse.
        assert_eq!(secrets_out_of_args(&a(&["--api-key"])), None);
    }
}

