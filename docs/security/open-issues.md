# Security — open issues (NEEDS_HUMAN_REVIEW)

Items found during audit that **require deployment-pattern decisions**
or out-of-tree context to resolve.  Not in the playbook because the
fix isn't purely code — it's "decide the threat model, then act."

## SEC-13a — Auxiliary tables lack RLS

**Found:** session audit, May 2026.
**Status (2026-05-24):** RESOLVED.  Three pieces shipped:
`revoke_aux := true` on `pdb_enable_rls()`, the
`pdb_grant_tenant_access(role)` helper, and conversion of all 16
aux-table maintenance trigger functions to `SECURITY DEFINER`.

The original leak: a multi-tenant deployment with broad schema USAGE
let tenant roles `SELECT` directly from ~120 auxiliary tables exposing
counts, graph metadata, algorithm state, audit log, etc. — structural
information disclosure (not row data; RLS still protected pdb_nodes /
pdb_edges).

### Resolution shipped

Three complementary pieces:

1. **`revoke_aux := true` flag on `pdb_enable_rls()`** — when set,
   REVOKEs ALL on every `pdb_*` table FROM PUBLIC.  No table has
   default access; the principle is "all access is explicit".

2. **`pdb_grant_tenant_access(role_name TEXT)`** — grants exactly the
   minimum a tenant role needs to operate on pdb_nodes / pdb_edges.
   Aux tables are deliberately omitted; trigger-driven maintenance
   covers them via SECURITY DEFINER (below).

3. **`SECURITY DEFINER` aux-table triggers** — all 16 trigger
   functions that maintain auxiliary tables now run as the extension
   owner regardless of caller.  Trigger functions converted:
   `_pdb_node_graphs_maintain`, `_pdb_edge_scope_maintain`,
   `_pdb_label_counts_maintain_{ins,del,upd}`,
   `_pdb_edge_type_counts_maintain_{ins,del,upd}`,
   `_pdb_triple_counts_maintain_{ins,del,upd}` in
   `sql/extension/001_schema.sql`, plus `_pdb_node_before_hook`,
   `_pdb_edge_before_hook`, `pdb_cdc_node_trigger`,
   `pdb_cdc_edge_trigger`, and `pdb_audit_trigger_func` in the
   advanced modules.  All carry
   `SET search_path = plexaridb, pg_catalog, pg_temp` to neutralize
   search-path injection.

Recommended deployment:

```sql
SELECT pdb_enable_rls(default_deny          := true,
                      enforce_role_backstop := true,
                      revoke_aux            := true);
CREATE ROLE tenant_acme LOGIN PASSWORD '...';
ALTER ROLE tenant_acme SET plexaridb.tenant_id = 'acme';
SELECT pdb_grant_tenant_access('tenant_acme');
```

After this, all ~120 auxiliary tables are inaccessible to tenant_acme.

### Adversarial test results (2026-05-24)

`test/manual_audits/multi_tenant_isolation.sql` PART 6 confirms:

  pdb_pagerank_state    ✅ permission denied
  pdb_audit_log         ✅ permission denied (INSERT-only granted)
  pdb_label_counts      ✅ permission denied (trigger is SECURITY DEFINER)
  pdb_edge_type_counts  ✅ permission denied (trigger is SECURITY DEFINER)
  pdb_graphs            ✅ permission denied (trigger is SECURITY DEFINER)
  pdb_node_graphs       ✅ permission denied (trigger is SECURITY DEFINER)
  pdb_nodes             ✅ works (RLS scopes rows)
  pdb_error_codes       ✅ works (system-wide reference data)

PART 5 (middleware path) still passes: `INSERT INTO pdb_nodes` as
tenant_A succeeds because the SECURITY DEFINER triggers fire and
maintain aux tables on the tenant's behalf, with no grant required.

## SEC-13b — APOC functions execute user SQL with caller privileges

**Found:** session audit, May 2026.

`apoc_periodic_iterate`, `apoc_periodic_commit`, `apoc_do_when`,
`apoc_do_case` execute arbitrary SQL / Cypher with the caller's
privileges.  Default `EXECUTE PUBLIC` grant means any role with
USAGE on the plexaridb schema can call them.

In the current design, row security on `pdb_nodes` / `pdb_edges`
catches write attempts from a `allowed_operations='read'` tenant (WITH
CHECK on inserts and updates, a DELETE policy on deletes) — IF
`pdb_enable_rls()` has been called.

If RLS is not enabled (e.g. single-tenant deployment that turns on
multi-tenant later), apoc functions bypass the operation allow-list.

**Resolution requires:** deployment pattern decision:
- (a) Always `REVOKE EXECUTE FROM PUBLIC` on `apoc_*` functions
      during extension setup (would break legitimate operator use)
- (b) Document: "before granting tenants schema access, call
      `pdb_enable_rls()` AND `REVOKE EXECUTE FROM PUBLIC` on
      apoc functions"
- (c) Add an `allowed_operations` check inside each apoc function
      (intrusive; apoc execs arbitrary SQL so parsing it would be
      a new attack surface)

**Recommendation:** option (b), documented in the extension's
multi-tenant setup guide.

**Status (2026-05-19):** option (b) documented in
[`docs/security/multi-tenant.md`](multi-tenant.md), Step 2 ("Revoke
EXECUTE on APOC functions from PUBLIC").

**Status (2026-10-08):** RESOLVED by option (a). The extension
withholds from PUBLIC every function that runs SQL text its caller
supplies -- the APOC runners and every other one
`scripts/check-sql-text-runners.sh` finds (each held to a `REVOKE ...
FROM PUBLIC` after its definition), the federated functions, and the
functions that call one -- and `pdb_grant_tenant_access` grants no
function, so a tenant executes exactly what PUBLIC may. Operator use is
a documented grant to a role of the operator's choosing
([`multi-tenant.md`](multi-tenant.md), Step 2).
`plexaridb_tenant_isolation` checks it from the catalog and calls them
as a tenant.

## SEC-13c — Per-role tenant_id GUC not applied under SET ROLE / SET SESSION AUTHORIZATION

**Found:** session audit, May 2026.
**Status (2026-05-24):** RESOLVED via three opt-in defenses landed in
the same audit.  See `pdb_enable_rls()` and the scope settings'
privilege ([`multi-tenant.md`](multi-tenant.md#who-may-set-a-scope-setting)).

**Severity:** critical for any deployment that pools connections and
switches tenants per-request (PgBouncer transaction mode, custom app
pools, middleware that uses `SET ROLE`).

The recommended multi-tenant deployment pattern relies on per-role
GUC defaults:

```sql
ALTER ROLE tenant_a SET plexaridb.tenant_id = 'A';
ALTER ROLE tenant_a SET plexaridb.allowed_operations = 'read';
```

PostgreSQL applies these from `pg_db_role_setting` **only at session
start** (connection establishment).  `SET ROLE` and `SET SESSION
AUTHORIZATION` change the effective role for permission checks but
do **not** re-apply the target role's per-role GUC defaults.  The
session keeps whatever GUC values were set at login time — typically
empty for a connection-pool owner.

Reproduced (May 2026 audit):

```
# Fresh login as tenant_a — works correctly:
$ psql -U mt_a -d plexaridb -c "
    SELECT current_user, current_setting('plexaridb.tenant_id', true) AS t;
    SELECT * FROM pdb_nodes WHERE node_id IN (9000001, 9000003);"
  current_user | t
  mt_a         | A     ← GUC applied
  node_id | tenant
  9000001 | A         ← only own row visible

# Bypass — connect as superuser, SET SESSION AUTHORIZATION:
$ psql -U postgres -d plexaridb -c "
    SET SESSION AUTHORIZATION mt_a;
    SELECT current_user, current_setting('plexaridb.tenant_id', true) AS t;
    SELECT * FROM pdb_nodes WHERE node_id IN (9000001, 9000003);"
  current_user | t
  mt_a         |       ← GUC EMPTY — RLS sees no tenant filter
  node_id | tenant
  9000001 | A
  9000003 | B         ← TENANT B'S ROW VISIBLE TO TENANT A
```

The privilege check that protects `plexaridb.tenant_id` from a
manual SET is the right defense at session scope, but it does
nothing for this case: the GUC is just never set.  RLS policies
treat unset GUC as "no filter" (the `IS NULL OR = ''` branch), so
the connection sees the full untenanted view.

**Resolution: two opt-in defenses on `pdb_enable_rls()`, and the
middleware's `SET` grant.**

All three are opt-in to preserve backward compatibility with
existing single-tenant installs; the recommended multi-tenant
config in `multi-tenant.md` enables all three.

1. **`default_deny := true`** (RLS).  Flips the RLS policies from
   "unset GUC = no filter" to "unset GUC = no rows visible / no
   writes allowed".  Closes the direct bypass: a connection whose
   per-role GUC was not applied (because of SET ROLE / SET SESSION
   AUTHORIZATION) sees zero rows and cannot insert.

2. **`enforce_role_backstop := true`** (RLS).  Installs an
   additional RESTRICTIVE policy that scopes visibility by
   `current_user` matching the convention
   `<tenant_role_prefix><tenant_id>` (default `tenant_<id>`).
   Defense-in-depth: even if the GUC is unset, the role identity
   itself enforces isolation.  Roles whose names don't match the
   prefix (superuser, ops roles) are treated as administrative and
   the backstop is inert for them.

3. **The middleware's `SET` grant.**  The scope settings are
   superuser settings (`PGC_SUSET`, kept by `RESET ALL` and `DISCARD
   ALL`); the operator grants the middleware's role `SET ON PARAMETER`
   on them, and it sets them per request with `SET LOCAL`.  This
   replaced (2026-10-09) the `pdb_tenant_setter` role and a check hook
   on `PGC_USERSET` settings: PostgreSQL calls no check hook when a
   setting is reset, so a tenant role could clear its own scope with
   `RESET`, `SET ... TO DEFAULT` or `set_config(name, NULL)`, and with
   it the isolation, under `default_deny := false`.

**Recommended combination for multi-tenant deployments:**

```sql
SELECT pdb_enable_rls(
    default_deny          := true,
    enforce_role_backstop := true,
    tenant_role_prefix    := 'tenant_'
);
-- (optional, only if using connection-pooling middleware)
GRANT SET ON PARAMETER plexaridb.tenant_id, plexaridb.allowed_operations
    TO your_middleware_role;
```

**Adversarial test:** `test/manual_audits/multi_tenant_isolation.sql`
walks 9 attack scenarios (legacy bypass demonstration, default_deny,
role backstop with two tenants, superuser exemption, middleware-role
SET, non-member SET denied, write WITH CHECK).  Re-run after any
change to `pdb_enable_rls` or the scope settings' definitions.

**What's still residual:**

- The auxiliary-table information disclosure (SEC-13a) is now also
  resolved by the SECURITY DEFINER trigger conversion + tightened
  `pdb_grant_tenant_access` (see SEC-13a above).  Tenant roles created
  via the recommended deployment have no direct access to any
  auxiliary table.

- The APOC user-SQL path (SEC-13b) is resolved since 2026-10-08: the
  extension withholds those functions from PUBLIC (SEC-13b above).

**Status (2026-05-24):** RESOLVED.  Three defenses landed in
`sql/extension/010_sql_functions.sql` (RLS opt-ins) and
`src/runtime/guc/plexaridb_guc.c` (the scope settings, `PGC_SUSET`
with `GUC_NO_RESET_ALL` since 2026-10-09).  Adversarial test in
`test/manual_audits/`; every path that changes a scope setting is pinned
in `test/sql/plexaridb_errors.sql`.  Production deployments
should adopt the recommended combination above.

## JWT — nbf / iss / aud validation

**Found:** session audit, May 2026 (during SEC-06 deep review).
**Status:** RESOLVED.  The Bolt server's bearer scheme
(`Auth::verify_jwt`, `bolt/src/auth.rs`) checks `exp`, `nbf`, `iss`
and `aud` on claims parsed by a strict JSON parser
(`parse_claims`, `bolt/src/json.rs`).

Configuration (CLI flags on the Bolt server):
- `--jwt-issuer ISS` — reject tokens whose `iss` claim ≠ `ISS`.
  Exact string match; no substring/prefix bypass.
- `--jwt-audience AUD` — reject tokens whose `aud` claim does not
  contain `AUD`.  Handles both string and array shapes (RFC 7519).
  Cross-claim confusion (matching the configured aud value against
  some other claim like `iss`) cannot occur: only the parsed `aud`
  claim is read.  `--jwt-audience` is required with a JWT secret.
- `--jwt-no-nbf-check` — disable `nbf` enforcement (for legacy
  tokens that don't set `nbf`).  Default: enforced with a 60s clock
  skew margin.

Bug classes the strict parser refuses:
- Issuer prefix-bypass: `{"iss":"trustedX"}` does not satisfy
  `--jwt-issuer=trusted`; the parsed value is compared exactly.
- Audience cross-claim: `{"aud":"other","iss":"api"}` does not
  satisfy `--jwt-audience=api`.
- String-typed or float exp/nbf: `{"exp":"1900000000"}` and
  `{"exp":1.8e9}` are refused; `exp` and `nbf` must be integers, and
  `exp` is required.
- Duplicate or escaped claims: a token that names a claim twice,
  writes an escape in a claim name, or writes one in the value of
  `role`, `iss` or `aud`, is refused.

Coverage: the tests in `bolt/src/auth.rs` refuse each bad token in turn
(`each_bad_token_is_refused`) and feed the verifier mutated tokens
(`mangled_tokens_are_refused_and_never_panic`); `make bolt-test` runs
them.  `drivers/python/tests/test_bolt_auth.py` covers bearer logins
over the wire.

## TLS — cipher list

**Found:** session audit, May 2026.
**Status:** RESOLVED.  The Bolt server's TLS is rustls
(`bolt/src/tls.rs`), which offers only its fixed AEAD, forward-secret
suites over TLS 1.2 and 1.3; there is no cipher list to get wrong, and
`--tls-ciphers` is refused at start.  `--tls-min-version`,
`--tls-client-auth`, `--tls-ca` and the matching `BOLT_TLS_*` env vars
remain.

[`docs/security/tls.md`](tls.md) documents:
- What the fixed suites exclude, and how to capture the negotiated
  list for an auditor.
- Compliance cross-reference (SOC 2 / FedRAMP Moderate /
  PCI-DSS 4.0 / HIPAA).
- TLS 1.2 vs TLS 1.3 minimum-version selection and the driver-matrix
  caveat when raising the floor.
- mTLS configuration (`--tls-ca` + `--tls-client-auth required`).
- The hardening that's always on (no renegotiation, no session
  tickets, no compression).
- TLS from the Bolt server to PostgreSQL (`sslmode`).

Hardened-deployment one-liner is in the TL;DR of that doc.

## Cryptographic primitive review

**Found:** session audit, May 2026.

The Bolt server verifies JWT signatures with ring's HMAC-SHA256
(`signature_ok`, `bolt/src/auth.rs`) and compares API keys with a
hand-written constant-time loop (`same`, `bolt/src/auth.rs`).  We have
NOT:

- Formally verified that ring's HMAC verification and that loop meet
  our constant-time requirements
- Audited side-channel resistance (cache timing, branch prediction)
- Reviewed the choice of HS256 vs HS384/HS512 against any specific
  threat model

**Resolution requires:** crypto-specialist review.  Out of scope
for in-tree audit.  Recommendation: external pentest from a firm
with crypto expertise (Trail of Bits, Cure53, NCC Group) if the
threat model requires.

## SEC-14 — 200+ functions without explicit `SET search_path`

**Found:** session audit, May 2026 (pgspot integration).

`pgspot` flags 200+ PS005 warnings on PlexariDB SQL: functions defined
without `SET search_path = pg_catalog, pg_temp` in their options.
For SECURITY INVOKER functions (the default in our core extension)
the risk is reduced because functions run with the caller's privileges.
For SECURITY DEFINER functions (a few in `sql/modules/advanced/
enterprise.sql`), this is a real privilege-escalation vector.

**Resolution requires:** a bulk cleanup pass.  Estimated 200+ function
definitions across:
- `plexaridb--0.1.0.sql` (main extension SQL — bulk of hits)
- `sql/extension/010_sql_functions.sql`
- `sql/extension/versions/*.sql`

The change is mechanical (add `SET search_path = pg_catalog, pg_temp`
to each `CREATE FUNCTION`) but verbose.  Recommended approach:
1. Audit SECURITY DEFINER functions first (highest risk, smallest set)
2. Then SECURITY INVOKER functions in security-sensitive paths
   (RLS-related, ACL, GUC-checking)
3. Then everything else in a script-generated bulk PR

**Mitigation in current code:** SQL the extension runs as another
role pins the owner's search_path (`pdb_owner_search_path_pin()` in
`src/engine/storage/plexaridb.c`).  A session's own search_path is
still the user's to set; per-function `SET` is the durable fix.

## Dependency CVE status

**Found:** session audit, May 2026.

We have not audited the CVE status of:
- OpenSSL version in the build container (PostgreSQL links it)
- libxml2 (transitively pulled in)
- the Bolt server's crates and their dependency trees (pinned by
  `bolt/Cargo.lock`; no advisory scan such as `cargo audit` runs)

**Resolution requires:** add `apt list --upgradable` (or equivalent
distro security tracker) to CI.  Not high-priority for a single-
container dev setup; high-priority for a customer-facing build.

---

## How to close an item

When a NEEDS_HUMAN_REVIEW item is resolved (or decided against):

1. Move it from this file to `SECURITY_AUDIT.md` with the commit hash
2. If it's a new code pattern, add a SEC-NN section to `playbook.md`
3. If it's a deployment recommendation, link to the operator docs
4. Delete the line from this file

Don't just delete without recording.  The audit history is the
regression-prevention record.
