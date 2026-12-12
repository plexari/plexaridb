// Copyright (c) The PlexariDB Authors
//
// This file is part of PlexariDB and is licensed under
// the Apache License 2.0. See LICENSE and NOTICE in the repository root.
//
// SPDX-License-Identifier: Apache-2.0

//! TLS for the Bolt and metrics ports, built on rustls.  The server offers
//! rustls's fixed set of modern cipher suites (AEAD (authenticated
//! encryption with associated data) ciphers with forward secrecy), at
//! least TLS 1.2, no session tickets and no renegotiation.  A client
//! certificate, when the server asks for one, only admits the connection:
//! it does not choose or prove a database role.  rustls requires a client
//! certificate's extended key usage to include clientAuth.

use std::os::unix::fs::PermissionsExt;
use std::sync::Arc;

use rustls::pki_types::pem::PemObject;
use rustls::pki_types::{CertificateDer, PrivateKeyDer};
use rustls::server::WebPkiClientVerifier;
use rustls::{RootCertStore, ServerConfig};

use crate::config::ClientAuth;

pub fn provider() -> Arc<rustls::crypto::CryptoProvider> {
    Arc::new(rustls::crypto::ring::default_provider())
}

fn certs(path: &str) -> Result<Vec<CertificateDer<'static>>, String> {
    let certs: Result<Vec<_>, _> = CertificateDer::pem_file_iter(path)
        .map_err(|e| format!("TLS: cannot read certificate {path}: {e}"))?
        .collect();
    let certs = certs.map_err(|e| format!("TLS: bad certificate in {path}: {e}"))?;
    if certs.is_empty() {
        return Err(format!("TLS: no certificate in {path}"));
    }
    Ok(certs)
}

fn key(path: &str) -> Result<PrivateKeyDer<'static>, String> {
    if let Ok(md) = std::fs::metadata(path) {
        if md.permissions().mode() & 0o077 != 0 {
            crate::warn!("TLS: the key file {path} is readable by its group or others; chmod 600 it");
        }
    }
    PrivateKeyDer::from_pem_file(path).map_err(|e| format!("TLS: cannot read key {path}: {e}"))
}

pub fn roots(path: &str) -> Result<RootCertStore, String> {
    let mut r = RootCertStore::empty();
    for c in certs(path)? {
        r.add(c).map_err(|e| format!("TLS: bad CA certificate in {path}: {e}"))?;
    }
    Ok(r)
}

/// Builds the TLS configuration for one listening port from PEM files.
/// A `client_auth` other than None needs `ca`, the certificate authorities
/// a client certificate must chain to; `min_13` refuses TLS 1.2.
pub fn server_config(
    cert: &str,
    key_path: &str,
    ca: Option<&str>,
    client_auth: ClientAuth,
    min_13: bool,
) -> Result<Arc<ServerConfig>, String> {
    let p = provider();
    let versions: &[&rustls::SupportedProtocolVersion] =
        if min_13 { &[&rustls::version::TLS13] } else { &[&rustls::version::TLS12, &rustls::version::TLS13] };
    let builder = ServerConfig::builder_with_provider(p.clone())
        .with_protocol_versions(versions)
        .map_err(|e| format!("TLS: {e}"))?;
    let builder = match (client_auth, ca) {
        (ClientAuth::None, _) => builder.with_no_client_auth(),
        (_, None) => return Err("--tls-client-auth optional or required needs --tls-ca".into()),
        (mode, Some(ca)) => {
            let v = WebPkiClientVerifier::builder_with_provider(Arc::new(roots(ca)?), p.clone());
            let v = if mode == ClientAuth::Optional { v.allow_unauthenticated() } else { v };
            builder.with_client_cert_verifier(v.build().map_err(|e| format!("TLS: {e}"))?)
        }
    };
    let mut cfg = builder
        .with_single_cert(certs(cert)?, key(key_path)?)
        .map_err(|e| format!("TLS: the certificate and key do not match: {e}"))?;
    cfg.send_tls13_tickets = 0;
    cfg.alpn_protocols = vec![];
    Ok(Arc::new(cfg))
}
