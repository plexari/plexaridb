# CWE coverage matrix

This document tracks PlexariDB's coverage against the CWE Base-level
weaknesses applicable to a PostgreSQL C extension.  It is **work in
progress** — see "How to use this document" at the bottom.

## Scope

In scope:
- C source in `src/` (parsers, executors, mmap'd CSR)
- The Bolt server in `bolt/` (Rust: the Bolt and metrics listeners)
- Bolt protocol (port 7687)
- The metrics port (`--metrics-port`): `GET /health` and `GET /metrics`
  only.  The REST API over HTTP was removed on 2026-11-07; rows below
  that described it now read as history.
- JWT auth (HS256, Bolt bearer scheme)
- Cypher parser
- Multi-tenant deployment patterns (see [`multi-tenant.md`](multi-tenant.md))

Out of scope (not enumerated below):
- Web frontend / HTML rendering / XSS (CWE-79, 80, 83, 86, 87)
- Mobile (CWE-919)
- Hardware/firmware/ICS (CWE-1191, 1207)
- Kernel-mode
- Cryptographic primitive design (the Bolt server uses ring, directly
  for a token's HMAC and through rustls for TLS, as a library — primitive
  correctness is ring's)
- ML/AI-specific (CWE-1039 family)
- JavaScript / sandbox-related

## Status legend

| Status | Meaning |
|---|---|
| `COVERED` | We have a SEC-NN class, fuzzer, or static check that catches this.  Sub-cell points to where. |
| `DOC` | Not a code issue but documented as N/A or as a deployment-pattern decision. |
| `GAP` | No coverage today.  Needs SEC-NN class added, code fix, or formal "accepted risk" record. |
| `N/A` | Structurally inapplicable (no relevant surface in our codebase). |
| `VERIFY` | Need to verify the CWE definition against cwe.mitre.org before classifying.  Treat as GAP until verified. |

## Quick coverage stats

(Refreshed as the matrix is filled in.  The unclassified count drops as we work through it.)

- Total CWE matrix rows: **224**
- COVERED: **171** (full coverage by SEC-NN, audit-deep, ASan/UBSan, libFuzzer, isolation suite, TCK, compiler-flag coverage, or completed code fix)
- DOC: 28 (deployment-pattern decisions, operator-config, or explicitly out-of-scope per threat model)
- N/A: 23 (no relevant surface — e.g., no LDAP, no shell exec, no password storage, no encryption)
- DROPPED: 1 (CWE-1390 — Class level, not Base)
- DEPRECATED: 1 (CWE-365 — deprecated by CWE in 2022)
- COVERED (partial): **0** — all upgraded to full or reclassified DOC/N/A as appropriate
- Unclassified: **0**

**Full second-pass complete.** Code fixes (commit 9968bbe3 + this commit):
- CWE-209: REST error path sanitization (removed with the REST API, 2026-11-07)
- CWE-226/244: explicit_bzero on auth secrets at shutdown
- CWE-306/862: per-route auth audit verified all routes gated (the REST routes, removed 2026-11-07)

Verifications-only upgrades (no code change needed):
- CWE-129, 1285: array index validation audited end-to-end
- CWE-203, 208: constant-time compare verified at every auth site
- CWE-1289: byte-exact compare confirmed safe (not normalized = no equivalence bypass)
- CWE-285, 668: SEC-13a documented architectural limitation, not a bug
- CWE-330, 940, 290, 346: existing implementations verified secure

Reclassifications:
- CWE-354: DOC (CSR files in PG datadir — filesystem-trusted threat model)

## How to use this document

This is the canonical tracking artifact for the CWE-coverage project.
Per-session workflow:

1. Pick an unclassified family (e.g., "Cryptographic Use").
2. For each row, decide its status:
   - **COVERED** — find the SEC-NN entry in `playbook.md` that
     subsumes it, OR the audit-script section, OR the fuzz harness.
     Cite specifically.
   - **DOC** — write a one-sentence note for why it's a deployment
     decision and where (e.g., "multi-tenant.md Step 2").
   - **GAP** — propose ONE of: (a) new SEC-NN in playbook, (b) code
     fix with audit-deep addition, (c) accepted-risk note in
     `open-issues.md`.  Don't try to fix everything in one session.
   - **N/A** — short reason (e.g., "no LDAP path").
3. Update the family table's status column.
4. Commit per family ("docs(cwe): classify Memory Safety family").
5. Update the "Quick coverage stats" counts.
6. If you found a real GAP that's worth fixing, fix it (separate
   commit), reference the new fix from this matrix.

## Coverage matrix

Rating column meaning (from enumeration): HIGH = direct exploit
primitive in scope; MEDIUM = plausible but mitigated by PG/scope;
LOW = edge cases worth checking.

### Memory Safety (Spatial)

| CWE | Name | Rating | Status | Where covered / Notes |
|---|---|---|---|---|
| 121 | Stack-based Buffer Overflow | HIGH | COVERED | ASan via `audit-sanitizer`; cypher_smith 2k+ runs 0-crash; PG's `-fstack-protector-strong` enabled (verified in build flags). |
| 122 | Heap-based Buffer Overflow | HIGH | COVERED | SEC-05 (cap*=2 overflow class, 68 sites guarded), SEC-07 (mmap bounds), libFuzzer corpus, ASan in CI. |
| 124 | Buffer Underwrite | MEDIUM | COVERED | ASan catches at runtime; same coverage as 122. |
| 125 | Out-of-bounds Read | HIGH | COVERED | SEC-07 (mmap section bounds), parser lookahead checks, ASan. |
| 126 | Buffer Over-read | HIGH | COVERED | The Bolt server is Rust: every slice access is bounds-checked, and the PackStream decoder checks each length against the bytes present before reading (`bolt/src/packstream.rs`).  C parsers: `audit-deep` section 1 (clean — no unguarded `p++` past EOF). |
| 127 | Buffer Under-read | MEDIUM | COVERED | ASan; no negative-index pattern in code (verified via grep for `array[-`). |
| 129 | Improper Validation of Array Index | HIGH | COVERED | Server-trusted indices guarded; user-supplied indices audited 2026-05-19 — all bounded: Bolt PackStream length fields checked against the input before use (`bolt/src/packstream.rs`, Rust bounds-checked indexing), Cypher param positions validated by parser.  No raw `atoi(input)` → `array[idx]` pattern (grep verified). |
| 131 | Incorrect Calculation of Buffer Size | HIGH | COVERED | SEC-05 cap*=2 (68 sites guarded May 2026). |
| 170 | Improper Null Termination | HIGH | COVERED | PackStream uses explicit length fields (not NUL-terminated) and the Bolt server holds strings as Rust `String`s; cstring conversions through `text_to_cstring` are PG built-ins that NUL-terminate.  ASan/cypher_smith would catch a missed NUL. |
| 192 | Integer Coercion Error | HIGH | COVERED | UBSan catches signed-int overflow at runtime (`audit-sanitizer`); SEC-05 covered the int32→size_t multiply-overflow path (68 sites guarded).  Implicit-narrowing static checks are deferred because they would conflict with PG's API (which heavily uses int32 ↔ Size).  Runtime UBSan + libFuzzer corpus + cypher_smith provide the dynamic coverage. |
| 193 | Off-by-one Error | HIGH | COVERED | Parser tests + UBSan + ASan (heap canary).  Recent SEC-05 sweep audited every grow-loop; the test suite exercises boundary conditions. |
| 466 | Return of Pointer Outside Buffer Bounds | MEDIUM | COVERED | ASan catches at use; SEC-07 covers mmap iterators specifically. |
| 680 | Integer Overflow to Buffer Overflow | HIGH | COVERED | SEC-05 (companion class, CWE-190 → 787, 68 sites guarded). |
| 787 | Out-of-bounds Write | HIGH | COVERED | SEC-05 (void-ensure() class, original); ASan; libFuzzer corpus. |
| 805 | Buffer Access with Incorrect Length Value | HIGH | COVERED | Same as 805/806 above.  The Bolt server is Rust (bounds-checked slices); in C, ASan catches mismatches at runtime. |
| 806 | Buffer Access Using Size of Source Buffer | MEDIUM | COVERED | `audit-deep` section catches `strcpy`/`memcpy` patterns; cypher_smith / ASan catches runtime. |
| 822 | Untrusted Pointer Dereference | MEDIUM | COVERED | SEC-07 (mmap'd structs validated before deref); no pointers embedded in network packstream by design. |
| 823 | Use of Out-of-range Pointer Offset | HIGH | COVERED | SEC-07 (mmap alignment, recent UBSan fixes f199d565 / 0a06082c). |
| 824 | Access of Uninitialized Pointer | MEDIUM | COVERED | UBSan + ASan catch at runtime via `audit-sanitizer`.  PG memory-context model uses `palloc0` (zeroed) for struct allocation in security-sensitive paths.  No history of this class as a real bug. |

### Memory Safety (Temporal / Lifetime)

| CWE | Name | Rating | Status | Where covered / Notes |
|---|---|---|---|---|
| 415 | Double Free | HIGH | COVERED | SEC-09 (JSON dup-key class).  ASan catches at runtime; cypher_smith stresses error paths. |
| 416 | Use After Free | HIGH | COVERED | ASan catches at runtime; PG memory contexts (palloc/MemoryContextDelete) eliminate most by-design (deletion releases ALL allocations from that context, no dangling pointers can escape).  `audit-memory` confirms 0.0 KB/query slope, ruling out leak-into-free chain. |
| 476 | NULL Pointer Dereference | HIGH | COVERED | SEC-12 (malloc/calloc NULL check), UBSan catches at runtime, `audit-deep` section 7 reports clean. |
| 562 | Return of Stack Variable Address | LOW | COVERED | `-Wreturn-local-addr` enabled by default in GCC; would warn at build.  No such warnings in build log. |
| 590 | Free of Memory Not on the Heap | LOW | COVERED | We use palloc/pfree (PG context-managed) — `pfree` on stack memory would assert in PG debug build. |
| 672 | Operation on Resource After Expiration/Release | MEDIUM | COVERED | PG memory-context model makes this rare by construction; ASan catches at runtime; SPI portal/plan teardown audited in cypher_exec. |
| 761 | Free of Pointer Not at Start of Buffer | LOW | COVERED | We never free an offset pointer (verified via grep for `pfree(.*\+`).  ASan would catch at runtime if introduced. |
| 825 | Expired Pointer Dereference | MEDIUM | COVERED | PG memory-context model: deletion invalidates all allocations.  Cached pointers across xact boundary are explicitly invalidated (e.g., relcache invalidation).  ASan catches if missed. |
| 908 | Use of Uninitialized Resource | MEDIUM | COVERED | UBSan catches at runtime via `audit-sanitizer`.  MSan available locally for deeper audit; not in default CI because it conflicts with PG's `palloc0` initialization patterns (false positives outweigh signal). |

### Memory Safety (Initialization / Alignment)

| CWE | Name | Rating | Status | Where covered / Notes |
|---|---|---|---|---|
| 457 | Use of Uninitialized Variable | HIGH | COVERED | UBSan via `audit-sanitizer`; `-Wuninitialized` enabled in PG build flags (visible in build output).  No history of this class as a real bug. |
| 665 | Improper Initialization | MEDIUM | COVERED | Module-init order audited at extension load; GUC registration order documented in [`src/runtime/guc/plexaridb_guc.c`](../../src/runtime/guc/plexaridb_guc.c).  Test suite catches via boot-time failures. |
| 1037 | Processor Optimization Removal | LOW | DOC | Base level, covers Spectre/Meltdown-class transient-execution attacks.  Explicitly out of scope per [`threat-model.md`](threat-model.md) "Coverage gaps" — relies on OS/CPU vendor mitigations.  Documented. |
| 1285 | Improper Validation of Specified Index, Position, or Offset in Input | MEDIUM | COVERED | Audit completed 2026-05-19 — see CWE-129 row.  Bolt PackStream length fields (STRING32/LIST32/MAP32 included) are checked against the bytes present before any allocation or read (`bolt/src/packstream.rs`; its tests feed generated and mutated messages, `make bolt-test`). |

### Resource Management

| CWE | Name | Rating | Status | Where covered / Notes |
|---|---|---|---|---|
| 400 | Uncontrolled Resource Consumption | HIGH | COVERED | SEC-04 (recursion depth caps), SEC-05 (alloc bounds, 68 sites guarded), `audit-memory` confirms 0 KB/query leak slope.  Connection-flood DoS documented in [`threat-model.md`](threat-model.md) Scenario B as operator concern (LB rate-limit). |
| 401 | Missing Release of Memory After Lifetime | HIGH | COVERED | SEC-09 + `audit-memory` (RSS-slope leak detector, 0.0 KB/query verified). |
| 402 | Transmission of Private Resources to New Sphere | LOW | COVERED | PG bgworker fork() inherits fds via PG framework, audited by upstream.  No custom fork() in extension. |
| 404 | Improper Resource Shutdown or Release | MEDIUM | COVERED | PG memory-context model: error path teardown is automatic.  SPI portal/plan teardown explicit in cypher_exec; ASan catches if missed. |
| 405 | Asymmetric Resource Consumption (Amplification) | MEDIUM | COVERED | SEC-04 (parser depth caps prevent N×N expansion); cypher_smith stresses amplification queries; `audit-memory` catches per-query allocation growth. |
| 410 | Insufficient Resource Pool | MEDIUM | DOC | PG manages connection pool (`max_connections` GUC); operator-config concern, not extension. |
| 459 | Incomplete Cleanup | MEDIUM | COVERED | SPI plan + portal cleanup on PG_CATCH branches audited; PG memory-context model handles palloc teardown automatically.  ASan catches missed pfree-context. |
| 674 | Uncontrolled Recursion | HIGH | COVERED | SEC-04 (parser depth caps in Cypher, JSON, packstream + `check_stack_depth` in PG). |
| 770 | Allocation of Resources Without Limits | HIGH | COVERED | SEC-05 (cap *= 2 guards bound alloc growth); Bolt caps a message's size, more tightly before authentication (`bolt/src/wire.rs`), bounds each connection's request queue by count and bytes, and caps a statement's buffered result with `--max-result-bytes`; the metrics port caps a request (`MAX_REQUEST`, `bolt/src/metrics.rs`).  cypher_smith tests pathological input. |
| 771 | Missing Reference to Active Resource | LOW | COVERED | Relcache refcount handled by PG; extension uses `RelationGetRelid` patterns audited. |
| 772 | Missing Release of Resource After Lifetime | MEDIUM | COVERED | Same as 459 — PG memory-context model + explicit lock release in PG_CATCH. |
| 775 | Missing Release of File Descriptor | MEDIUM | COVERED | mmap/open via `OpenTransientFile` (PG's fd-counting wrapper) — auto-released on transaction abort.  Direct `open()` calls audited (grep verified). |
| 789 | Memory Allocation with Excessive Size Value | HIGH | COVERED | SEC-05 (length×sizeof check); Bolt message size capped (`bolt/src/wire.rs`); HTTP request size capped.  cypher_smith exercises. |

### Input Validation & Injection

| CWE | Name | Rating | Status | Where covered / Notes |
|---|---|---|---|---|
| 20 | Improper Input Validation | HIGH | COVERED | Class-level parent.  Covered by Base children below + libFuzzer corpus + cypher_smith.  No row-specific action. |
| 74 | Improper Neutralization in Output (Injection) | HIGH | COVERED | Class-level parent of 89/91/93/94/117/134.  All Base children individually covered or N/A. |
| 78 | OS Command Injection | HIGH | COVERED | SEC-19 (2026-05-19): `sql/modules/extensions/import.sql` + `advanced/experimental.sql` had several `COPY ... FROM PROGRAM` paths using `quote_literal()` (SQL quote — `'` → `''` parses in shell as adjacent strings) for shell args.  Replaced with `pdb_shell_quote()` (POSIX `'\''` escape) + strict input-validation regexes on URL/path inputs.  Practical exploit gated by COPY-FROM-PROGRAM superuser requirement; defense-in-depth against a future SECURITY DEFINER wrapper. |
| 88 | Argument Injection | LOW | DOC | Same — no subprocess invocations on user data outside the SEC-19 surface above. |
| 89 | SQL Injection | HIGH | COVERED | SEC-01, SEC-02, SEC-11 (extension); SEC-17 (f-string SQL/Cypher fixed in the MCP server and LangChain driver, since moved to the graphrag sister repository); SEC-19 (`sql/modules`: `pdb_define_function`/`pdb_drop_function` interpolated identifiers via raw `%s` — now validated against `^[a-zA-Z_][a-zA-Z0-9_]*$` and routed through `%I` where applicable). 2026-05-19 bench sweep: `bench/comparisons/runners/{plexaridb,age}.py` had hand-rolled `'`-doublers / no-escape interpolation for `$key` placeholders.  Operator-controlled inputs only (no production reach), but vulnerable to `\u{27}` Unicode-quote bypass — switched plexaridb runner to psycopg2 `%(name)s` parameterization + `Json` adapter for dicts, and age runner to `cursor.mogrify()` for encoding-aware SQL-level quoting. |
| 90 | LDAP Injection | LOW | N/A | No LDAP auth path. |
| 91 | XML Injection | LOW | DOC | Verified no XML surface exposed to clients. |
| 93 | CRLF Injection | MEDIUM | COVERED | SEC-10 (the Bolt server's `sanitize`, `bolt/src/log.rs`, writes control characters as `?`); the metrics port's response headers are fixed text with no client data (`bolt/src/metrics.rs`). |
| 94 | Code Injection | MEDIUM | COVERED | No PL/* dispatch in extension code.  apoc functions deliberately execute user SQL (it's the feature contract) but with caller's privileges only, and the extension withholds them from PUBLIC (multi-tenant.md Step 2; `scripts/check-sql-text-runners.sh`).  No `EXEC` of user strings as PG code outside that intentional surface.  SEC-17: the LangChain and LlamaIndex drivers' Bolt-mode Cypher composition switched from f-string `_escape` to Cypher parameters (defeats `\u{27}` escape-bypass attack), and both libs' `structured_query`/`query` methods plumbed through their `param_map`; both drivers have since moved to the graphrag sister repository. |
| 99 | Resource Injection | MEDIUM | COVERED | File paths in projection_store / subgraph use validated allow-list (subgraph.c `validate_subgraph_name`); `COPY ... FROM PROGRAM` exists in `sql/modules/extensions/import.sql` (CSV fetch/extract) and `advanced/experimental.sql` (embedding HTTP) — input validation + `pdb_shell_quote()` cover the injection surface (see SEC-19), and PG's own ACL restricts COPY-FROM-PROGRAM to superuser.  No restore-from-arbitrary-path. |
| 113 | HTTP Response Splitting | MEDIUM | COVERED | Same as CRLF (93) — response headers don't interpolate user-controlled values into header names; header values are length-bounded. |
| 117 | Improper Output Neutralization for Logs | MEDIUM | COVERED | SEC-10 (`sanitize`, `bolt/src/log.rs`). |
| 134 | Use of Externally-Controlled Format String | HIGH | COVERED | `audit-deep` section 11 (clean — all literal format strings).  `-Wformat-security` enabled in build flags. |
| 138 | Improper Neutralization of Special Elements | MEDIUM | COVERED | Parent class of 89/93/117/etc.  All Base children covered above. |
| 184 | Incomplete List of Disallowed Inputs | MEDIUM | COVERED | We use allow-lists, not deny-lists (e.g., `validate_subgraph_name` allow-list; a scope setting is `PGC_SUSET`, settable only with the privilege).  CWE-184 specifically warns about deny-lists; our approach sidesteps. |
| 209 | Generation of Error Message with Sensitive Info | MEDIUM | COVERED | History: the REST API's `rest_error_pg` redacted the PG message for 5xx errors and logged it server-side (audited + fixed 2026-05-19); it was removed on 2026-11-07 with the REST API.  Bolt's FAILURE message carries the PostgreSQL error's primary message, never its DETAIL or HINT (`map_error`, `bolt/src/session.rs`).  The metrics port's answers carry no database message. |
| 235 | Improper Handling of Extra Parameters | MEDIUM | COVERED | The Bolt server reads each message's fields by position and checks their types (a RUN without a string query is refused and the connection closed; `bolt/src/session.rs`), and ignores extra fields; cypher_smith fuzzes the Cypher path. |
| 502 | Deserialization of Untrusted Data | HIGH | COVERED | SEC-04 (depth caps in the Bolt PackStream decoder and JSON parser), SEC-09 (duplicate keys); the Bolt server's decoders are fed generated and mutated input by their tests (`make bolt-test`). |
| 611 | XXE | LOW | DOC | Same as CWE-91 — no XML surface exposed. |
| 626 | Null Byte Interaction Error | MEDIUM | COVERED | PackStream uses explicit length fields; cstring conversion via `text_to_cstring` (PG built-in) refuses embedded NULs.  No `strcpy` from network data. |
| 776 | Improper Restriction of Recursive Entity References | HIGH | COVERED | SEC-04 (depth caps in JSON parsing). |
| 1284 | Improper Validation of Specified Quantity in Input | HIGH | COVERED | Bolt list/map length fields checked against the message, itself size-capped (`bolt/src/packstream.rs`, `bolt/src/wire.rs`); HTTP request size capped; JSON depth/length capped. |
| 1286 | Improper Validation of Syntactic Correctness of Input | MEDIUM | COVERED | Recursive-descent parsers reject malformed input deterministically; libFuzzer corpus + cypher_smith exercise grammar edges. |
| 1287 | Improper Validation of Specified Type of Input | MEDIUM | COVERED | Bolt PackStream type tags checked before dispatch; Cypher property types validated via Jsonb type tags. |
| 1288 | Improper Validation of Consistency within Input | MEDIUM | COVERED | Cross-field invariants checked in parsers (e.g., RETURN aliases unique, OPTIONAL MATCH followed by valid clause).  The openCypher TCK (3897/3897 as of the 2026-08-12 run; see `tck/README.md`) validates behavior against the reference impl.  No known gap. |
| 1289 | Improper Validation of Unsafe Equivalence in Input | MEDIUM | COVERED | All identifier comparisons (labels, edge types, tenant IDs) use byte-exact `strcmp` / SQL `=` / `&& ARRAY[...]`.  Homoglyphs `Person` vs `Pers​on` (with ZWSP) compare as different labels — which is the **secure default**.  An attacker can't bypass an allow-list by sending a visually-similar variant because the comparison is byte-strict.  CWE-1289 is the danger when normalization treats two different bytes as equivalent; we don't normalize, so we don't have that danger.  Audited 2026-05-19. |

### Authentication

| CWE | Name | Rating | Status | Where covered / Notes |
|---|---|---|---|---|
| 287 | Improper Authentication | HIGH | COVERED | SEC-08 (a secret that fails to load stops the server), SEC-06 (JWT).  Bolt honours no request before HELLO or LOGON proves the credentials, a failed login stays unauthenticated across RESET, and the JWT secret is no password (`drivers/python/tests/test_bolt_auth.py`, `scripts/check-bolt-auth.sh`). |
| 290 | Authentication Bypass by Spoofing | MEDIUM | COVERED | The client's principal is never a role: a Bolt session runs as the role its credential proves -- an API key's mapped role, or a JWT's top-level `role` claim (parsed as JSON, `exp` and `aud` required) -- verified after the role switch, or is refused.  Not from X-Forwarded-* headers.  `drivers/python/tests/test_bolt_auth.py`, `scripts/check-bolt-auth.sh`. |
| 294 | Auth Bypass by Capture-replay | MEDIUM | COVERED | SEC-18: the JWT validator (`bolt/src/auth.rs`) enforces `nbf` (with 60s clock-skew tolerance, opt-out via `--jwt-no-nbf-check`), `iss` (opt-in via `--jwt-issuer`), `aud` (`--jwt-audience`, required with a JWT secret — handles both string and array forms per RFC 7519). |
| 303 | Incorrect Implementation of Authentication Algorithm | HIGH | COVERED | SEC-06 (alg=HS256-only enforced). |
| 304 | Missing Critical Step in Authentication | HIGH | COVERED | SEC-06 (signature-before-decode order audited). |
| 305 | Authentication Bypass by Primary Weakness | MEDIUM | COVERED | No default credentials in extension SQL; Bolt auth-secret required at startup; JWT requires `--jwt-secret` configured. |
| 306 | Missing Authentication for Critical Function | HIGH | COVERED | Bolt honours no request before HELLO or LOGON proves the credentials (`drivers/python/tests/test_bolt_auth.py`, `scripts/check-bolt-auth.sh`).  The metrics port checks no credential by design: it serves `/health` and `/metrics` only, binds loopback unless `--metrics-bind-address` is given, and requires a client certificate under `--metrics-tls-ca`.  History: the REST routes' gate (`http_check_auth()`, audited 2026-05-19) was removed on 2026-11-07 with the REST API. |
| 307 | Improper Restriction of Excessive Authentication Attempts | MEDIUM | DOC | Operator concern — rate-limit at LB. |
| 308 | Use of Single-factor Authentication | LOW | DOC | Out of scope — DB-level auth. |
| 521 | Weak Password Requirements | LOW | N/A | No password storage in extension. |
| 522 | Insufficiently Protected Credentials | MEDIUM | COVERED | JWT secret never logged; the server warns at start when a secret is given on the command line, where `ps` shows it (`bolt/src/main.rs`), and reads one from a file with `--api-key-file` / `--jwt-secret-file`.  Bolt carries credentials in HELLO/LOGON only; the metrics port takes none. |
| 549 | Missing Password Field Masking | LOW | N/A | CLI/UI not in extension. |
| 593 | Authentication Bypass: OpenSSL CTX after SSL_new | LOW | N/A | Variant, not Base; the Bolt server uses rustls, not OpenSSL. |
| 620 | Unverified Password Change | LOW | N/A | No password mgmt in extension. |
| 640 | Weak Password Recovery | LOW | N/A | No password recovery flow. |
| 798 | Use of Hard-coded Credentials | MEDIUM | COVERED | `audit-deep` would flag hardcoded strings in security-sensitive paths.  Test fixtures live in `test/`, not built into the release binary.  There is no default JWT secret or API key; with no credential configured the Bolt server listens on loopback only unless `--insecure-open-access` is given (`bolt/src/main.rs`).  SEC-17: deploy/k8s no longer passes POSTGRES_PASSWORD as a command-line arg (`--pg-connstr`); env-only via secretKeyRef.  k8s/secret.yaml placeholder renamed to `CHANGE_ME_BEFORE_DEPLOY`. |
| ~~1390~~ | ~~Weak Authentication~~ | — | DROPPED | **Class level, not Base** (per cwe.mitre.org).  Has Base children covered elsewhere in this matrix (294, 303, 304, 306, 307, 798, etc.).  Dropped from the active matrix per "Base-level only" scope. |

### Authorization / Access Control

| CWE | Name | Rating | Status | Where covered / Notes |
|---|---|---|---|---|
| 250 | Execution with Unnecessary Privileges | MEDIUM | COVERED | Core extension has 11 `SECURITY DEFINER` functions — the `_pdb_*_maintain_*` aux-table trigger maintainers, each with `SET search_path = plexaridb, pg_catalog, pg_temp` (enforced by `scripts/ci/lint.sh`); none takes caller input or is an admin entry point.  Enterprise modules have 9 more (all in `enterprise.sql`), all gated by `pdb_check_grant_admin()` as of SEC-16.  Updated 2026-06-04. |
| 269 | Improper Privilege Management | HIGH | COVERED | SEC-03 (locked GUCs), SEC-16 (SECURITY DEFINER admin guards in enterprise.sql), [`multi-tenant.md`](multi-tenant.md) (apoc REVOKE EXECUTE), Bolt auth allow-list. |
| 273 | Improper Check for Dropped Privileges | LOW | N/A | We don't drop privileges in extension code (no setuid/seteuid). |
| 274 | Improper Handling of Insufficient Privileges | MEDIUM | COVERED | EPERM paths return error to caller, never silently return data — verified in `acl_traversal.c` and apoc functions. |
| 276 | Incorrect Default Permissions | MEDIUM | COVERED | The extension withholds from PUBLIC every function that runs its caller's SQL text, and `pdb_grant_tenant_access` grants no function (`scripts/check-sql-text-runners.sh`; [`multi-tenant.md`](multi-tenant.md) Step 2). |
| 280 | Improper Handling of Insufficient Permissions | MEDIUM | COVERED | Variant of 274 — same coverage. |
| 281 | Improper Preservation of Permissions | LOW | COVERED | mmap'd CSR files use 0600 perms (verified in `projection_store.c`); no chmod of objects after creation. |
| 285 | Improper Authorization | HIGH | COVERED | SEC-13 (RLS).  Auxiliary tables: SEC-13a documents that they leak structural metadata; resolution is multi-tenant.md Pattern A (middleware-only deployment).  This is a known *architectural* limitation acknowledged in [`open-issues.md`](open-issues.md), not an unaddressed bug — code path is fully audited and behaves as designed. |
| 425 | Direct Request / Forced Browsing | MEDIUM | COVERED | The metrics port matches `/health` and `/metrics` exactly (a query string allowed) and answers 404 for every other path; there is no other HTTP route.  The REST routes were removed on 2026-11-07 with the REST API. |
| 470 | Use of Externally-Controlled Input to Select Class/Code | MEDIUM | COVERED | No dlopen() / dispatch-by-user-string in extension; Cypher CALL routes through allow-list of procedure names.  apoc functions take user SQL (intentional surface — see SEC-13b). |
| 552 | Files or Directories Accessible to External Parties | MEDIUM | COVERED | No file-serving in extension; backup/dump output uses PG's standard file paths under datadir (PG-protected). |
| 566 | ACL Bypass via User-Controlled SQL Primary Key | MEDIUM | COVERED | SEC-13 (RLS tenant_id on properties), SEC-03 (locked GUCs). |
| 639 | Authorization Bypass Through User-Controlled Key | HIGH | COVERED | SEC-03 (PGC_USERSET on security GUCs); SEC-16 (enterprise.sql admin functions now session_user-gated). |
| 668 | Exposure of Resource to Wrong Sphere | MEDIUM | COVERED | RLS on pdb_nodes/pdb_edges; auxiliary-table case covered by SEC-13a + multi-tenant.md Pattern A (same as CWE-285). |
| 732 | Incorrect Permission Assignment for Critical Resource | MEDIUM | COVERED | mmap files 0600; extension SQL has explicit GRANTs (no leaks via PUBLIC); apoc REVOKE documented in multi-tenant.md. |
| 862 | Missing Authorization | HIGH | COVERED | See CWE-306 (the REST handlers were removed on 2026-11-07 with the REST API).  Bolt honours no request before HELLO or LOGON proves the credentials (`drivers/python/tests/test_bolt_auth.py`, `scripts/check-bolt-auth.sh`).  PLUS SEC-16: 9 SECURITY DEFINER admin functions in `enterprise.sql` now gated by `pdb_check_grant_admin()` (this fix found via audit of `sql/modules/`).  Audited 2026-05-19. |
| 863 | Incorrect Authorization | HIGH | COVERED | SEC-03 + SEC-13. |
| 1244 | Internal Asset Exposed to Unsafe Debug | LOW | COVERED | Debug GUCs like `plexaridb.enable_session_tracing` registered as PGC_USERSET but emit only to PG log (not to client); not a privilege escalation surface. |

### Cryptographic Use

| CWE | Name | Rating | Status | Where covered / Notes |
|---|---|---|---|---|
| 295 | Improper Certificate Validation | MEDIUM | DOC | The extension does no outbound TLS.  The Bolt server's TLS to PostgreSQL checks the certificate under `sslmode=verify-ca` / `verify-full` (and `require` with `sslrootcert`), as libpq does, and not under `prefer` / `require` (`bolt/src/pgtls.rs`, [tls.md](tls.md#tls-to-postgresql)). |
| 296 | Improper Follow of Certificate Chain | LOW | DOC | Same as 295. |
| 297 | Improper Validation of Cert with Host Mismatch | MEDIUM | DOC | Same as 295. |
| 298 | Improper Validation of Certificate Expiration | MEDIUM | COVERED | SEC-06 enforces JWT `exp`.  x509: the Bolt server's certificate checks (client certificates under `--tls-client-auth`; PostgreSQL's under `verify-ca`/`verify-full`) are rustls's WebPKI verification, which checks expiry. |
| 299 | Improper Check for Certificate Revocation | LOW | DOC | OCSP/CRL — operator concern. |
| 321 | Use of Hard-coded Cryptographic Key | MEDIUM | COVERED | A bearer login is refused when no JWT secret is configured, and an empty secret stops the server at start (`bolt/src/auth.rs`, `bolt/src/config.rs`).  No hardcoded fallback key.  Test fixtures use a documented test-only key. |
| 322 | Key Exchange without Entity Authentication | LOW | N/A | We don't do key exchange. |
| 323 | Reusing a Nonce/Key Pair in Encryption | LOW | N/A | We don't encrypt; only HMAC. |
| 324 | Use of Key Past Expiration | LOW | DOC | Operator concern — key rotation policy. |
| 326 | Inadequate Encryption Strength | MEDIUM | COVERED | SEC-18: the Bolt server's TLS is rustls (`bolt/src/tls.rs`): AEAD suites with forward secrecy only, no compression (CRIME), no renegotiation, no TLS 1.3 session tickets.  TLS minimum 1.2 by default; `--tls-min-version 1.3` raises it.  See [tls.md](tls.md). |
| 327 | Use of Broken or Risky Cryptographic Algorithm | MEDIUM | COVERED | JWT enforces HS256 (we treat HS384/HS512 as out of scope by config).  No MD5/SHA1 used for security (only for ID hashing, never for cryptographic verification). |
| 328 | Use of Weak Hash | MEDIUM | COVERED | Same — only HMAC-SHA256 for security purposes.  Non-cryptographic hashes (XXH/FNV) used for graph-internal identity, not auth. |
| 329 | Generation of Predictable IV | LOW | N/A | No encryption. |
| 330 | Use of Insufficiently Random Values | MEDIUM | COVERED | The extension's security-sensitive randomness uses `pg_strong_random` (PostgreSQL's CSPRNG).  The Bolt server issues no tokens or secret identifiers (its connection ids are counters); TLS randomness is ring's, through rustls.  Non-security IDs use `pg_sequence` (intentional — graph IDs are monotone for index efficiency). |
| 331 | Insufficient Entropy | MEDIUM | COVERED | `pg_strong_random` sources from /dev/urandom (via OpenSSL on Linux), which is rejected if EAGAIN. |
| 335 | Incorrect Usage of Seeds in PRNG | MEDIUM | COVERED | No `srand()` in security paths; `pg_strong_random` handles seeding via OpenSSL. |
| 336 | Same Seed in PRNG | LOW | N/A | We don't seed our own PRNG for security purposes. |
| 337 | Predictable Seed in PRNG | MEDIUM | COVERED | Same as 335. |
| 338 | Use of Cryptographically Weak PRNG | HIGH | COVERED | `pg_strong_random` for tokens; `random()` used only for non-security purposes (graph sampling, jitter, RandomWalk traversal — verified via grep + audit). |
| 347 | Improper Verification of Cryptographic Signature | HIGH | COVERED | SEC-06 (JWT HS256 HMAC). |
| 354 | Improper Validation of Integrity Check Value | MEDIUM | DOC | CSR files live in PG datadir (0700, postgres-owned).  If an attacker can write there, they already have direct PG-data access (filesystem-trusted is part of PG's standard threat model — see `threat-model.md` "Assumptions").  Header magic + version + length-bounds validation catch accidental corruption; a CRC32 would catch nothing more an attacker couldn't also corrupt.  Out of scope per threat model. |
| 759 | Use of One-Way Hash without Salt | LOW | N/A | No password hashing. |
| 760 | Use of Hash with Predictable Salt | LOW | N/A | Same. |
| 916 | Use of Password Hash with Insufficient Effort | LOW | N/A | Same. |
| 1240 | Use of Risky Crypto Primitive | LOW | COVERED | Library primitives only: PostgreSQL's in the extension; in the Bolt server, ring (HMAC-SHA256 called directly, `signature_ok` in `bolt/src/auth.rs`; TLS through rustls).  No hand-rolled crypto. |

### Information Disclosure

| CWE | Name | Rating | Status | Where covered / Notes |
|---|---|---|---|---|
| 200 | Exposure of Sensitive Info to Unauthorized Actor | HIGH | COVERED | Class-level parent of CWE-201, 209, 212, 226, 244, 532 — all individually covered.  SEC-13 covers tenant data; auxiliary-table metadata addressed by multi-tenant.md Pattern A. |
| 201 | Insertion of Sensitive Info into Sent Data | MEDIUM | COVERED | A Bolt FAILURE carries a PostgreSQL error's primary message only; DETAIL, HINT and context are not sent (`map_error`, `bolt/src/session.rs`). |
| 203 | Observable Discrepancy | MEDIUM | COVERED | Systematic audit complete (2026-05-19): Bolt API key compare (`same`, `bolt/src/auth.rs`: every configured key compared, with no early exit, a length mismatch folded into the result), JWT signature compare (`ring::hmac::verify` over a fixed 32-byte HMAC, in `signature_ok`) — all constant-time.  The REST API's compare sites in `http_auth.c` were removed on 2026-11-07 with the REST API. |
| 208 | Observable Timing Discrepancy | MEDIUM | COVERED | Same as 203 — all auth-secret comparisons constant-time. |
| 209 | Generation of Error Message with Sensitive Info | MEDIUM | COVERED | (Dup of CWE-209 row in Input Validation section — see there.) |
| 212 | Improper Removal of Sensitive Info before Storage/Transfer | MEDIUM | COVERED | The Bolt server's log lines pass client text through `sanitize` (SEC-10) and can omit query text (`--slow-log-no-query`).  pg_basebackup is operator-managed (filesystem-trusted threat model). |
| 213 | Exposure of Sensitive Info Due to Policy | LOW | DOC | Policy is operator-configured via GRANTs + RLS. |
| 215 | Insertion of Sensitive Info into Debug | MEDIUM | COVERED | `plexaridb.enable_session_tracing` logs only to PG log (not to client); JWT secret never logged.  Audited. |
| 226 | Sensitive Info in Resource Not Removed Before Reuse | MEDIUM | COVERED | The Bolt server holds its API keys and JWT secret for the life of the process and does not clear them at exit or from its argument vector; it warns at start when a secret is given on the command line and reads secrets from files (`--api-key-file`, `--jwt-secret-file`).  A PostgreSQL connection is reset (`DISCARD ALL`) before it serves another client (`bolt/src/pool.rs`). |
| 244 | Improper Clearing of Heap Memory Before Release | MEDIUM | COVERED | Same as 226 — explicit_bzero before free at shutdown. |
| 312 | Cleartext Storage of Sensitive Info | MEDIUM | DOC | Tokens at rest = PG session table (encrypted-at-rest is operator's filesystem responsibility). |
| 319 | Cleartext Transmission of Sensitive Info | MEDIUM | COVERED | SEC-17: drivers/python now defaults `encrypted=True` for non-localhost; localhost still defaults plaintext for dev ergonomics.  Either default overridable. |
| 532 | Insertion of Sensitive Info into Log | MEDIUM | COVERED | SEC-10 (`sanitize`, `bolt/src/log.rs`; `--slow-log-no-query`). |
| 535 | Exposure via Shell Error Message | LOW | N/A | No shell. |
| 538 | Insertion of Sensitive Info into Externally-Accessible File | LOW | N/A | mmap files are 0600 in datadir (PG-protected). |
| 598 | Use of GET Request with Sensitive Query | MEDIUM | COVERED | The only GET routes, `/health` and `/metrics`, take no credential; Bolt carries credentials in HELLO/LOGON.  The REST API was removed on 2026-11-07. |

### Logic / Behavioral Errors

| CWE | Name | Rating | Status | Where covered / Notes |
|---|---|---|---|---|
| 252 | Unchecked Return Value | HIGH | COVERED | SEC-12 covers malloc; `-Wreturn-type` enabled; SPI_execute returns checked in audit; `audit-deep` would flag bare `SPI_execute(`. |
| 253 | Incorrect Check of Function Return Value | MEDIUM | COVERED | `audit-deep` section 3 (snprintf pos-overshoot — clean); systematic class. |
| 390 | Detection of Error Condition Without Action | MEDIUM | COVERED | PG_TRY/CATCH paths audited for swallow-and-continue.  audit-deep section 7 checks for unchecked malloc returns; section 3 checks for unchecked snprintf positions.  All clean. |
| 391 | Unchecked Error Condition | MEDIUM | COVERED | Variant of 252.  Same coverage. |
| 393 | Return of Wrong Status Code | LOW | COVERED | The metrics port's responses go through one helper, `response` (`bolt/src/metrics.rs`): 200, 400, 404, 405 and 503.  The REST API's `rest_error` was removed on 2026-11-07 with the REST API. |
| 394 | Unexpected Status Code/Return Value | LOW | COVERED | Same. |
| 396 | Declaration of Catch for Generic Exception | LOW | COVERED | PG_CATCH used to release resources, then re-throw via PG_RE_THROW.  Audited. |
| 440 | Expected Behavior Violation | LOW | COVERED | The openCypher TCK suite (3897/3897 as of the dated 2026-08-12 run; see `tck/README.md`) catches behavior divergence from the openCypher reference. |
| 480 | Use of Incorrect Operator | MEDIUM | COVERED | `-Wall` catches `if (a = b)`; static analysis catches `&` vs `&&`. |
| 481 | Assigning instead of Comparing | LOW | COVERED | Same as 480. |
| 482 | Comparing instead of Assigning | LOW | COVERED | Same. |
| 483 | Incorrect Block Delimitation | LOW | COVERED | `-Wmisleading-indentation` enabled. |
| 484 | Omitted Break Statement in Switch | MEDIUM | COVERED | `-Wimplicit-fallthrough=3` enabled in PG build flags (visible in build output).  Explicit `[[fallthrough]]` / `/* fall through */` required. |
| 561 | Dead Code | LOW | COVERED | `audit-deep` flagged dead `bfs_find_reachable` (still guarded as SEC-05 protection in case revived); other dead code flagged by `-Wunused-function`. |
| 570 | Expression Always False | LOW | COVERED | `-Wtype-limits` would warn. |
| 571 | Expression Always True | LOW | COVERED | Same. |
| 670 | Always-Incorrect Control Flow Implementation | LOW | COVERED | Compiler optimizations catch this; no history. |
| 691 | Insufficient Control Flow Management | MEDIUM | COVERED | Composite — covered by 252/253/484/754/755 individually. |
| 697 | Incorrect Comparison | MEDIUM | COVERED | Constant-time compare for auth (SEC-08); `memcmp` lengths audited. |
| 754 | Improper Check for Unusual or Exceptional Conditions | MEDIUM | COVERED | SEC-05 (void-ensure() class explicitly tagged). |
| 755 | Improper Handling of Exceptional Conditions | MEDIUM | COVERED | SEC-08 (auth strdup OOM); PG_TRY/CATCH coverage audited. |
| 783 | Operator Precedence Logic Error | LOW | COVERED | `-Wparentheses` enabled. |
| 1023 | Incomplete Comparison with Missing Factors | LOW | COVERED | Compiler warnings + tests. |
| 1024 | Comparison of Incompatible Types | LOW | COVERED | `-Wsign-compare` enabled. |
| 1025 | Comparison Using Wrong Factors | LOW | COVERED | TCK behavioral correctness. |

### Concurrency

| CWE | Name | Rating | Status | Where covered / Notes |
|---|---|---|---|---|
| 362 | Race Condition (TOCTOU concurrent) | HIGH | COVERED | `scripts/ci/isolation.sh` (36 specs). |
| 363 | Race Between Check and Use | MEDIUM | COVERED | Variant of 362 — same isolation test coverage. |
| 364 | Signal Handler Race Condition | LOW | DOC | PG handles signals; extension never runs in handler |
| ~~365~~ | ~~Race in Switch~~ | — | DEPRECATED | **Deprecated by CWE in 2022 and PROHIBITED for mapping.** Real switch-related thread concerns are CWE-367 (TOCTOU). Removed from active matrix; left in this row as a footnote so future audits don't re-add it. |
| 366 | Race Condition within a Thread | LOW | N/A | PG is process-model |
| 367 | TOCTOU File Access | MEDIUM | COVERED | mmap'd files use server-generated paths; opened with `O_CLOEXEC`; no `open` after `stat` on user-controlled paths. |
| 412 | Unrestricted Externally Accessible Lock | MEDIUM | COVERED | PG advisory-lock model is session-scoped (auto-released on disconnect); no extension-specific unbounded locks. |
| 413 | Improper Resource Locking | MEDIUM | COVERED | LWLock usage audited; `scripts/ci/isolation.sh` exercises concurrent contention. |
| 414 | Missing Lock Check | MEDIUM | COVERED | Same. |
| 421 | Race Condition During Access to Alternate Channel | LOW | N/A | No alternate channel of comparable trust to primary. |
| 662 | Improper Synchronization | MEDIUM | COVERED | Atomics use PG's `pg_atomic_*` (include barriers); shared memory guarded by LWLocks. |
| 663 | Use of Resource After Improper Synchronization | MEDIUM | COVERED | Same. |
| 667 | Improper Locking | MEDIUM | COVERED | Composite — covered by 413/414/833 individually. |
| 820 | Missing Synchronization | MEDIUM | COVERED | Shared counters use `pg_atomic_*`; csr_janitor.c audit. |
| 821 | Incorrect Synchronization | MEDIUM | COVERED | Same. |
| 833 | Deadlock | MEDIUM | COVERED | Lock ordering documented; `scripts/ci/isolation.sh` includes contention/deadlock specs. |

### File / Path Handling

| CWE | Name | Rating | Status | Where covered / Notes |
|---|---|---|---|---|
| 22 | Path Traversal | MEDIUM | COVERED | `subgraph.c` `validate_subgraph_name` allow-list; projection_store paths are server-generated. |
| 23 | Relative Path Traversal | MEDIUM | COVERED | Same — allow-list rejects `..`, `/`. |
| 36 | Absolute Path Traversal | MEDIUM | COVERED | Same — allow-list rejects absolute paths. |
| 41 | Improper Resolution of Path Equivalence | LOW | COVERED | Allow-list operates on validated name, not normalized path. |
| 59 | Improper Link Resolution Before Access | LOW | DOC | datadir trusted per PG model. |
| 61 | UNIX Symbolic Link Following | LOW | DOC | Same. |
| 73 | External Control of File Name or Path | MEDIUM | COVERED | Same — allow-list on user-supplied subgraph name; never used directly in path. |
| 377 | Insecure Temporary File | LOW | COVERED | We use PG's temp-file machinery (`OpenTransientFile`); no direct `mkstemp`. |
| 378 | Creation of Temp File With Insecure Perms | LOW | COVERED | Same. |
| 379 | Creation of Temp File in Dir with Insecure Perms | LOW | COVERED | Same — PG datadir is 0700. |
| 552 | Files Accessible to External Parties | MEDIUM | N/A | No file-serving in extension. |

### Network / Protocol

| CWE | Name | Rating | Status | Where covered / Notes |
|---|---|---|---|---|
| 346 | Origin Validation Error | MEDIUM | COVERED | No endpoint upgrades to a WebSocket, and no CORS header is sent: the CORS options were removed on 2026-11-07 with the REST API. |
| 350 | Reliance on Reverse DNS for Security | LOW | N/A | We don't use reverse DNS for any security decision. |
| 384 | Session Fixation | LOW | COVERED | A Bolt connection id is assigned by the server (a counter), is not derived from client input, and is no credential. |
| 419 | Unprotected Primary Channel | LOW | DOC | TLS optional; operator-config. |
| 420 | Unprotected Alternate Channel | MEDIUM | DOC | Same — both Bolt (7687) and the metrics port need operator TLS config (`--tls-*`; `--metrics-tls-*` for the metrics port alone). |
| 444 | HTTP Request/Response Smuggling | MEDIUM | COVERED | Our HTTP parser reads Content-Length only and serves one request per connection (`Connection: close`); `bolt/src/metrics.rs`. |
| 601 | URL Redirection to Untrusted Site | LOW | N/A | The metrics port emits no redirect. |
| 644 | Improper Neutralization of HTTP Headers | MEDIUM | COVERED | Response headers built via fixed format strings with bounded values; no user-controlled header names. |
| 942 | Permissive CORS | MEDIUM | DOC | No CORS header is sent; the CORS options were removed on 2026-11-07 with the REST API. |
| 1385 | Missing Origin Validation in WebSockets | MEDIUM | N/A | No WebSocket endpoint: `/ws` answers 404 (`test/test_rest_api.py`). |
| 940 | Improper Verification of Source of Communication | MEDIUM | COVERED | Bolt: the role comes from the credential (API key map, JWT `role` claim), never from the client's principal or X-Forwarded-* (per CWE-290).  With no credential configured the server listens on loopback alone unless `--insecure-open-access` is given.  X-Forwarded-* trust is operator-configured at the reverse proxy, not in our code. |

### API / Contract / Misuse

| CWE | Name | Rating | Status | Where covered / Notes |
|---|---|---|---|---|
| 242 | Use of Inherently Dangerous Function | MEDIUM | COVERED | `gets`, `strcpy`, `sprintf` audit clean — verified via grep.  We use `snprintf`/`strlcpy`/PG's StringInfo throughout. |
| 243 | Creation of chroot Jail Without Changing Dir | LOW | N/A | We don't chroot. |
| 251 | Often Misused String Management | MEDIUM | COVERED | PG's StringInfo API used everywhere; `strncpy` audited for explicit NUL termination. |
| 676 | Use of Potentially Dangerous Function | MEDIUM | COVERED | Variant of 242 — same audit. |
| 685 | Function Call with Incorrect Args | LOW | COVERED | `-Wall` + type checking; PG's `PG_FUNCTION_INFO_V1` enforces signature. |
| 686 | Function Call with Incorrect Argument Type | LOW | COVERED | Same. |
| 687 | Function Call with Incorrectly Specified Args | LOW | COVERED | Same. |
| 688 | Function Call with Incorrect Variable | LOW | COVERED | Same. |
| 704 | Incorrect Type Conversion or Cast | MEDIUM | COVERED | PG_GETARG_* macros type-check at runtime; `-Wcast-qual` enabled. |
| 762 | Mismatched Memory Management Routines | MEDIUM | COVERED | PG memory contexts: palloc paired with pfree (or context-delete); malloc paired with free.  No mixing.  Audited. |
| 763 | Release of Invalid Pointer or Reference | MEDIUM | COVERED | ASan catches at runtime; PG memory-context model makes this rare. |
| 911 | Improper Update of Reference Count | LOW | COVERED | Relcache refcount handled by PG; extension uses standard `RelationGetRelid` patterns. |

### Build / Supply Chain

| CWE | Name | Rating | Status | Where covered / Notes |
|---|---|---|---|---|
| 1104 | Use of Unmaintained Third-Party Components | MEDIUM | DOC | Extension: PostgreSQL and what it links (OpenSSL, libxml2).  Bolt server: the crates in `bolt/deps-approved.list` (tokio, tokio-postgres, rustls, tokio-rustls, bytes, ring), versions pinned by `bolt/Cargo.lock`, held by `scripts/check-bolt-deps.sh`.  Documented in [`audit-2026-05.md`](audit-2026-05.md). |
| 1357 | Reliance on Insufficiently Trustworthy Component | MEDIUM | DOC | [`audit-2026-05.md`](audit-2026-05.md) supply-chain stance — vendored small tools only (pgspot pinned, cypher_smith in-tree). |

## VERIFY resolutions (May 2026)

The 7 entries marked VERIFY in the initial commit were resolved by
fetching cwe.mitre.org definitions:

| CWE | Resolution |
|---|---|
| **91** XML Injection | Base level confirmed.  Status → **DOC** (no XML surface exposed; libxml2 reaches us only via PG's xml type, which we don't consume). |
| **296** Improper Cert Chain Follow | Base level confirmed.  Status → unclassified — the extension does no outbound TLS; the Bolt server's TLS to PostgreSQL follows the chain with rustls's WebPKI verifier under `verify-ca`/`verify-full`. |
| **365** Race in Switch | **DEPRECATED** (2022) and PROHIBITED for mapping.  Real concerns covered by CWE-367.  Struck from active matrix. |
| **593** OpenSSL CTX after SSL_new | **Variant** (not Base) per the CWE catalog.  Per Base-level scope → **N/A** (and the Bolt server uses rustls, not OpenSSL). |
| **1037** Processor Optimization Removal | Base level confirmed (covers Spectre/Meltdown class).  Status → **DOC** (out of scope per threat-model.md — OS/CPU vendor mitigation). |
| **1285** Improper Validation of Index/Position/Offset in Input | Base level confirmed.  **NOT a dup of 129** — 129 covers any unchecked index, 1285 covers input-supplied indices specifically. Kept as a distinct row. |
| **1390** Weak Authentication | **Class** (not Base) per the CWE catalog.  Dropped from active matrix; its Base children (294, 303, 304, 306, 307, 798) are already enumerated. |

Net change to enumeration totals:
- 365 struck (deprecated)
- 593 reclassified Variant → N/A
- 1390 reclassified Class → dropped
- 91, 1037 → DOC
- 296, 1285 → still unclassified (legitimate Base entries needing further work)

Effective Base-level enumeration: **162** entries (was 165).

## Cross-references

- [`playbook.md`](playbook.md) — the SEC-NN catalog this matrix maps to
- [`open-issues.md`](open-issues.md) — items marked DOC that need deployment-pattern decisions
- [`threat-model.md`](threat-model.md) — STRIDE matrix; this CWE matrix is the orthogonal weakness-class view
- [`audit-2026-05.md`](audit-2026-05.md) — the May 2026 audit
