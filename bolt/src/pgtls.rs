// Copyright (c) The PlexariDB Authors
//
// This file is part of PlexariDB and is licensed under
// the Apache License 2.0. See LICENSE and NOTICE in the repository root.
//
// SPDX-License-Identifier: Apache-2.0

//! TLS to PostgreSQL, with libpq's sslmode meanings:
//!
//! - disable, allow: no TLS (allow is taken as disable: it never insists).
//! - prefer (the default), require: TLS when the server offers it (require
//!   insists on it), the certificate unchecked -- unless sslrootcert names a
//!   CA file, when require checks the chain as verify-ca does, as libpq does.
//! - verify-ca: the chain must lead to sslrootcert's CA.
//! - verify-full: that, and the certificate must name the host.
//!
//! A Unix socket takes no TLS whatever the mode, as in libpq.  tokio-postgres
//! parses only disable, prefer and require, and no sslrootcert, so the
//! connection string's two settings are taken out of it here and the checks
//! are made by this connector.  PGSSLMODE and PGSSLROOTCERT stand in for
//! settings the string leaves out, as in libpq.

use std::future::Future;
use std::io;
use std::pin::Pin;
use std::sync::{Arc, OnceLock};
use std::task::{Context, Poll};

use rustls::client::danger::{HandshakeSignatureValid, ServerCertVerified, ServerCertVerifier};
use rustls::client::WebPkiServerVerifier;
use rustls::pki_types::{CertificateDer, ServerName, UnixTime};
use rustls::{CertificateError, ClientConfig, DigitallySignedStruct, SignatureScheme};
use tokio::io::{AsyncRead, AsyncWrite, ReadBuf};
use tokio_postgres::tls::{ChannelBinding, MakeTlsConnect, TlsConnect, TlsStream};

#[derive(Clone, Copy, PartialEq, Debug)]
pub enum Check {
    /// TLS without a check of the certificate.
    None,
    /// Check the certificate chain but not the host name.
    Ca,
    /// Check the certificate chain and the host name.
    Full,
}

/// A connection string with its sslmode and sslrootcert settings taken out.
#[derive(Debug, PartialEq)]
pub struct Split {
    pub rest: String,
    pub mode: Option<String>,
    pub rootcert: Option<String>,
}

/// Splits a key=value connection string or a postgres:// URL.
pub fn split(connstr: &str) -> Split {
    let mut mode = None;
    let mut rootcert = None;
    let trimmed = connstr.trim_start();
    if trimmed.starts_with("postgres://") || trimmed.starts_with("postgresql://") {
        let (base, query) = match connstr.split_once('?') {
            Some((b, q)) => (b, q),
            None => (connstr, ""),
        };
        let mut kept = Vec::new();
        for pair in query.split('&').filter(|p| !p.is_empty()) {
            match pair.split_once('=') {
                Some(("sslmode", v)) => mode = Some(v.to_string()),
                Some(("sslrootcert", v)) => rootcert = Some(v.to_string()),
                _ => kept.push(pair),
            }
        }
        let rest = if kept.is_empty() { base.to_string() } else { format!("{base}?{}", kept.join("&")) };
        return Split { rest, mode, rootcert };
    }
    // key = value pairs; a value may be single-quoted with backslash escapes.
    let b = connstr.as_bytes();
    let mut i = 0;
    let mut rest = String::new();
    while i < b.len() {
        while i < b.len() && b[i].is_ascii_whitespace() {
            i += 1;
        }
        if i >= b.len() {
            break;
        }
        let start = i;
        while i < b.len() && b[i] != b'=' && !b[i].is_ascii_whitespace() {
            i += 1;
        }
        let key = &connstr[start..i];
        while i < b.len() && b[i].is_ascii_whitespace() {
            i += 1;
        }
        if i < b.len() && b[i] == b'=' {
            i += 1;
        }
        while i < b.len() && b[i].is_ascii_whitespace() {
            i += 1;
        }
        let vstart = i;
        let mut value = String::new();
        if i < b.len() && b[i] == b'\'' {
            i += 1;
            while i < b.len() && b[i] != b'\'' {
                if b[i] == b'\\' && i + 1 < b.len() {
                    i += 1;
                }
                let ch = connstr[i..].chars().next().unwrap();
                value.push(ch);
                i += ch.len_utf8();
            }
            i += 1;
        } else {
            while i < b.len() && !b[i].is_ascii_whitespace() {
                i += 1;
            }
            value.push_str(&connstr[vstart..i]);
        }
        match key {
            "sslmode" => mode = Some(value),
            "sslrootcert" => rootcert = Some(value),
            _ => {
                if !rest.is_empty() {
                    rest.push(' ');
                }
                rest.push_str(&connstr[start..i.min(b.len())]);
            }
        }
    }
    Split { rest, mode, rootcert }
}

/// Maps an sslmode to tokio-postgres's mode and the check this connector
/// makes.  Refuses a mode it does not know, and a verifying mode with no
/// CA file.
pub fn plan(mode: &str, rootcert: Option<&str>) -> Result<(tokio_postgres::config::SslMode, Check), String> {
    use tokio_postgres::config::SslMode;
    Ok(match (mode, rootcert) {
        ("disable" | "allow", _) => (SslMode::Disable, Check::None),
        ("prefer", _) => (SslMode::Prefer, Check::None),
        ("require", None) => (SslMode::Require, Check::None),
        ("require", Some(_)) => (SslMode::Require, Check::Ca),
        ("verify-ca" | "verify-full", None) => {
            return Err(format!("--pg-connstr: sslmode={mode} needs sslrootcert, the CA file to check the server against"));
        }
        ("verify-ca", Some(_)) => (SslMode::Require, Check::Ca),
        ("verify-full", Some(_)) => (SslMode::Require, Check::Full),
        (other, _) => return Err(format!("--pg-connstr: invalid sslmode \"{other}\"")),
    })
}

/// Accepts the certificate the server shows (prefer, and require without a
/// CA), or its chain without its name (verify-ca); signatures are checked
/// either way.
#[derive(Debug)]
struct Lenient {
    chain: Option<Arc<WebPkiServerVerifier>>,
    provider: Arc<rustls::crypto::CryptoProvider>,
}

impl ServerCertVerifier for Lenient {
    fn verify_server_cert(
        &self,
        end_entity: &CertificateDer<'_>,
        intermediates: &[CertificateDer<'_>],
        server_name: &ServerName<'_>,
        ocsp: &[u8],
        now: UnixTime,
    ) -> Result<ServerCertVerified, rustls::Error> {
        let Some(chain) = &self.chain else { return Ok(ServerCertVerified::assertion()) };
        match chain.verify_server_cert(end_entity, intermediates, server_name, ocsp, now) {
            Err(rustls::Error::InvalidCertificate(
                CertificateError::NotValidForName | CertificateError::NotValidForNameContext { .. },
            )) => Ok(ServerCertVerified::assertion()),
            other => other,
        }
    }

    fn verify_tls12_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls12_signature(message, cert, dss, &self.provider.signature_verification_algorithms)
    }

    fn verify_tls13_signature(
        &self,
        message: &[u8],
        cert: &CertificateDer<'_>,
        dss: &DigitallySignedStruct,
    ) -> Result<HandshakeSignatureValid, rustls::Error> {
        rustls::crypto::verify_tls13_signature(message, cert, dss, &self.provider.signature_verification_algorithms)
    }

    fn supported_verify_schemes(&self) -> Vec<SignatureScheme> {
        self.provider.signature_verification_algorithms.supported_schemes()
    }
}

/// tokio-postgres's TLS connector.  It has no configuration only when the
/// mode is disable (or the host a Unix socket), when no TLS is tried.
#[derive(Clone)]
pub struct PgTls {
    cfg: Option<Arc<ClientConfig>>,
}

static CONNECTOR: OnceLock<PgTls> = OnceLock::new();

/// Returns the process's connector.  Cancel requests use it, because a
/// cancel request goes over the same TLS as the connection it cancels.
pub fn connector() -> PgTls {
    CONNECTOR.get().cloned().unwrap_or(PgTls { cfg: None })
}

pub fn install(t: PgTls) {
    let _ = CONNECTOR.set(t);
}

impl PgTls {
    pub fn new(check: Check, rootcert: Option<&str>, enabled: bool) -> Result<PgTls, String> {
        if !enabled {
            return Ok(PgTls { cfg: None });
        }
        let provider = crate::tls::provider();
        let builder = ClientConfig::builder_with_provider(provider.clone())
            .with_safe_default_protocol_versions()
            .map_err(|e| format!("PostgreSQL TLS: {e}"))?;
        let roots = match rootcert {
            Some(path) => Some(Arc::new(crate::tls::roots(path)?)),
            None => None,
        };
        let cfg = match (check, roots) {
            (Check::Full, Some(r)) => builder
                .with_webpki_verifier(
                    WebPkiServerVerifier::builder_with_provider(r, provider.clone())
                        .build()
                        .map_err(|e| format!("PostgreSQL TLS: {e}"))?,
                )
                .with_no_client_auth(),
            (Check::Ca, Some(r)) => {
                let chain = WebPkiServerVerifier::builder_with_provider(r, provider.clone())
                    .build()
                    .map_err(|e| format!("PostgreSQL TLS: {e}"))?;
                builder
                    .dangerous()
                    .with_custom_certificate_verifier(Arc::new(Lenient { chain: Some(chain), provider }))
                    .with_no_client_auth()
            }
            _ => builder
                .dangerous()
                .with_custom_certificate_verifier(Arc::new(Lenient { chain: None, provider }))
                .with_no_client_auth(),
        };
        Ok(PgTls { cfg: Some(Arc::new(cfg)) })
    }
}

pub struct PgTlsConnect {
    cfg: Option<Arc<ClientConfig>>,
    name: Option<ServerName<'static>>,
}

impl<S> MakeTlsConnect<S> for PgTls
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    type Stream = PgTlsStream<S>;
    type TlsConnect = PgTlsConnect;
    type Error = io::Error;

    fn make_tls_connect(&mut self, domain: &str) -> Result<PgTlsConnect, io::Error> {
        // A Unix socket's "domain" is its directory, so there is no name
        // to check.
        let name = ServerName::try_from(domain.to_string()).ok();
        Ok(PgTlsConnect { cfg: self.cfg.clone(), name })
    }
}

impl<S> TlsConnect<S> for PgTlsConnect
where
    S: AsyncRead + AsyncWrite + Unpin + Send + 'static,
{
    type Stream = PgTlsStream<S>;
    type Error = io::Error;
    type Future = Pin<Box<dyn Future<Output = Result<PgTlsStream<S>, io::Error>> + Send>>;

    fn connect(self, stream: S) -> Self::Future {
        Box::pin(async move {
            let cfg = self.cfg.ok_or_else(|| io::Error::other("TLS is not configured"))?;
            let name = self.name.ok_or_else(|| io::Error::other("no host name for the TLS handshake"))?;
            let s = tokio_rustls::TlsConnector::from(cfg).connect(name, stream).await?;
            Ok(PgTlsStream(s))
        })
    }
}

pub struct PgTlsStream<S>(tokio_rustls::client::TlsStream<S>);

impl<S: AsyncRead + AsyncWrite + Unpin> AsyncRead for PgTlsStream<S> {
    fn poll_read(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &mut ReadBuf<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.0).poll_read(cx, buf)
    }
}

impl<S: AsyncRead + AsyncWrite + Unpin> AsyncWrite for PgTlsStream<S> {
    fn poll_write(mut self: Pin<&mut Self>, cx: &mut Context<'_>, buf: &[u8]) -> Poll<io::Result<usize>> {
        Pin::new(&mut self.0).poll_write(cx, buf)
    }
    fn poll_flush(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.0).poll_flush(cx)
    }
    fn poll_shutdown(mut self: Pin<&mut Self>, cx: &mut Context<'_>) -> Poll<io::Result<()>> {
        Pin::new(&mut self.0).poll_shutdown(cx)
    }
}

impl<S: AsyncRead + AsyncWrite + Unpin> TlsStream for PgTlsStream<S> {
    /// SCRAM's channel binding needs the certificate's hash; without it the
    /// SCRAM-SHA-256 exchange (not -PLUS) runs, as with libpq's
    /// channel_binding=prefer when binding is not offered.
    fn channel_binding(&self) -> ChannelBinding {
        ChannelBinding::none()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_ssl_settings_come_out_of_the_string() {
        let s = split("host=db sslmode=verify-full  sslrootcert='/etc/ca dir/r\\'s.pem' dbname=x");
        assert_eq!(s.rest, "host=db dbname=x");
        assert_eq!(s.mode.as_deref(), Some("verify-full"));
        assert_eq!(s.rootcert.as_deref(), Some("/etc/ca dir/r's.pem"));
        let s = split("dbname = plexaridb host=/var/run/postgresql");
        assert_eq!(s.rest, "dbname = plexaridb host=/var/run/postgresql");
        assert_eq!(s.mode, None);
        let s = split("postgresql://u@db/x?sslmode=require&application_name=b&sslrootcert=/ca.pem");
        assert_eq!(s.rest, "postgresql://u@db/x?application_name=b");
        assert_eq!(s.mode.as_deref(), Some("require"));
        assert_eq!(s.rootcert.as_deref(), Some("/ca.pem"));
    }

    #[test]
    fn modes_plan_as_libpq() {
        use tokio_postgres::config::SslMode;
        assert_eq!(plan("disable", None).unwrap(), (SslMode::Disable, Check::None));
        assert_eq!(plan("require", None).unwrap(), (SslMode::Require, Check::None));
        assert_eq!(plan("require", Some("c")).unwrap(), (SslMode::Require, Check::Ca));
        assert_eq!(plan("verify-full", Some("c")).unwrap(), (SslMode::Require, Check::Full));
        assert!(plan("verify-ca", None).is_err());
        assert!(plan("sometimes", None).is_err());
    }
}
