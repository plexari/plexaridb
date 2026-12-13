# PlexariDB threat model (STRIDE)

This document is the formal threat-model companion to
[`playbook.md`](playbook.md).  The playbook catalogs bug *classes*
the codebase has actually hit; this document catalogs *adversary
goals* per interface and the codebase's mitigations.

STRIDE = Spoofing, Tampering, Repudiation, Information disclosure,
Denial of service, Elevation of privilege.

The model assumes:

- An attacker who has network access to one of the protocol surfaces
  (PostgreSQL wire, Bolt 7687, and the metrics port serving `GET /health`
  and `GET /metrics`).
- The attacker may or may not have valid credentials.  Where it
  matters, each row distinguishes.
- A multi-tenant deployment (single-tenant deployments inherit the
  controls but do not require the tenant-isolation rows).
- The PostgreSQL host operating system is trusted; container-escape
  / host-root attacks are out of scope (those belong to the
  PostgreSQL upstream + your container runtime, not PlexariDB).

## Surfaces in scope

| Surface | Component | Listener |
|---|---|---|
| **SQL** | PostgreSQL wire | port 5432 (libpq) |
| **Bolt** | Neo4j-compatible binary protocol | port 7687 |
| **Metrics** | HTTP `GET /health` and `GET /metrics` only | `--metrics-port` (off by default; binds 127.0.0.1 unless `--metrics-bind-address` is given; the install paths use 8080 on 0.0.0.0) |
| **mmap'd CSR** | Local file in PG data dir | not network-exposed |

The REST API over HTTP was removed on 2026-11-07, with its CORS layer and
its HTTP authentication.  Its JWT validation and API keys remain as Bolt
authentication, and the rows below that named REST now name Bolt or the
metrics port.

## STRIDE × Surface matrix

The full matrix is below.  Each cell points to playbook sections
(SEC-NN) where the controls live and to specific commits where
the relevant bug class was fixed.

### S — Spoofing (impersonation, identity confusion)

| Surface | Threat | Control | Playbook / status |
|---|---|---|---|
| SQL | Connection from an untrusted host | `pg_hba.conf` (PG built-in) | Out of scope (operator config) |
| SQL | Caller forges `current_user` mid-session | PG built-in: `current_user` is reserved, not settable | OK |
| Bolt | HELLO/LOGON forges credentials | An API key is compared in constant time with every configured key, with no early exit; a JWT's signature is verified before its claims are read; a secret is never logged (`bolt/src/auth.rs`) | [SEC-06](playbook.md#sec-06); `drivers/python/tests/test_bolt_auth.py` |
| Bolt | Client claims a different tenant via principal field | The principal names no role: an API key proves the role its map gives it, a JWT its `role` claim; the server switches to that role, verifies `current_user`, and refuses a privileged or unmapped role; the pool login is an unprivileged authenticator | `drivers/python/tests/test_bolt_auth.py`; `scripts/check-bolt-auth.sh` |
| Bolt | Bearer JWT forged | HS256 HMAC validation; `exp` / `nbf` / `iss` / `aud` all enforced via strict JSON-claim parser (`bolt/src/auth.rs`, `bolt/src/json.rs`) | [SEC-06](playbook.md#sec-06) |
| Bolt | API key replay | Constant-time compare, key rotated via operator config | [SEC-08](playbook.md#sec-08); related |
| Metrics | Anyone who reaches the port reads `/health` and `/metrics` | The listener checks no credential.  It binds loopback unless `--metrics-bind-address` is given, and the server logs a WARN at start when it binds beyond loopback without mTLS; `--metrics-tls-ca` requires a scraper certificate | Operator config: mTLS or network policy |

### T — Tampering (modification of data or messages in flight / at rest)

| Surface | Threat | Control | Playbook / status |
|---|---|---|---|
| SQL | Cypher → SQL injection via property names / labels | `quote_literal_cstr` / `quote_identifier` for all user-derived strings; hand-rolled escapers replaced | [SEC-01](playbook.md#sec-01), [SEC-11](playbook.md#sec-11); edce7ec3, 152cb688 |
| SQL | Tampering with security-control GUCs mid-session (SET, RESET, set_config NULL, RESET ALL, DISCARD ALL) | The scope settings are `PGC_SUSET` with `GUC_NO_RESET_ALL`: every change path refuses a role that is neither a superuser nor granted `SET`, and RESET ALL / DISCARD ALL leave them (`plexaridb_errors`) | [SEC-03](playbook.md#sec-03); src/runtime/guc/plexaridb_guc.c |
| Bolt | Tampering with chunk lengths to overflow buffer | The server is Rust: buffers are bounds-checked.  A message is refused past its cap before it is read, with a far smaller cap before authentication (`bolt/src/wire.rs`) | `bolt/src/wire.rs` tests |
| Bolt | Crafted packstream (deep nesting, lengths past the input) | The decoder caps nesting and checks every length against the bytes present; its tests feed it generated and mutated messages (`bolt/src/packstream.rs`, `make bolt-test`) | [SEC-04](playbook.md#sec-04) |
| Bolt | Map duplicate-key smuggling in HELLO / LOGON | A map keeps its duplicates in order and every read takes the first occurrence; JWT claims refuse a duplicate name | [SEC-09](playbook.md#sec-09) |
| mmap'd CSR | Tampered file → arbitrary read via OOB offset | Header offsets validated against file length before deref; UBSan alignment checks | [SEC-07](playbook.md#sec-07); f199d565, 0a06082c |
| mmap'd CSR | TOCTOU between header read and use | Single read into local struct, header re-checked before write | [SEC-07](playbook.md#sec-07) |

### R — Repudiation (denying an action)

| Surface | Threat | Control | Playbook / status |
|---|---|---|---|
| SQL | User denies executing a destructive query | PG built-in: pg_stat_statements / log_statement; the Bolt server's slow-query log writes the query through `sanitize` (`bolt/src/log.rs`), or omits it with `--slow-log-no-query` | [SEC-10](playbook.md#sec-10) — log injection prevented |
| Bolt | User denies authenticating | Every refused login is logged with the client's address (`bolt/src/session.rs`); secret never logged | [SEC-08](playbook.md#sec-08), [SEC-10](playbook.md#sec-10) |
| Bolt | Forged log lines via newline in user input | Every client string in a log line passes through `sanitize` (`bolt/src/log.rs`): printable ASCII only | [SEC-10](playbook.md#sec-10) |
| All | Lack of audit trail | Operator must configure PG `log_*` settings and forward to SIEM | Out of scope — operator config |

### I — Information disclosure (read of data not authorized to caller)

| Surface | Threat | Control | Playbook / status |
|---|---|---|---|
| SQL | Tenant A reads tenant B's nodes | RLS on `pdb_nodes` / `pdb_edges` filtered by the string `properties->'tenant_id'` against locked GUC `plexaridb.tenant_id` | [SEC-13](playbook.md#sec-13); see [multi-tenant.md](multi-tenant.md) |
| SQL | Tenant reads structural metadata (label counts, algorithm state) on auxiliary tables | **Gap (SEC-13a):** auxiliary tables lack RLS.  Mitigated by middleware-only deployment pattern | [SEC-13a](open-issues.md#sec-13a); doc'd |
| SQL | A role reads and writes the graph through a table of its own on the graph access method -- `CREATE TEMP TABLE ... USING pdb_graph_am` with the node, topology or payload columns (any login role, every PostgreSQL version) -- or through a heap of the node table's columns whose property reads became store reads, around the extension's grants, row security and triggers | The access method serves the store to the extension's three tables only, recognized by OID; any other relation on it is refused at CREATE (every relkind and route, superusers included); every access-method entry, the index access method, the key and column hooks, the reference and endpoint triggers and the drop hook ask that identity; the endpoint check is revoked from PUBLIC; the install refuses a schema another role created. Pinned by `plexaridb_graph_tam_skeleton` and TAP `001_extension_lifecycle.pl` | `scripts/check-store-relation-identity.sh` |
| SQL | A role holds an advisory lock on a key the extension's own locks used -- `pg_advisory_xact_lock(hashtext(...))` of a MERGE pattern or of `'pdb_edge_type_id'` -- and stalls every MERGE of that pattern or every new edge type, or learns from its own waits what other sessions merge | Every lock the extension takes is in its own advisory fields (`plexaridb.h`), never PostgreSQL's `pg_advisory_*` space; MERGE's lock carries the graph, and the edge-type registration's lock function is withheld from PUBLIC. Pinned by the isolation spec `merge_lock` | `scripts/check-merge-lock.sh` |
| SQL | A tenant role under row security reads another tenant's property with `pdb_node_key(<id>, 'k')`, or retags its own row past row security's WITH CHECK with an UPDATE inside a data-modifying CTE (the key rewrite read the store's old value) | The readers by id refuse under row security; the planner's rewrite targets `pdb_node_key_scan(_text)`, which take a `pdb_scan_token` SQL cannot construct, and runs only in SELECT query levels. Pinned by `plexaridb_node_props` | `scripts/check-store-row-security.sh` |
| SQL | A role declares a column definition list of other types for a C function returning record (`... AS t(a text, b text)`), and the server reads an integer as a pointer (a crash, or a read of its memory) or hands back a value of a type SQL cannot otherwise make | Such a function refuses a list that is not its own row type before it computes (`pdb_require_record_result`); `pdb_pagerank_stream` now declares its row type, so PostgreSQL refuses any list. Pinned by `plexaridb_node_props` | `scripts/check-record-result.sh` |
| SQL | APOC user-SQL escape hatch leaks RLS-protected rows | The extension withholds every function that runs its caller's SQL text from PUBLIC, and `pdb_grant_tenant_access` grants no function (`scripts/check-sql-text-runners.sh`; `plexaridb_tenant_isolation`) | [SEC-13b](open-issues.md#sec-13b); fixed |
| Cypher | A statement runs outside the session's scope (`tenant_id`, `allowed_labels`, `allowed_edge_types`, the ACL predicates, `allowed_operations`) through one entry point but not another | Every entry point builds its execution context through one initializer that reads every scoping setting, refusing one it cannot parse, and executes through one function that applies `allowed_operations`; the plan caches key on the scope. Pinned by `plexaridb_tenant_isolation` | `scripts/check-exec-context-scope.sh`; see [multi-tenant.md](multi-tenant.md#the-engines-scoping-settings) |
| Cypher | A tier or a write answers outside the statement's scope: a count over every tenant, an EXISTS that finds another tenant's node, a write by a forged `_id` | Every SQL read and write of the graph renders the scope through one builder; a tier that cannot apply it declines while any setting is set, and the store's readers refuse inside such a statement. Pinned by `plexaridb_tenant_isolation` (each tier's shape under each setting against the graph with the out-of-scope rows deleted, as a superuser and a tenant role; every out-of-scope row unchanged by a forged write) | `scripts/check-scope-tiers.sh`; see [multi-tenant.md](multi-tenant.md#the-engines-scoping-settings) |
| Cypher | A session setting renumbers node ids, and a read or write that takes a value's id as the tables' lands on another node -- another tenant's | No setting renumbers an id: a value's `_id`, `_start` and `_end` are the tables' ids, and the node-id offset setting is gone (the reserved `plexaridb` prefix refuses it). Pinned by `plexaridb_tenant_isolation`, with decoys at the ids a renumbering would read | `scripts/check-scope-tiers.sh` (rule 5) |
| Bolt | Error messages leak filesystem paths / internal state | A client hears a PostgreSQL error's primary message only, never its DETAIL, HINT or context (`map_error`, `bolt/src/session.rs`); the primary message itself is not rewritten | [SEC-15](playbook.md#sec-15) |
| Metrics | `/metrics` exposes graph data (label or type names) or query text | The output holds process, connection, pool, per-operation and plan-cache figures; every label value is the database name, escaped, or a fixed string; the per-label and per-type counts were removed | `scripts/check-metrics-labels.sh` |
| Bolt, Metrics | TLS cipher allows downgrade to RC4 / DES | rustls offers only TLS 1.2 and 1.3 with its AEAD, forward-secret suites; no cipher list is configurable (`--tls-ciphers` is refused at start) | [tls.md](tls.md) |

### D — Denial of service (resource exhaustion, crash, lockup)

| Surface | Threat | Control | Playbook / status |
|---|---|---|---|
| SQL | Pathological Cypher that crashes backend | cypher_smith: 0 crashes in 16k+ random queries (running; will document final at completion) | [SEC-04](playbook.md#sec-04); `make audit-smith` |
| SQL | Per-query memory leak → OOM after N queries | memory_profile: 0.00 KB/query slope over 5k iters parser-heavy workload | [`make audit-memory`](README.md) |
| SQL | Unbounded recursion in expression evaluator | Stack-depth check inherited from PG (`check_stack_depth`) | PG built-in |
| Bolt | Connection-flood DoS | `--max-connections`, `--max-conns-per-ip`, `--rate-limit`, a cap on unauthenticated connections per address, the authentication and TLS-handshake deadlines (`bolt/src/limits.rs`, `bolt/src/session.rs`); beyond that, the operator's load balancer and PG `max_connections` | Partly operator config |
| Metrics | Oversized or malformed request | A request is capped at 64 KB; a larger one, or a negative, non-numeric or oversized `Content-Length`, answers `400` | `bolt/src/metrics.rs` |
| mmap'd CSR | Crafted file → unbounded read | Bounds-checked offsets; UBSan-validated alignment | [SEC-07](playbook.md#sec-07) |

### E — Elevation of privilege

| Surface | Threat | Control | Playbook / status |
|---|---|---|---|
| SQL | Cypher injection escapes `pdb_cypher` shell | All user values quoted via `quote_literal_cstr` / `quote_identifier`; hand-rolled escapers eliminated | [SEC-01](playbook.md#sec-01), [SEC-11](playbook.md#sec-11) |
| SQL | Function search_path hijack (SECURITY DEFINER takeover) | Core extension has 11 SECURITY DEFINER funcs (`_pdb_*_maintain_*` trigger maintainers), all with `SET search_path = plexaridb, pg_catalog, pg_temp` (enforced by `scripts/ci/lint.sh`); `plexaridb` is owner-only so not a shadowing vector.  ~180 SECURITY INVOKER funcs use the same plexaridb-first path — tracked as SEC-14. | [SEC-14](playbook.md#sec-14); partial |
| SQL | GUC PGC_USERSET on a security-enforcement variable | Every scope setting (tenant_id, current_user_id, the label, type and operation lists, the traversal mode, the ACL predicates) is `PGC_SUSET` with `GUC_NO_RESET_ALL`, held there by `check-scope-settings.sh` | [SEC-03](playbook.md#sec-03) |
| Bolt | A secret that fails to load at startup elides auth | An unreadable secret file or an empty secret stops the server at start; with no credential it listens on loopback only unless `--insecure-open-access` | [SEC-08](playbook.md#sec-08) |
| Bolt | JWT bypass via "none" algorithm | HS256-only; algorithm field validated before HMAC compare | [SEC-06](playbook.md#sec-06) |
| Metrics | Path-traversal in HTTP file serving | No file-serving — the metrics port answers `/health` and `/metrics`, and `404` for every other path | N/A |
| All | Untrusted lib path in LD_LIBRARY_PATH | Out of scope — operator manages container env | Out of scope |

## Adversary scenarios (worked examples)

These ground the matrix in concrete attacker behavior.

### Scenario A — Authenticated tenant tries to read another tenant's data

**Goal:** disclosure.
**Capability:** valid PG credentials for `tenant_acme`.
**Approach:** issue raw SQL `SELECT * FROM plexaridb.pdb_nodes` and
  rely on the absence of RLS, OR `SET plexaridb.tenant_id = 'globex'`
  and rely on the GUC being settable.

**Defense path:**
1. RLS on `pdb_nodes` blocks the raw SELECT — only rows with
   `properties->'tenant_id' = to_jsonb(current_setting('plexaridb.tenant_id'))`
   (the tag as a JSON string) are visible.
2. `SET plexaridb.tenant_id = 'globex'`, and `RESET
   plexaridb.tenant_id`, error with "permission denied to set
   parameter": the setting is `PGC_SUSET`, and the tenant's role holds
   no `SET` grant on it.
3. `CREATE TEMP TABLE t (...) USING pdb_graph_am`, to read the store
   through a table of its own, is refused when it is created: the access
   method serves the extension's own tables only.

**Residual risk:** `pdb_node_graphs`, `pdb_label_counts`, etc. leak
structure (SEC-13a).  Mitigated by middleware-only deployment.

### Scenario B — Unauthenticated network attacker against Bolt

**Goal:** RCE or crash via crafted packstream.
**Capability:** TCP connection to port 7687.
**Approach:** send malformed HELLO, chunk-size manipulation,
  oversized strings, deep nesting.

**Defense path:**
1. No request is honoured before HELLO or LOGON proves the credentials:
   any other message is refused and the connection closed, on Bolt 4.4,
   5.0 and 5.1+ alike, including after a failed login and a RESET
   (`drivers/python/tests/test_bolt_auth.py`, `scripts/check-bolt-auth.sh`).
2. Before a login succeeds a connection holds no PostgreSQL connection,
   may send only small messages, and must finish within the
   authentication deadline (`--auth-timeout`; `bolt/src/session.rs`).
3. The server is Rust; the PackStream decoder caps nesting and checks
   every length against the input ([SEC-04](playbook.md#sec-04)).
4. The decoder's tests feed it generated and mutated messages
   (`bolt/src/packstream.rs`, `make bolt-test`).

**Residual risk:** unauthenticated attacker can still cause TCP/SSL
handshake load (DoS).  Operator mitigates with rate-limiting at LB.

### Scenario C — Authenticated Bolt user tries privilege escalation

**Goal:** call `apoc_periodic_iterate` to write outside RLS.
**Capability:** valid Bolt bearer JWT for a read-only tenant.
**Approach:** issue `apoc_periodic_iterate(' MATCH ... ',
  'DELETE ...', ...)`.

**Defense path:**
1. The extension withholds `apoc_periodic_iterate`, like every
   function that runs its caller's SQL text, from PUBLIC, and
   `pdb_grant_tenant_access` grants no function: the tenant's call is
   refused (permission denied), directly or through a Cypher `CALL`.
2. Should a role the tenant's sessions run as hold it anyway (the
   owner, or a role granted it), RLS still applies to the write when
   that role does not bypass row security: it hits RLS WITH CHECK.

**Residual risk:** a deployment that runs tenants' statements as the
owner or as a role granted the runners.  The multi-tenant guide
requires a non-owner middleware role and grants the runners to no
such role.

## Coverage gaps and what's next

This threat model is **complete for the surfaces and adversary
classes listed above**.  Known gaps:

1. **Cryptographic primitive review** — we trust ring's HMAC (called
   directly for a token's signature) and rustls; not
   independently verified for our constant-time / side-channel
   requirements.  See [open-issues.md](open-issues.md).
2. **Side-channel timing** — no formal analysis of constant-time
   compare beyond the obvious `memcmp` → custom-loop replacements.
3. **Per-tenant RLS on auxiliary tables** — tracked as future
   architecture work in SEC-13a.
3a. **The engine's scoping settings do not scope SQL run directly.**
   `plexaridb.tenant_id`, `allowed_labels`, `allowed_edge_types` and the
   ACL predicates apply to Cypher execution only. Under them a
   statement reaches only the SQL functions the scope can hold (nested
   Cypher, the functions computed from their arguments, and the apoc
   degree, endpoint and label functions the engine answers itself); a
   `CALL` of an algorithm or another SQL function is refused. Called from
   SQL by a superuser, an owner or a `BYPASSRLS` role, the algorithms and
   the other SQL functions read every tenant's graph. Row security is the
   control for tenant roles, and the multi-tenant guide's grants deny them
   the algorithms.
4. **Formal verification** — no model-checked or proof-carrying
   components.  Out of scope.
5. **Hardware side-channel (Spectre/Meltdown class)** — relies on
   OS/CPU vendor mitigations.  Out of scope.

When a new surface is added (a new protocol listener, a new
SECURITY DEFINER function, a new on-disk format), update this
file's STRIDE matrix as part of the change.

## Cross-references

- [`playbook.md`](playbook.md) — bug-class catalog
- [`multi-tenant.md`](multi-tenant.md) — deployment guide
- [`open-issues.md`](open-issues.md) — NEEDS_HUMAN_REVIEW items
- [`README.md`](README.md) — index / on-ramp
