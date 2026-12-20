# TLS hardening

PlexariDB's Bolt server (`plexaridb-bolt`) and its metrics port terminate
TLS directly, with rustls (the ring crypto provider).  The server also
speaks TLS to PostgreSQL when its connection string asks for it.  This
document is the operator's reference for the protocol version, the
certificate-auth model, and the connection to PostgreSQL.

The defaults are safe for a non-regulated single-tenant deployment.
This guide is for operators who need to satisfy a specific compliance
framework (SOC 2, FedRAMP, HIPAA, PCI-DSS) or who run multi-tenant
workloads where TLS configuration is part of the threat model.

## TL;DR

For most hardened deployments:

```bash
plexaridb-bolt \
    --require-tls \
    --tls-cert /etc/plexaridb/server.crt \
    --tls-key  /etc/plexaridb/server.key \
    --tls-min-version 1.2
```

For FedRAMP-class deployments, raise the floor:

```bash
plexaridb-bolt \
    --require-tls \
    --tls-cert /etc/plexaridb/server.crt \
    --tls-key  /etc/plexaridb/server.key \
    --tls-min-version 1.3 \
    --tls-ca   /etc/plexaridb/ca.crt \
    --tls-client-auth required
```

Each TLS flag above also has an environment-variable equivalent
(`BOLT_REQUIRE_TLS` and the `BOLT_TLS_*` names; the metrics port's are
`PLEXARIDB_METRICS_TLS_*`) so
paths can be supplied without arg-string exposure; a flag given on the
command line wins over its variable.  `BOLT_REQUIRE_TLS` takes `1`,
`true`, `on` or `yes` (and `0`, `false`, `off`, `no` or nothing); any
other value stops the server at start.  So does a TLS setting with
nothing to act on: `--require-tls`, `--tls-client-auth optional` or
`required`, or `--tls-ca` without the Bolt certificate;
`--tls-min-version 1.3` with no certificate for either port; `--tls-ca`
while client certificates are not asked for; and `--metrics-tls-ca`
without the metrics port's own certificate.  See `plexaridb-bolt --help` for
the full list.

## Cipher suites

The server offers rustls's fixed set of modern suites and nothing else:
AEAD ciphers (AES-GCM, ChaCha20-Poly1305) with ephemeral (ECDHE) key
exchange, so every suite has forward secrecy.  RC4, DES, 3DES, MD5,
SHA-1 MACs, CBC modes, export-grade, anonymous, null-encryption, PSK
and static-RSA key exchange are not implemented in rustls, so they
cannot be negotiated.

There is no cipher-list setting.  `--tls-ciphers` (and
`BOLT_TLS_CIPHERS`) is refused at start, so a configuration written for
a cipher string fails loudly rather than being silently ignored.

### Compliance-framework cross-reference

| Framework | Minimum protocol | Required exclusions |
|---|---|---|
| SOC 2 (general practice) | TLS 1.2 | RC4, DES, 3DES, MD5, EXPORT, anon |
| FedRAMP Moderate (NIST SP 800-52r2) | TLS 1.2; TLS 1.3 preferred | SHA-1 in handshake, RC4, DES, 3DES, EXPORT, anon, static-RSA key exchange |
| PCI-DSS 4.0 | TLS 1.2 (TLS 1.0/1.1 forbidden) | Same as SOC 2 plus must support forward secrecy |
| HIPAA (NIST SP 800-66r2) | TLS 1.2 | RC4, DES, 3DES, MD5, EXPORT |

None of the excluded primitives can be negotiated (see above); the
protocol floor is `--tls-min-version`.

### Generating an audit-friendly cipher report

Auditors typically want a list of cipher suites the server will
actually negotiate.  Capture it from the running server rather than
from this document:

```bash
nmap --script ssl-enum-ciphers -p 7687 <host>
testssl.sh --severity HIGH <host>:7687
```

Both tools enumerate accepted suites by handshake probing.

## Minimum protocol version

Default: TLS 1.2.  Set via `--tls-min-version 1.2` or `1.3`
(`BOLT_TLS_MIN_VERSION`); any other value stops the server at start.

- **TLS 1.0 / 1.1 are not negotiable.**  rustls does not implement them.
- **TLS 1.2** is the floor for SOC 2 / PCI-DSS 4.0 / HIPAA.
- **TLS 1.3** is preferred for FedRAMP Moderate and any deployment
  with forward-secrecy requirements.

Raising the floor from 1.2 to 1.3 locks out clients that cannot speak
TLS 1.3.  Verify your driver matrix before flipping the switch.

## Certificate and key file handling

```bash
--tls-cert FILE   # PEM-encoded server certificate (chain if needed)
--tls-key  FILE   # PEM-encoded private key
--tls-ca   FILE   # PEM-encoded CA bundle for client-cert verification (mTLS)
```

- The server reads them at startup; a file it cannot read, or a key
  that does not match the certificate, stops it.  No SIGHUP reload —
  restart the process to rotate the cert.
- The private key file should be `chmod 600`, owned by the server's
  user.  The server logs a warning if the key file is readable by its
  group or others but does not fail to start (compatibility with
  containerized deployments where file permissions are inherited from
  the build).
- For automated rotation, point the symlink at the new cert and
  restart.  No certificate hot-reload primitive currently exists.
- The metrics port takes its own certificate with `--metrics-tls-cert`
  / `--metrics-tls-key` (and `--metrics-tls-ca` for mTLS); without
  them it uses the Bolt certificate when TLS is on.

## Mutual TLS (mTLS)

```bash
--tls-ca /path/to/ca.crt
--tls-client-auth {none|optional|required}
```

| Mode | Behavior |
|---|---|
| `none` (default) | Client certificate is not requested. |
| `optional` | Server requests a client cert; a client may present none.  A certificate that is presented must verify against `--tls-ca`. |
| `required` | Client must present a cert signed by `--tls-ca`; handshake fails otherwise. |

A client certificate is a gate, not a credential: it proves no role.
The Bolt session still authenticates with an API key or a JWT and runs
as the role that credential proves.  rustls also requires the
certificate's extended key usage, when present, to allow client
authentication.

mTLS is the recommended access control for service-to-service Bolt
traffic (e.g. a middleware container pool talking to PlexariDB).
Combine with `--require-tls` to refuse any plaintext connection.

## Renegotiation, session tickets, compression

The TLS configuration (`bolt/src/tls.rs`) is fixed:

- **No renegotiation.**  rustls does not implement it.
- **No session tickets.**  The server sends no TLS 1.3 tickets.
- **No compression.**  rustls does not implement TLS compression, so
  CRIME (CVE-2012-4929) does not apply.
- **A handshake deadline.**  A connection whose TLS handshake takes
  longer than `--tls-handshake-timeout` seconds is closed.

No flag controls the first three.

## TLS to PostgreSQL

The server's connections to PostgreSQL (`--pg-connstr`) take libpq's
`sslmode` meanings (`bolt/src/pgtls.rs`):

| `sslmode` | Behavior |
|---|---|
| `disable`, `allow` | No TLS. |
| `prefer` (default) | TLS when the server offers it, the certificate not checked. |
| `require` | TLS, refused without it; the certificate is not checked unless `sslrootcert` names a CA file, when the chain is checked as for `verify-ca`. |
| `verify-ca` | TLS, and the certificate's chain must lead to the CA in `sslrootcert`. |
| `verify-full` | As `verify-ca`, and the certificate must name the host. |

- `PGSSLMODE` and `PGSSLROOTCERT` stand in for settings the connection
  string leaves out, and `PGHOST`, `PGPORT`, `PGUSER`, `PGPASSWORD` and
  `PGDATABASE` likewise, as in libpq.
- A Unix-socket connection takes no TLS whatever the mode, as in libpq.
- SCRAM channel binding (`SCRAM-SHA-256-PLUS`) is not offered: under
  SCRAM the server authenticates with `SCRAM-SHA-256`, as libpq does
  with `channel_binding=prefer` when binding is not available.
- Client certificates to PostgreSQL (`sslcert`, `sslkey`) are not
  supported.

The PostgreSQL server's own TLS settings remain `postgresql.conf` /
`pg_hba.conf`; require `hostssl` there to make TLS mandatory from the
server's side too.

## What this hardening does NOT cover

- **Outbound HTTPS** (webhook calls from extension functions to
  external services).  PlexariDB does not initiate outbound TLS today;
  if a future feature does, it gets its own threat-model entry.
- **Application-layer authentication.**  TLS confirms channel
  integrity and peer identity (with mTLS); it does not authenticate
  the *application user*.  Pair with JWT (`--jwt-issuer` /
  `--jwt-audience`)
  or API-key auth for application-layer identity.

## Cross-references

- [multi-tenant.md — setup checklist](multi-tenant.md#setup-checklist) (item: TLS enabled for client→middleware)
- [threat-model.md](threat-model.md) (network-tier threats)
- `bolt/src/tls.rs` (the Bolt and metrics TLS configuration)
- `bolt/src/pgtls.rs` (TLS to PostgreSQL)
