# Multi-tenant deployment guide

Multi-tenant deployment for PlexariDB is an **operator responsibility**,
not a default. This document covers the setup steps and known
limitations a deployment must accept before exposing one PlexariDB
instance to multiple tenants.

This guide is the canonical resolution for two open issues from
[`docs/security/open-issues.md`](open-issues.md):

- **SEC-13a** — auxiliary tables lack RLS (structural information disclosure)
- **SEC-13b** — APOC functions execute user SQL with caller privileges
  (the extension now withholds every such function from PUBLIC: step 2)

If you are not running multi-tenant, **none of this is required**.
PlexariDB ships single-tenant-safe: a single tenant per database is
the supported default and needs no extra configuration.

> **Connection pooling.** Per-role defaults (`ALTER ROLE tenant_a
> SET plexaridb.tenant_id = 'A'`) are applied only at **session
> establishment**: `SET ROLE` and `SET SESSION AUTHORIZATION` do not
> re-apply them.  A pooled middleware therefore sets the scope itself,
> with `SET LOCAL` in each request's transaction, as a role granted
> `SET` on the scope settings (see
> [Connection-pooling middleware](#connection-pooling-middleware-optional)).
> The Bolt server is the exception: it applies the role's stored scope
> settings itself at each login (see the same section).
> Two opt-in policies harden against a request that sets none
> (SEC-13c): `default_deny:=true` (no tenant → no rows) and the
> `enforce_role_backstop` flag (role name encodes tenant).  See Step 1
> below for the recommended combination.

---

## TL;DR — the recommended pattern

```
                ┌────────────────────────┐
   tenants ───→ │   tenant middleware    │ ───→ PostgreSQL (PlexariDB)
                │  (auth, GUC bootstrap) │       (one role per tenant,
                └────────────────────────┘        no direct CONNECT
                                                  for tenants)
```

- **Tenants do NOT connect to PostgreSQL directly.** They connect to
  a middleware (your application, a connection broker, PgBouncer
  with auth_query, etc.) which authenticates them and forwards a
  scoped connection.
- **Middleware sets the scope for each request** with `SET LOCAL`, in
  the request's transaction, before any tenant statement:
  `plexaridb.tenant_id`, `plexaridb.allowed_labels`,
  `plexaridb.allowed_edge_types`, `plexaridb.allowed_operations`.  Only
  a superuser or a role granted `SET` on a scope setting may set it, and
  no session may clear one it may not set
  ([Who may set a scope setting](#who-may-set-a-scope-setting)).
- **The library is preloaded** (`shared_preload_libraries`), in every
  backend that serves a tenant: see Step 1.
- **RLS is enabled** on `pdb_nodes` / `pdb_edges_topology` /
  `pdb_edge_payload` (the `pdb_edges` view is `security_invoker`, so the
  table policies apply through it) so even if a tenant bypasses
  middleware their queries are scoped.  Writes are scoped as well as
  reads:
  - a node written without a `tenant_id` gets the session's, on every
    path, and one carrying another tenant's is refused (see "Writes under
    a tenant" below);
  - a relationship is the tenant's by its endpoints: it is visible, and
    may be written, only while both its endpoints are the tenant's nodes,
    whatever its properties carry; its properties follow it -- read,
    updated, deleted and inserted: properties for a relationship the role
    cannot see are refused (`pdb_edge_payload_follows_insert`), as are ones
    that name another tenant; and a relationship's `edge_id` never
    changes;
  - a node or relationship written outside `allowed_labels` or
    `allowed_edge_types` is refused, naming the policy, and an UPDATE or
    DELETE reaches only the rows the lists and the role backstop show,
    one that reads no column (`DELETE FROM pdb_nodes`) included;
  - an UPDATE or DELETE reaches only the tenant's own rows;
  - under a read-only `allowed_operations` list (`'read'`, in any case or
    spelling the engine accepts) no SQL INSERT, UPDATE or DELETE runs. A
    list that grants any write operation allows SQL writes: the
    per-operation restriction is the engine's, on Cypher, because the
    engine's own writes are not one SQL command each (a DELETE in a named
    graph is an UPDATE of a membership row, for example).

  Every command has a permissive base policy, so a tenant role writes its
  own rows through Cypher, and the restrictive rules read a row the same
  way for a read and for its update or delete: a write the policies
  refuse raises, or never matches the row.  A refused INSERT or UPDATE
  errors; a DELETE of a row the tenant cannot see matches no rows, as
  PostgreSQL's row security does.  All of this is pinned in
  `test/sql/plexaridb_tenant_isolation.sql`.
- **The functions that run their caller's SQL text are withheld from
  PUBLIC** by the extension (`apoc.periodic.iterate`, `apoc.do.when` and
  the rest; step 2), so no tenant can call them, directly or through a
  Cypher `CALL`.
- **The middleware connects as a role that is not the extension's owner**
  (nor a superuser, nor a role granted the SQL-text runners). A tenant's
  Cypher runs with that role's privileges: as the owner it would bypass
  row security and could run the caller's SQL.
- **Auxiliary tables** (label counts, edge-type counts, etc.)
  remain readable by any role with schema USAGE.  This is a known
  limitation — see "Known limitation" below.

If your threat model can tolerate the auxiliary-table limitation,
this pattern is the supported way to deploy multi-tenant today.

---

## Step 1 — Enable RLS (recommended config)

**Preload the library first.** Scoping needs `plexaridb` in
`shared_preload_libraries` (or in `session_preload_libraries` for every
backend that serves a tenant).  A backend that has not loaded the
library treats the `plexaridb.*` settings as placeholders, which any role
may set, and the row-security policies read them.  `pdb_enable_rls` and
`pdb_enable_user_isolation` refuse unless one of the two settings names
the library (pinned in `test/tap/t/027_scope_settings.pl`).

Before granting tenants any access, call:

```sql
SELECT plexaridb.pdb_enable_rls(
    enforce_labels        := true,
    enforce_edge_types    := true,
    enforce_tenant        := true,
    enforce_operations    := true,
    default_deny          := true,    -- unset GUC = no rows (SEC-13c safety net)
    enforce_role_backstop := true,    -- role NAME also encodes tenant
    tenant_role_prefix    := 'tenant_',
    revoke_aux            := true     -- REVOKE all aux tables FROM PUBLIC (SEC-13a)
);
```

The three opt-in flags together close the SEC-13c bypass
(`SET ROLE` / `SET SESSION AUTHORIZATION` not re-applying per-role
GUC defaults):

- `default_deny := true` — when the `plexaridb.tenant_id` GUC is
  empty, the RLS policy returns **no rows** instead of all rows.
  Pooled connections that forget to set the GUC see nothing.  It covers
  a missing tenant only, not an empty label or type list, operations
  list or predicate: those a session cannot clear unless it may set
  them ([Who may set a scope setting](#who-may-set-a-scope-setting)).
  Recommended for every pooled deployment.

- `enforce_role_backstop := true` — installs an additional
  RESTRICTIVE policy on the nodes that checks `current_user` against
  the convention `<tenant_role_prefix><tenant_id>` (default
  `tenant_<tenant_id>`); a relationship follows it through its
  endpoints.  The role *identity* enforces isolation
  independent of any GUC.  Roles whose names don't start with the
  prefix (superuser, ops roles) are treated as administrative and
  the backstop is inert for them.

- `tenant_role_prefix` — naming convention for the backstop.
  Default `tenant_`; tenants are roles `tenant_A`, `tenant_B`, etc.  It is
  matched as a literal prefix (`starts_with`): `_` and `%` in it are not
  wildcards, so a role named `tenantXA` is not a tenant role.

- `revoke_aux := true` — REVOKE ALL on every `pdb_*` table FROM
  PUBLIC.  Closes the SEC-13a structural information disclosure
  via auxiliary tables (label counts, edge-type counts,
  pagerank/leiden state, etc.).  After revoking, each tenant role
  must be granted access explicitly via
  `pdb_grant_tenant_access(role)` (see Step 3 below).  No table
  has default PUBLIC access after this — the principle is
  **"all access is explicit"**.

**Legacy single-tenant or migration scenarios** can pass the new
flags as `false` to keep the original "unset GUC = no filter,
PUBLIC has table access" semantics, but new deployments should
use the recommended config above.

**Verification:**

```sql
-- Should return all three tables with rowsecurity = true
SELECT tablename, rowsecurity FROM pg_tables
  WHERE schemaname = 'plexaridb'
    AND tablename IN ('pdb_nodes', 'pdb_edges_topology', 'pdb_edge_payload');

-- On each table: the permissive default and write policies; a
-- restrictive SELECT policy per enforced dimension (label, edge type,
-- tenant, role backstop); and the restrictive write policies -- the
-- tenant's INSERT/UPDATE/DELETE scoping (on the topology, the endpoint
-- check) and the read-only DELETE refusal.
SELECT tablename, policyname FROM pg_policies
  WHERE schemaname = 'plexaridb' ORDER BY tablename, policyname;
```

### Connection-pooling middleware (optional)

If your middleware pools PG connections and switches identity per
request, per-role defaults are not re-applied on switch.  The middleware
sets the scope itself.

#### Who may set a scope setting

The eight scope settings -- `plexaridb.tenant_id`, `current_user_id`,
`allowed_labels`, `allowed_edge_types`, `allowed_operations`,
`acl_traversal_mode`, `acl_node_predicate` and `acl_edge_predicate` --
are superuser settings (`PGC_SUSET`).  PostgreSQL checks the privilege
to set one before it handles any value, so a role that may not set one
can neither change nor clear it: `SET`, `SET LOCAL`, `RESET`, `SET ...
TO DEFAULT`, `set_config` with a value or with NULL, an `UPDATE` of
`pg_settings`, a function's `SET` clause, and `ALTER ROLE` / `ALTER
DATABASE ... SET` are all refused.  `RESET ALL` and `DISCARD ALL` leave
them as they are.  An `ALTER ROLE` / `ALTER DATABASE ... SET` that a
superuser made applies at login.  Pinned in
`test/sql/plexaridb_errors.sql`, on every supported PostgreSQL version.

The middleware's role is granted `SET` on them (PostgreSQL 15+):

```sql
GRANT SET ON PARAMETER plexaridb.tenant_id, plexaridb.current_user_id,
    plexaridb.allowed_labels, plexaridb.allowed_edge_types,
    plexaridb.allowed_operations, plexaridb.acl_traversal_mode,
    plexaridb.acl_node_predicate, plexaridb.acl_edge_predicate
    TO your_middleware_role;
```

Grant only the settings it sets.  The grant:
- is the cluster's, not one database's;
- is made by a superuser;
- survives `DROP EXTENSION`;
- blocks `DROP ROLE` until it is revoked (`REVOKE SET ON PARAMETER ...
  FROM your_middleware_role`).

A member of a granted role holds the privilege only through
inheritance: not as a `NOINHERIT` member, nor (PostgreSQL 16+) through a
membership granted `WITH INHERIT FALSE`, unless it `SET ROLE`s to the
granted role.  `your_middleware_role` is not the extension's owner or a
superuser: tenants' statements run with its privileges.

**Upgrading from a `pdb_tenant_setter` setup.**  Membership in
`pdb_tenant_setter` no longer lets a role set a scope setting; the role
is an ordinary role.  Grant it the privilege, and its members keep
working:

```sql
GRANT SET ON PARAMETER plexaridb.tenant_id, plexaridb.current_user_id,
    plexaridb.allowed_labels, plexaridb.allowed_edge_types,
    plexaridb.allowed_operations, plexaridb.acl_traversal_mode,
    plexaridb.acl_node_predicate, plexaridb.acl_edge_predicate
    TO pdb_tenant_setter;
```

#### The request

Set the scope with `SET LOCAL`, in the request's transaction, before any
statement of the tenant's, then switch to the tenant's unprivileged role:

```sql
BEGIN;
SET LOCAL plexaridb.tenant_id = '<from-auth-token>';
SET LOCAL plexaridb.allowed_operations = 'read';
SET LOCAL ROLE tenant_role;           -- unprivileged, no SET grant
-- ... the tenant's statements ...
COMMIT;
```

- **`SET LOCAL` only.**  The scope ends with the transaction, so nothing
  outlives the request.  `RESET ALL` and `DISCARD ALL` (PgBouncer's
  `server_reset_query`) no longer clear a scope setting: a scope set at
  session level stays on the connection until the middleware clears each
  setting itself.
- **Never inside a subtransaction the tenant can roll back.**  A scope
  set after the tenant's `SAVEPOINT` ends at its `ROLLBACK TO`.
- **A scoped session is restricted.**  While any scope setting is in
  force, the statement cannot reach `set_config` or unchecked SQL text:
  Cypher's `CALL set_config(...)` and the SQL-text functions are refused,
  and `pdb_sql` text is held to the restricted session's policy (see
  "`pdb_sql` text" below), even for a role holding the grant.  Never grant `SET` on the
  scope settings to a role that serves raw SQL (an application's own SQL
  endpoint, say): it could set its own scope.  A session under a switched identity
  or confined by row security is restricted the same way (see
  [The restricted session](#the-restricted-session)).

**Role switching does not confine a client that runs raw SQL.**  A
statement the client writes can restore the login identity, and with it
every privilege the pool's role holds: `RESET ROLE`, `SET ROLE NONE`,
`set_config('role', ...)`, `RESET SESSION AUTHORIZATION`, `DISCARD ALL`,
the end or abort of the transaction that a `SET LOCAL ROLE` belongs to,
and `ROLLBACK TO` a savepoint taken before the switch.  Role-switching
patterns -- the request above, and the role backstop's `SET SESSION
AUTHORIZATION tenant_<X>` -- are sound only when the middleware mediates
the tenant's statements, so that the tenant writes Cypher and never SQL.
A Cypher statement (`pdb_cypher`, `pdb_cypher_bolt`, the nested
runners) under a switched identity is a restricted session: it
reaches none of the statements above -- `CALL set_config`, by any route,
and the SQL-text functions are refused, and `pdb_sql` text may call no
`set_config`.  Before this was so, a
backstop tenant needed no grant to climb back: `CALL set_config(
'session_authorization', ...)` through the count shortcut, or a
`set_config` inside `pdb_sql(...)`, restored the login.

**The Bolt server is such a middleware.**  Each Bolt session runs as
the role its credential proves -- an API key's mapped role or a JWT's
`role` claim -- switched to (the `role` setting, which `SET ROLE` sets,
the name bound as a parameter; `bolt/src/sql.rs`) from an
authenticator pool login that holds nothing, verified (`current_user` is
the role, and the role is not privileged), and reset before the
connection is reused, which is checked.  The server also puts the role's
stored scope settings in force (`ALTER ROLE ... SET plexaridb.tenant_id`
and the other seven scope settings, for the role or for the role `IN
DATABASE`, the database's row winning name by name as at a login): it
sets them as the pool login before the switch, proves after it that each
is in force and that the role cannot set it (nor can any role it is a
member of), and clears them before the
connection is reused.  So a tenant defined by a stored setting sees over
Bolt what a login of its role sees, and cannot change or clear the
setting from its session.  The pool login needs `GRANT SET ON PARAMETER`
for each scope setting a mapped role stores.  A login is refused, and the
server's log names the setting, when the role stores a setting the pool
login may not set, when the role or any role it is a member of holds
`SET` on one, or when the role stores any setting that is not a scope
setting: the server applies no other, and a role that would run without
one of its defaults is not served.  Store scope settings for roles, not
for the database or for all roles (`ALTER DATABASE ... SET`, `ALTER ROLE
ALL SET`): the pool login's own connection would then carry the scope,
and the server refuses every logon
(`test_a_scope_stored_for_the_whole_database_serves_no_one`).
(`test_a_roles_stored_scope_is_in_force_as_for_a_login`,
`test_stored_scopes_do_not_pass_between_clients_of_one_connection`,
`test_the_session_cannot_change_its_stored_scope` and
`test_a_role_whose_stored_settings_cannot_hold_is_refused` in
`drivers/python/tests/test_bolt_auth.py`.)  See [the Bolt protocol
page](../src/content/docs/protocols/bolt.md) for the flags and the
authenticator's setup.  The HTTP REST API, which ran each request the
same way, was removed on 2026-11-07; the server's one HTTP listener
serves `/health` and `/metrics` and runs no statement for a client.

**Pattern: role backstop only.**  Use a per-tenant role that matches the
`tenant_role_prefix` convention, and map each tenant's credential to it
(`--api-key-map`, a JWT `role` claim).  The backstop policy enforces
isolation from the role name alone; no setting is needed per request.
Switch with `SET ROLE` from an authenticator, never with `SET SESSION
AUTHORIZATION`: that needs a superuser pool login, which the server
refuses when authentication is configured.  The caveat above applies to
any other middleware.

---

## Step 2 — The SQL-text runners: withheld by the extension

Some functions run SQL text their caller supplies, with the caller's
privileges: the APOC runners (`apoc_periodic_iterate`,
`apoc_periodic_commit`, `apoc_do_when`, `apoc_do_case`), the `EXPLAIN`
and query helpers (`pdb_explain_query`, `pdb_query_cost`, ...), the bulk
loaders that take a query (`pdb_graph_bulk_load`,
`pdb_import_nodes_from_query`, ...), `pdb_bulk_execute`,
`pdb_define_function`, the federated functions, and the rest.  A tenant
that may send only Cypher would reach SQL through them.

The extension withholds every one of them from PUBLIC: nothing to run
here.  `scripts/check-sql-text-runners.sh` finds them and holds each to a
`REVOKE ... FROM PUBLIC` after its definition;
`sql/generated/sql_text_classes.tsv` lists every function with a text
argument and what its text reaches (`sql-text`, `sends` and `calls` are
withheld).  Only the owner calls them.  The extension creates no
operator role; to let one call, say, the APOC runners:

```sql
GRANT EXECUTE ON FUNCTION
    plexaridb.apoc_periodic_iterate(TEXT, TEXT, JSONB),
    plexaridb.apoc_periodic_commit(TEXT, JSONB),
    plexaridb.apoc_do_when(BOOLEAN, TEXT, TEXT, JSONB),
    plexaridb.apoc_do_case(JSONB, TEXT, JSONB)
TO <operator_role>;
```

Such a role, like the owner, runs a statement's SQL text with its own
privileges: it must never run a tenant's Cypher.

**Verification:**

```sql
-- No rows: PUBLIC executes none of the APOC runners
SELECT p.oid::regprocedure
  FROM pg_proc p
 WHERE p.pronamespace = 'plexaridb'::regnamespace
   AND p.proname IN ('apoc_periodic_iterate', 'apoc_periodic_commit',
                     'apoc_do_when', 'apoc_do_case')
   AND has_function_privilege('public', p.oid, 'EXECUTE');
```

---

## Step 3 — Create per-tenant roles + grant via pdb_grant_tenant_access

Each tenant needs a PostgreSQL role.  Use the `pdb_grant_tenant_access`
helper to grant the minimum a tenant needs — never run
`GRANT SELECT ON ALL TABLES IN SCHEMA plexaridb TO <tenant>`, which
exposes all auxiliary tables for direct `SELECT`.

```sql
-- Per-tenant role.  Naming matches tenant_role_prefix from Step 1
-- so the role-backstop policy can scope visibility from current_user.
CREATE ROLE tenant_acme LOGIN PASSWORD '<from secret manager>';
ALTER ROLE tenant_acme SET plexaridb.tenant_id = 'acme';
ALTER ROLE tenant_acme SET plexaridb.allowed_operations = 'read';

-- Grant the minimum: schema USAGE, the graph tables with RLS, the
-- lookups the engine reads as the caller, sequences.
SELECT pdb_grant_tenant_access('tenant_acme');
```

`pdb_grant_tenant_access` grants exactly:

- `USAGE` on the `plexaridb` schema
- `SELECT/INSERT/UPDATE/DELETE` on `pdb_nodes`, `pdb_node_embeddings`,
  `pdb_edges` and its two base tables `pdb_edges_topology` /
  `pdb_edge_payload` (RLS scopes rows), plus `SELECT (type_id, edge_type)`
  on `pdb_edge_type_counts` so the view can resolve type names (every
  tenant's names: see [What every tenant sees](#what-every-tenant-sees);
  the counts stay hidden)
- `SELECT` on `pdb_node_fulltext`, `pdb_node_fulltext_indexes` and
  `pdb_declared_constraints`
- `SELECT/DELETE` on the membership junctions `pdb_node_graphs` and
  `pdb_edge_scope` (their policies follow each row's node or edge)
- `SELECT` on `pdb_error_codes`, when the runtime modules have created it
- `USAGE/SELECT` on all sequences
- `EXECUTE` on `_pdb_edge_type_register` (a writer registers edge types;
  each new type is charged to the tenant, or else the role, and
  `plexaridb.edge_type_quota` caps one registrant's types)

It grants no other function: a tenant executes exactly what PUBLIC may.
So a function revoked from PUBLIC -- by the extension or by you, before
or after the tenant was granted -- binds every tenant at once.

It does **not** grant access to `pdb_pagerank_state`, `pdb_leiden_state`,
`pdb_change_log`, `pdb_explain_log`,
`pdb_anomaly_log`, or ~110 other auxiliary tables.

### Connection-pooled middleware

If your middleware pools PG connections and switches identity per
request, see [Connection-pooling middleware](#connection-pooling-middleware-optional)
above: the middleware's role is granted `SET` on the scope settings and
sets them with `SET LOCAL` per request.

### Restricting function access for some tenants

A tenant executes what PUBLIC may, so a revoke from one tenant role alone
changes nothing.  To forbid a function for some tenants, revoke it from
PUBLIC and grant it to the roles that keep it (each signature by its
argument types):

```sql
REVOKE EXECUTE ON FUNCTION pdb_pagerank(double precision, integer, integer) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION pdb_pagerank(double precision, integer, integer) TO tenant_beta;
```

`test/sql/plexaridb_tenant_isolation.sql` runs exactly this after the
tenants were granted: the other tenant is refused, `tenant_beta` runs it.

---

## What every tenant sees

Row security confines a tenant's rows.  A few names belong to the
database rather than to a tenant, and every tenant role reads them:

- **Relationship-type names.**  Relationship types come from one registry
  for the database, and the type catalog is how a tenant's own
  relationships get their names: the `pdb_edges` view, the
  relationship-type policy and the engine's name lookups all read it as
  the caller.  So a tenant reads every type's name and id
  (`SELECT edge_type FROM plexaridb.pdb_edge_type_counts`), other
  tenants' types included.  It does not read the per-type counts or who
  registered a type.  `CALL db.relationshipTypes()` lists only the types
  of the relationships the tenant sees.  A tenant can also confirm that
  a name it guesses exists, by registering it.
- **Declared constraints.**  `pdb_declared_constraints`, which `SHOW
  CONSTRAINTS` lists, names the labels, relationship types and properties
  that every graph's constraints cover.  Only an operator declares them:
  a restricted session is refused `CREATE CONSTRAINT`.
- **Graph names.**  `USE` with an unknown graph raises
  `DatabaseNotFound` (see [The restricted session](#the-restricted-session)).

Node labels are not among them: a label lives on its node's row, and
`CALL db.labels()` reads the nodes the tenant sees.

Treat these names as you would table and column names, and keep
confidential information out of them.  Tenants whose vocabulary is itself
confidential belong in separate databases.

Pinned by `plexaridb_tenant_isolation` (the relationship-type-name
section: a backstop tenant reads both tenants' type names, is refused the
counts, and reads and lists only its own relationships).

---

## Auxiliary tables (SEC-13a) — resolved

**Fully closed by `revoke_aux := true` + `pdb_grant_tenant_access` +
`SECURITY DEFINER` triggers.**

All ~120 auxiliary tables (`pdb_label_counts`, `pdb_edge_type_counts`,
`pdb_graphs`, `pdb_node_graphs`, `pdb_edge_scope`, `pdb_pagerank_state`,
`pdb_leiden_state`, `pdb_change_log`, etc.) are inaccessible to tenant roles.  A tenant
that attempts `SELECT * FROM pdb_label_counts` or
`SELECT * FROM pdb_graphs` receives `permission denied for table`.

The 16 trigger functions that maintain these tables on
`INSERT/UPDATE/DELETE` of `pdb_nodes` / the edge tables run with
`SECURITY DEFINER`, so they execute as the extension owner and do not
require tenant roles to hold any grant on the auxiliary tables they
touch.

Tenants retain RLS-scoped access to `pdb_nodes` and the edge tables only.
The audit script at
[`test/manual_audits/multi_tenant_isolation.sql`](../../test/manual_audits/multi_tenant_isolation.sql)
exercises this end-to-end (PART 6 confirms direct reads on auxiliary
tables are denied while trigger-mediated writes through `pdb_nodes`
still succeed).

---

## Row security and the graph store

The graph store answers traversals from a memory-mapped copy of the
topology and the nodes, and no policy filters that copy.  So while a
policy restricts a role on a graph table (`pdb_nodes`,
`pdb_edges_topology` or `pdb_edge_payload`), under `pdb_enable_rls` or
`pdb_enable_user_isolation`:

- **Cypher answers from SQL, under the role's policies, except for the
  reads that judge what they take from the store.**  A one-hop pattern
  (with or without a relationship type or a destination label), a
  forward chain of hops (with its `ORDER BY ... LIMIT` bounded in the
  walk, or walked back from a terminal that inline properties select),
  the level search of a variable-length pattern and the variable-length
  walk (with or without a named path or a relationship list) read the
  store for a restricted role, and before using a node run the role's own
  node policies and the session's scope on that node's row; a
  relationship is used only when its type is allowed and both its
  endpoints pass, so a path or a relationship list holds no node the role
  cannot read.  A walk's relationships, and its nodes, are fetched by a
  statement the role's policies apply to.  A chain split at a meeting
  point, a closed chain, and a chain under the engine's scope (a tenant
  or a label list) answer hop by hop or from SQL.  This holds only where
  the policies on the edge tables are the ones `pdb_enable_rls()` or the enterprise `pdb_enable_graph_rls()`
  writes (or one rule of each, both enabled), and the node policies read
  the node's own columns through built-in, non-volatile functions; and only
  for a statement with no write clause, on the default graph of a
  one-graph catalog.  Relationships written since the store was built --
  committed by another session, or pending in the statement's own
  transaction -- are read as the statement's snapshot sees them and
  judged as built ones are, so a pending relationship to a node the role
  cannot see is never followed.  The walk and the level search also read a
  store holding writes not yet merged into its base.  The relationships
  are read from SQL instead while such a store also has relationship
  writes pending, while the written relationships touch more nodes than
  the store keeps track of, while one of them is of a type created since
  the build, or while a property of a built relationship has been changed
  since the build (`plexaridb_rls_store`, isolation `rls_store_edge_overlay`, TAP
  `058_store_row_filter_segments.pl`).  The role
  may be the one the session logged in as or one it reached by `SET ROLE`,
  which is how the Bolt server reaches each client's role: the policies
  and the privileges are judged for the current role either way, as
  PostgreSQL judges them for the SQL form, and the engine's scope with
  them.  A membership test in a node policy is judged as a set computed
  once for the statement, as the current role under the statement's
  snapshot: `x IN (SELECT ...)` and `x NOT IN (SELECT ...)` over a
  sub-select that reads nothing of the node, and a correlated
  `EXISTS (SELECT ... WHERE m.col = <the node's column> AND ...)` that
  the policy reaches through `AND` and `OR` alone, where `x` and the
  node's side are a column of the node or one key of its properties
  (`properties ->> 'tenant_id'`).  A set larger than `work_mem` is left
  to SQL.  A tenant read through a function of your own is judged as
  PostgreSQL inlines it into the SQL form: write it as `LANGUAGE sql
  STABLE`, not `SECURITY DEFINER` and with no `SET` clause, for example
  `CREATE FUNCTION app.current_tenant() RETURNS text LANGUAGE sql STABLE
  AS $$ SELECT current_setting('app.tenant', true) $$`, and
  `tenant_id = app.current_tenant()` answers from the store; the same
  function in PL/pgSQL, or one that is `IMMUTABLE`, `SECURITY DEFINER` or
  carries a `SET` clause, answers from SQL.  Everything else
  answers from SQL as before: a session under `SET SESSION
  AUTHORIZATION`, a statement inside a `SECURITY DEFINER` function, row
  security enabled on `pdb_edge_types`, an `EXISTS` under `NOT`, `CASE`,
  `IS NULL` or a comparison, one with `LIMIT`, an aggregate or a second
  reference to the node, a membership test whose node side is a cast or
  other expression that could fail, a sub-select over a function of the
  user's that does not inline, a function the role may not execute, a
  volatile function or a
  set-returning `FROM`, any other policy on the edge tables, a custom
  scope predicate (`plexaridb_rls_store`, the membership policies).
  `plexaridb.store_row_filter = off` sends every restricted read to SQL.
  Every other store-backed tier declines: the count and tally tiers, the
  size of a pattern comprehension, `COUNT { }` and `EXISTS { }`
  subqueries, the sort-limited hop, the remaining CSR expansions.  (Before,
  the pattern-comprehension size and the `COUNT`/`EXISTS` subqueries were
  answered from the store for a restricted role too, counting
  relationships it cannot read, and the sort-limited hop raised
  "permission denied" on a table `pdb_grant_tenant_access` withholds.)  An
  edge count keeps the join to its far node, since a policy can hide a
  node while the topology still shows its edge.  The regress suite
  `plexaridb_rls_store` runs each read both ways for each kind of role,
  logged in and switched to, and compares the rows;
  `test_a_tenants_read_has_the_sql_forms_rows` and
  `test_a_tenants_hop_is_answered_from_the_store`
  (`drivers/python/tests/test_bolt_auth.py`) do it for a Bolt session;
  `scripts/check-store-row-security.sh` holds the build's declines and
  the four readers to the judged forms.
- **Under the grant policies, a rule's sub-select is computed once per
  statement.**  The grant rules read the role's grants through
  sub-selects that read nothing of the row (the granted labels, the
  granted types, whether the role owns the table).  The store filter runs
  each such sub-select once, as the current role and under the
  statement's snapshot, through the rewriter, so views expand and row
  security applies inside it as in the SQL form; a grant or revoke made
  earlier in the same statement is seen as the SQL form sees it.  A
  topology rule reading only the relationship type is judged once per
  type.  The value is never kept past the statement.  A count of a label
  whose nodes each carry exactly that one label, as their type, is the
  store's tally of the label when the role holds it, and none when it
  does not (`plexaridb_rls_store_grants`, the label counts); a label that
  shares a node with another label is counted by the SQL form.  One difference
  remains: the sub-selects are computed before any row is read, so one
  that fails (it returns more than one row, or the role cannot read a
  table in it) raises an error even for a statement whose SQL form
  would read no row and so raise none.  `plexaridb_rls_store_grants`
  runs each read both ways for roles with every grant, some, none, a
  `NOINHERIT` member, `BYPASSRLS` and the owner, across `SET ROLE`, a
  revoke between statements and within one, a prepared statement, a held
  cursor, both policy families together and custom policies of each
  declined shape, and pins the early error; the fast-path differential
  (`scripts/ci/fastpath-diff.sh`) runs generated Cypher under the grant
  policies with the store filter on and off.
- **The store's SQL readers refuse** with "the graph store cannot answer
  under row security":
  - the `pdb_csr_*` primitives;
  - the walks (`pdb_friends_within`, `pdb_find_shortest_path`,
    `pdb_graph_store_bfs`);
  - properties by id (`pdb_node_props_read`, `pdb_edge_props_read`), and
    one key of a node's properties by id (`pdb_node_key`,
    `pdb_node_key_text`);
  - the label and value lookups (`pdb_label_nodes`, `pdb_node_has_label`,
    `pdb_store_node_lookup`);
  - the tallies (`pdb_store_label_counts` and its siblings).
- **A key read in SQL keeps its fast path, and reads only the row it
  scans.**  The planner rewrites `properties -> 'k'` and `->> 'k'` on
  `pdb_nodes` into `pdb_node_key_scan` / `pdb_node_key_scan_text`, which
  take a `pdb_scan_token`: a type SQL cannot make a value of (its input
  raises, it has no binary input, no cast, and its USAGE is withheld).
  So only the planner's call, with the id of the row its scan produced,
  reads; a call written in SQL can pass only NULL, and reads nothing.
  Only SELECT levels are rewritten: a data-modifying statement, one in a
  CTE included, reads the row as written, so row security's WITH CHECK
  sees the new value.  Before, `pdb_node_key(<id>, 'k')` read another
  tenant's property, and an UPDATE inside a CTE passed a WITH CHECK over a
  property by reading its old value from the store.  Pinned by
  `plexaridb_node_props`.
- **The store's write and maintenance functions are the owner's, for
  every role, policy or not** (`pdb_node_props_write`,
  `pdb_graph_store_delta_add`, `pdb_graph_store_build` and the rest).
  They are revoked from PUBLIC, and `pdb_grant_tenant_access` withholds
  every function withheld from PUBLIC.  A role writes through the tables,
  whose policies apply.
- **The graph algorithms take their SQL forms, but for `pdb_pagerank`,
  the connected components** (`pdb_connected_components`,
  `pdb_component_count`, `pdb_component_sizes`) **and label propagation**
  (`pdb_label_propagation_communities`, which answers a node the role
  cannot see, passed in its node list, as one that does not exist),
  **and betweenness and closeness centrality**
  (`pdb_betweenness_centrality`, whose sample is drawn over the nodes the
  role reads, as its SQL form draws it, and `pdb_closeness_centrality`)
  **and the triangle and clustering measures** (`pdb_node_triangle_count`,
  `pdb_clustering_coefficient`, `pdb_global_clustering_coefficient`)
  **and the cores** (`pdb_k_core`, `pdb_core_numbers`, in both
  directions), **and the other whole-graph algorithms that read the
  store** (`plexaridb_rls_store_algorithms` lists them).  They run on the store
  over the nodes and relationships the role's own policies admit, with
  the SQL form's answer, where the role may select every relation that
  form reads (`pdb_nodes`, `pdb_edges`); without one, that form answers
  and raises its error.  A write pending in the role's own transaction,
  or `row_security` off, also sends them to the SQL form
  (`plexaridb_rls_store`).
- **A label count and PageRank are judged per group, not per node.**  A
  base built while row security is enabled on `pdb_nodes` records each
  node's group: its exact labels and the exact value of its properties'
  `tenant_id` (or that it has none).  Where the role's node policies read
  nothing of a row but `node_labels` and `properties -> 'tenant_id'` or
  `->> 'tenant_id'` -- the tenant and label rules `pdb_enable_rls` writes
  are such -- the policies are evaluated once per group, on a row
  holding that group's labels and that one key, and a label count is the
  sum of the admitted groups that carry the label; only those groups are
  evaluated.  Any node written since the build (a property update
  included, committed by anyone or pending in the statement's own
  transaction), a store holding writes not yet merged into its base, a
  snapshot older than the base, a base
  built without row security, or a policy reading anything else sends the
  count to its SQL form (PageRank judges each node on its row instead).
  One thing is observable: the time of such a count grows with the
  number of groups in the whole store, so a role can estimate how many
  distinct (labels, tenant) combinations exist, not which.  Under an
  imported snapshot (`SET TRANSACTION SNAPSHOT`) the store judges whether
  its base is recent enough from the importing transaction's start, not
  from the snapshot's, so it may
  answer from a base newer than the imported snapshot: the count then
  reflects the caller's own newer view of its rows, as the unrestricted
  label tally already does.  On a standby every one of these reads takes
  its SQL form (TAP `013_streaming_replica`).  Pinned by
  `plexaridb_rls_store` and `plexaridb_rls_store_walks` (each read with
  `plexaridb.store_row_filter` on and off) and the isolation spec
  `rls_store_count_snapshot`; held by `scripts/check-store-row-security.sh`.
- **No table but the extension's own is on the graph access method.**
  `pdb_graph_am` serves the one store to `pdb_nodes`, `pdb_edges_topology`
  and `pdb_edge_payload` only, recognized by their OIDs in the extension's
  schema.  Any other table on it -- created by any role, superusers
  included, by `CREATE TABLE ... USING pdb_graph_am`, a TEMP table, a
  partition, `CREATE TABLE AS`, a materialized view,
  `default_table_access_method` or `ALTER TABLE ... SET ACCESS METHOD
  pdb_graph_am` -- is refused when it is created.  Before, any login role
  could create one in its own TEMP schema, on every PostgreSQL version,
  and read and write the whole graph through it, around the tables'
  grants, row security and triggers; a heap of the node table's columns
  read the store's node properties too.  A table of the extension's
  name in another schema (through `search_path`) is not one of its
  tables.  The extension installs only into a schema of its installing
  role's or a superuser's.

Owners, superusers and roles with `BYPASSRLS` keep the store paths, and
so does every role while no policy is enabled on those tables.  A
restricted role's Cypher reads run the SQL forms, apart from the four
reads above, so they are slower than the owner's on the same query.  The regress suite `plexaridb_tenant_isolation`
pins each of these against the SQL answer under the same policies.

### A policy on `pdb_nodes` alone

A policy on `pdb_nodes`, with none on `pdb_edges_topology`, hides nodes
and leaves their relationships in place.  It constrains neither reads of
`pdb_edges_topology` itself -- a restricted role still sees the
relationships of a node hidden from it, with that node's id at one end --
nor writes through `pdb_edges`: an `INSERT` or `UPDATE` reaches a
relationship with a hidden end, and its `RETURNING` names the hidden
node.  Use `pdb_enable_rls`, whose endpoint policy on
`pdb_edges_topology` admits a relationship only while both its ends are
visible, for reads and writes alike.

The engine's own relationship reads apply that rule whether or not the
endpoint policy is installed: the algorithms and Cypher reads that take
the graph's relationships through its scope helpers admit a relationship
for a caller row security restricts on `pdb_nodes` (or on a topology
graph's source) only when both its ends are nodes that caller can read,
so their answers name and count only visible nodes.  For a caller no
policy restricts, the check stops at a guard evaluated once each time
the query runs, asks about no end, and leaves the read's parallel plan in
place.  Functions whose body is
SQL or PL/pgSQL and reads the relationship tables directly, such as
`pdb_graph_density`, do not apply it yet.  Under row security on
`pdb_nodes` the algorithms refuse a role that cannot read `pdb_nodes`.
A role that should see some properties masked cannot hold SELECT on
`pdb_nodes`, since it would read them there unmasked: it reads through
the enterprise masking view only, and not through Cypher or the
algorithms.  Pinned by `plexaridb_rls_node_only` (each answer
under a node-only policy against the endpoint policy's, the roles and
states, the graph shapes, and the writes above); held by
`scripts/check-scope-edge-ends.sh`.

---

## Writes under a tenant

While `plexaridb.tenant_id` is set to a tenant T, a node written in the
session is T's, on every path that writes one: Cypher `CREATE`, `MERGE`,
`SET`, `REMOVE` and `DELETE`, SQL `INSERT`, `UPDATE` and `DELETE`,
`pdb_create_node`, batch import, APOC's writers
and an algorithm's write-back.  One trigger on `pdb_nodes`, which fires
before every other, does it for every role, row security or not:

- **A node without `tenant_id` gets T.**  `CREATE` and `MERGE` return the
  stored node, so `RETURN n` shows the stamp.  Row security's `WITH
  CHECK` runs after the trigger, so a tenant role's untagged write passes
  its policies.
- **T is kept; any other value is refused:** another tenant's, a
  non-string, JSON `null`.  Properties that are not a JSON object are
  refused.
- **`SET n.tenant_id` to another tenant is refused.**  `REMOVE
  n.tenant_id`, `SET n.tenant_id = null` and `SET n = {...}` without the
  key keep T.
- **Only T's nodes can be updated or deleted,** on every path: an
  `UPDATE` or `DELETE` of another tenant's node or of an untagged one is
  refused, by id, through a batch import's upsert, or by
  an algorithm writing back over a projection that holds such nodes.
  Untagged nodes written before a tenant was set stay invisible and
  read-only to every tenant; nothing backfills them.
- **A session without a tenant is not touched.**

**Relationships are the tenant's by their endpoints.**  Under T no write
on the relationship tables -- `pdb_create_edge`, the `pdb_edges` view
(what APOC and batch import write through), Cypher, `COPY` -- may
create, change or delete a relationship unless both its endpoints exist
and carry T's `tenant_id`.  The statement is refused and rolls back:
- a relationship between another tenant's nodes, or from the tenant's
  node to another tenant's or to an untagged one;
- a change to another tenant's relationship, its properties included, or
  its delete;
- `DETACH DELETE` of the tenant's node while a relationship joins it to
  another tenant's node, and `apoc.refactor.cloneNodes` or a graph
  membership change that would touch such a relationship;
- an endpoint that does not exist by the end of the statement, keys
  deferred or not.

A relationship's properties need no `tenant_id`; one that names another
tenant is refused.  A role under row security is held to the same rule by
the policies, which read a relationship by its endpoints.

The store backs the triggers up: with them bypassed (disabled, or replica
mode), a node written under T without T's `tenant_id`, or a relationship
whose properties name another tenant, is refused when it reaches the
store.  A relationship's properties written before the relationship
itself must belong to a relationship the same transaction creates: the
store refuses them at commit otherwise.

A rule cannot route a write around these triggers: an `INSTEAD` rule on a
graph table would send the row elsewhere, past the tenant's stamp and
check, while Cypher reported it written.  `CREATE RULE` on any table the
extension writes through a statement in `WITH` is refused when the rule is
created, replica mode or not, and a write that finds one anyway fails
naming it (`plexaridb_create_endpoints`).

**Relationships that already cross tenants** stay as they are, and only a
session without a tenant can change or remove them.  This query, run
without a tenant, lists them:

```sql
SELECT t.edge_id, t.from_node, t.to_node
  FROM pdb_edges_topology t
  JOIN pdb_nodes f ON f.node_id = t.from_node
  JOIN pdb_nodes o ON o.node_id = t.to_node
 WHERE f.properties->'tenant_id' IS DISTINCT FROM o.properties->'tenant_id';
```

**The owner's bulk tools refuse to run under a tenant,** since they write
graph rows around the trigger: the store's property, delta and segment
writers (`pdb_node_props_write`, `pdb_graph_store_delta_add`,
`pdb_graph_store_segment_plant` and their siblings), mapped graph
registration and sync (`pdb_mapped_graph_create`,
`pdb_mapped_graph_sync_nodes`, `pdb_mapped_graph_sync_edges`), and
the bulk loaders' staging table (`pdb_nodes_staging`).  Mapped
registration's bulk copy also refuses under row security and checks the
caller's `INSERT` privilege on the node table; `SET
plexaridb.use_bulk_copy = off` registers through the tables instead.

**Named-graph membership is judged by what it names.**  A graph belongs
to no tenant: under T, a membership row may name only T's node, or a
relationship whose endpoints are T's.  Every write to `pdb_node_graphs`
and `pdb_edge_scope` is checked, on every path: `pdb_add_node_to_graph`
and `pdb_remove_node_from_graph` (by name and by id), the in-graph create
and delete functions, `pdb_purge_node` and `pdb_purge_edge`, the APOC
graph deletes, Cypher, and raw `INSERT`, `UPDATE`, `DELETE`, `MERGE` and
`COPY`.  The statement is refused (`42501`) and rolls back when:
- a row names another tenant's node or an untagged one, or a relationship
  with an endpoint that is not T's.  Adding T's node to a graph sweeps in
  its relationships there, so a relationship that crosses to another
  tenant refuses the whole call, and so does removing it;
- a new row names a node or relationship that does not exist, or a null
  id;
- a removed row names a node or relationship that is gone, unless this
  transaction deleted it as T's (the cascade after T's own delete).  A
  delete rolled back to a savepoint does not count.

Under T, these are refused too, since they would reach every tenant's
rows:
- `TRUNCATE` of the node, relationship, membership, embedding and
  full-text tables.  The graph store's part of a `TRUNCATE` cannot be
  rolled back, so it is refused before anything is emptied;
- every write of the graph catalog `pdb_graphs`: `pdb_create_graph`,
  `pdb_drop_graph`, `pdb_create_temp_graph`, Cypher's `CREATE` and `DROP
  DATABASE`, and raw DML;
- the owner's membership tools (`pdb_membership_migrate`,
  `pdb_scope_backfill`, `pdb_graph_bulk_load`) and `pdb_graph_store_build`.

The same holds under a user with user isolation on (see below).  Create
and drop graphs in a session without a tenant or a user.

Node ids are global across tenants: a write under an id another tenant's
node holds is refused, which shows that the id is taken.  (Property
uniqueness constraints are not available on the store-backed tables.)

`test/sql/plexaridb_tenant_isolation.sql`,
`test/isolation/specs/payload_deferred_owner.spec`
and `test/isolation/specs/membership_tenant_race.spec` pin each of these;
`scripts/check-tenant-stamp.sh` holds the node trigger first, the
relationship guard on every command of both relationship tables, the
membership guard on every command of both membership tables, the
`TRUNCATE` and catalog guards, and every write path behind them.

The membership guard is a statement trigger with transition tables, so
PostgreSQL captures every row a membership statement writes even when no
tenant is set; under a tenant each row's node is read once per statement.

### Writes under a user (user isolation)

`pdb_enable_user_isolation()` gives each user of a shared graph her own
nodes, by `creator_id`, under `plexaridb.current_user_id`.  A user reads
her own nodes, shared ones (`shared` is `"true"`) and unowned ones (no
`creator_id`), and writes only her own.  The trigger it installs,
`aa_pdb_node_user_guard`, applies the tenant guard's rules to
`creator_id`, for every role, row security or not, the owner and a
superuser included:

- **A node without `creator_id` gets the user;** the user's own is kept;
  another user's, or a value that is not a string, is refused (`42501`).
  A stripped `creator_id` comes back.
- **Only the user's own node can be updated or deleted.**  An unowned
  node is read-only to users; a session with no user assigns creators.
  An `UPDATE` or `DELETE` of a node the user can see but does not own
  raises (the trigger refuses it), for every role, so a Cypher `SET` or
  `DETACH DELETE` over another user's shared node fails rather than
  reporting success; a node she cannot see is never matched.
- **The owner's tools above refuse to run under a user,** as under a
  tenant, and so do `TRUNCATE` of the graph tables and every write of the
  graph catalog.
- **Named-graph membership is the user's:** a membership row may name
  only her own node, or a relationship whose `creator_id` is hers
  (`pdb_membership_user_guard`, on every command of both membership
  tables, for every role).  Adding or removing another user's node or
  relationship raises; it is not filtered to nothing.
- **`add_trigger := false` is refused:** the stamping is part of the
  isolation.

A relationship is visible to a user when its properties name her as
`creator_id`, name no creator, or are shared, and she changes only her
own; its policies read the creator through `pdb_edge_creator_admits` and
`pdb_edge_creator_owns`, which read the properties from the store and
answer only about the session's user (false from the first says only
that another user owns the relationship); each raises unless
`pdb_edge_payload` is the store's table, rather than answer from a store
that does not hold the rows.  With `pdb_enable_rls` as well,
a relationship is also hidden while either endpoint is, so one to another
user's private node is hidden.

**Relationships a user writes are hers,** by the same rules, for every
role:
- Properties written without `creator_id` get the user's
  (`aa_pdb_payload_user_guard`); hers are kept; another user's, or a
  value that is not a string, is refused.  A relationship written with no
  properties gets `{"creator_id": user}` at the end of the statement
  (`ab_pdb_edge_user_stamp`).  So does one created through Cypher, the edge
  view or `pdb_create_edge`.
- Only the relationship's creator updates or deletes it
  (`aa_pdb_edge_user_guard`, which reads the creator from the store): an
  update or delete of another's, shared or not, or of an unowned one,
  raises -- through SQL, the edge view, Cypher `SET` or `DELETE`, and a
  `DETACH DELETE` that would remove one.
- A relationship with no `creator_id` is read-only to users: its
  properties are not inserted under a user (that would claim it).
- A relationship's properties are replaced, not deleted, under a user:
  they carry its `creator_id`.  Emptying them (`SET r = {}`, `REMOVE`, the
  edge view) keeps the creator; deleting the relationship takes them with
  it.

**User isolation and `pdb_enable_rls` side by side.**  Each creates and
drops only its own policies; user isolation's base policies are
`pdb_node_user_base` and `pdb_edge_user_base`, `pdb_enable_rls`'s are
`pdb_node_default_policy` and `pdb_edge_default_policy`.  Each ends by
settling row security from the policies that remain: a graph table that
any policy is left on keeps row security on and forced; one with none
has it off.  So switching one off leaves the other enforced, in either
order.  The embedding and membership tables, whose policies follow their
node or relationship, are never switched off, only forced with it.

The enterprise label and relationship grants (`pdb_enable_graph_rls`,
`plexaridb_enterprise`) are a third feature on the same tables, of the
same shape: a permissive base (`pdb_graph_grant_base`) and RESTRICTIVE
rules per command (`pdb_node_acl_*`, `pdb_edge_acl_*`).  No feature's
restriction is a permissive policy, so none widens another's: with any
set of the three on, in either order, a role reads and writes only what
every enabled feature admits, and switching one off leaves the others
enforced.

- While the grants are on, every role but the owner of `pdb_nodes` (and
  its members) needs a grant: a label or a relationship type with no
  grant is invisible to it.
- A rule reads the role's grants through role membership with USAGE (a
  `NOINHERIT` member has to `SET ROLE`); a grant to `public` matches no
  role.  Each command needs its own grant: a SELECT grant reads a
  relationship's properties but cannot update or delete them.
- A grant or a revoke changes no policy and takes no lock on the graph
  tables: it takes effect at the next snapshot, so a `REPEATABLE READ`
  transaction that began before a revoke keeps the grant until it ends.
- A relationship needs its type granted and both its ends readable, for
  each command: a granted type does not show, update, delete or create a
  relationship that touches a node the role holds no label grant on
  (`pdb_edge_acl_endpoint_*`, the rule `pdb_enable_rls` writes for its
  own node policies).
- **A tenant can be a label.**  With each tenant's nodes carrying a
  tenant label (`:TenantAcme`) and each tenant role granted only its own
  label and the relationship types it uses, a role reads only its
  tenant's nodes and the relationships between them; a relationship to
  another tenant's node is hidden by the endpoint rule.  This is the
  fast form of tenancy under the grants: its reads use the graph store,
  as the tenant policies' do (`plexaridb_rls_store_grants`, the
  label-as-tenant section, compares each read with the SQL form and
  shows it served from the store).
- The rules depend on the extension's grant views, so
  `DROP EXTENSION plexaridb_enterprise` is refused while the grants are
  on (it does not leave the tables open); switch them off first.

`test/sql/plexaridb_tenant_isolation.sql` (the user isolation section),
the last section of `test/sql/plexaridb_rbac.sql` (the grant feature),
`test/isolation/specs/rls_settle_snapshot.spec` and
`test/isolation/specs/rbac_rls_isolation.spec` (the revoke and a
`REPEATABLE READ` snapshot) pin these;
`scripts/check-rls-features.sh` holds row security to the settle step and
each feature to its own policies, and `scripts/check-tenant-stamp.sh`
holds the user trigger.

---

## The engine's scoping settings

`plexaridb.tenant_id`, `allowed_labels`, `allowed_edge_types`,
`acl_node_predicate`, `acl_edge_predicate` and `acl_traversal_mode`
restrict what a Cypher statement reads
and writes, and `plexaridb.allowed_operations` what it may write.  The
engine applies them itself, for every role, row security or not.  They
are the only isolation for a role that bypasses row security (an owner,
a superuser, a `BYPASSRLS` role, such as a middleware's pooled role).
The ACL predicates and the traversal mode exist only in the engine: no
policy covers them.
With both `tenant_id` and `acl_node_predicate` set, a node must satisfy
both: the custom predicate is added to the tenant's, never in its place.

**The boundary.** The settings isolate the Cypher text run
under them, on every path a statement's reads and writes take. Every SQL
read and write of the graph renders the session's scope through one
builder. A path that cannot apply it declines to one that does while any
setting is set: the store-backed tiers, the native chains, the count
store, the vector search's top k. The graph store's own readers refuse
inside such a statement, as they do under row security. The SQL a
statement reaches by name (a procedure `CALL`, an `apoc.*` function,
`pdb_sql(...)`) is held to a short list while any setting is set, and in
every other restricted session (see [The restricted
session](#the-restricted-session) below).

**What a statement sees.**
- **A node:** its labels overlap `allowed_labels`, and the node predicate
  (the tenant's, and `acl_node_predicate`) holds for it.
- **A relationship:** its type is in `allowed_edge_types`,
  `acl_edge_predicate` holds for it, and both its endpoints are nodes the
  statement sees. A count of relationships under a tenant counts the
  relationships between the tenant's nodes.
- **Under row security** the policies decide a relationship as the
  engine does, by its endpoints (each read as the role reads nodes: the
  tenant, the labels, the role backstop, user isolation), and its type;
  its properties follow it.  A tenant role's `pdb_edges` and the engine's
  `MATCH ()-[r]->()` under the same settings return the same
  relationships, pinned by `plexaridb_tenant_isolation`.  Every reader the
  policies apply to pays two node probes per relationship, an unscoped
  one included.

**Writes.**
- A write by an id the statement cannot see writes nothing: a row can
  carry a map with an `_id` it was given, and `SET`, `REMOVE`, `DELETE`
  and `DETACH DELETE` of such a value leave the row as it was.
- A relationship created or merged to such an id is refused.
- Under `tenant_id` alone, a `MERGE` that creates a node gives it the
  tenant's `tenant_id` (see "Writes under a tenant"), so the node is in
  the scope.
- **A write does not leave a node or relationship outside the label or
  type list** (`allowed_labels`, `allowed_edge_types`). Each of these is
  refused with SQLSTATE `42501`:
  - a `CREATE`, or the create branch of a `MERGE`, of a node with no
    allowed label, a label-less node included;
  - a `CREATE` or `MERGE` of a relationship whose type is not allowed,
    before any lock;
  - a `REMOVE` of labels that leaves a node with no allowed label.
  The labels and type are the pattern's, and are checked before the
  write. A `MERGE` matches first: a pattern naming a hidden label still
  matches a node that also carries an allowed one, and a label-less
  pattern still matches a visible node. `WHEN` arms and
  `CALL ... IN TRANSACTIONS` bodies write through the same steps. Under `ON ERROR FAIL`, the refusal fails the call.
- **A write does not leave a node or relationship outside the predicates
  or the statement's graph.** What a write clause wrote -- the nodes and
  relationships a `CREATE`, `MERGE`, `SET` or `REMOVE` created or
  changed -- is read back where the clause ends:
  - under `acl_node_predicate` (with the tenant's) and
    `acl_edge_predicate`: a row they hide fails the statement with
    `42501`, and nothing it wrote stays. A predicate that yields null
    (a missing property) hides its row, as in every read;
  - under a named graph, a relationship it created must be a member of
    the graph: one to an endpoint outside it (a forged `_id`) fails with
    `42501`. In a single-graph catalog every relationship is in the
    default graph and the check is skipped, unless row security
    restricts the caller.

  A clause ends at its own end, after each `CREATE` of a long chain, at
  the end of a `FOREACH` or a `CALL` body, and at the end of each
  `IN TRANSACTIONS` batch, inside it: the refusal rolls the batch back
  and surfaces as itself under every `ON ERROR` mode. A `MERGE`'s
  `ON CREATE` actions reach the row the clause just created whatever the
  predicates say, so `ON CREATE SET` can bring it into the scope (the
  result is then read back); on any other variable they stay filtered.
- **`DETACH DELETE` is refused when the node has a relationship the
  statement cannot see** (a hidden type, a hidden far endpoint, the edge
  predicate). It fails with `42501`, naming neither the relationship
  nor its type; an administrator must remove that relationship first.
  A plain `DELETE` of a node with relationships is refused as before
  (`23503`). A node whose relationships are all visible goes, with
  them. Under `tenant_id`, a relationship to another tenant's node is
  one the statement cannot see (see "Writes under a tenant").

  A role that row security confines, where the policies rather than the
  scoping settings hide the relationship, gets the same `42501`, through
  Cypher's `FOREACH`, `CALL` subqueries and `IN TRANSACTIONS` as well.
  That happens when the hidden relationship is still a member of the
  statement's graph, or when the node's row would go while the
  relationship still names it. The check reads what
  the policies hide, so it answers only a role that holds `DELETE` on
  `pdb_nodes`. Nothing is deleted (the `w654_` cases in
  `plexaridb_tenant_isolation`, and `test_bolt_auth.py` over Bolt).
  Not covered:
  - a role with `DELETE` on `pdb_nodes` whose own `DELETE` policy
    filters the node's row out still gets the refusal, so it learns that
    a hidden relationship exists, as a role allowed the delete would;
  - a role holding the table owner's privileges, under `FORCE ROW LEVEL
    SECURITY`, gets the store's `23503`, which names the node;
  - `pdb_delete_node_in_graph` is not a Cypher delete, and it also gets
    the store's `23503`.
  - a relationship another transaction commits between the graph check
    and the node's removal, while another graph keeps the node's row, is
    not seen: it stays in the statement's graph with an end that has left.
    When the node's row goes instead, the store refuses it as above.

**Where they apply.** Every way a Cypher statement runs:
- `pdb_cypher` and its `PROFILE` prefix;
- `pdb_cypher_bolt` (Bolt);
- `pdb_cypher_profile`;
- PGQ, which runs through `pdb_cypher`.

`EXPLAIN` and `pdb_cypher_explain` plan without
executing. Pinned by `plexaridb_tenant_isolation` (each entry point
under each setting, reads and writes, under row security with a
`BYPASSRLS` role and a tenant role).

**The traversal audit (`acl_traversal_mode`).** With `acl_node_predicate`,
`acl_edge_predicate` or `tenant_id` set, every step a pattern takes is
audited from the nodes the pattern starts at, before any search:
- the steps, and where each starts:
  - a variable-length walk, from its start;
  - a single hop, or a chain of fixed hops of one pattern, as one walk
    from the nodes the plan expands first;
  - an `EXISTS`, `COUNT` or pattern-predicate body, and a pattern
    comprehension, from the nodes the outer row binds;
  - a `NOT` pattern, from the nodes it is asked of, whether it runs as a
    filter or is pushed into the scan or the hop before it.
- what it counts: the relationships a step would take from what the
  statement can see that a predicate hides -- the edge predicate, or the
  node predicate on the far end. Each counts once per statement.
- how it matches: by each step's direction and type list only, never by a
  node's label, a property map or `WHERE`, so the count says nothing about
  a hidden row's properties, and where the planner places a filter never
  changes it: a chain of fixed hops counts what the same walk written
  variable-length counts. A row that `allowed_labels` or
  `allowed_edge_types` hides is neither walked nor counted. A start the
  statement cannot see is not audited.
- not steps, and not audited:
  - a node scan or an id lookup: a hidden node is not matched, under every
    mode, and `error` does not refuse it;
  - a relationship or a list of them bound before its step;
  - a procedure or a function that walks the graph itself (the APOC path
    expanders, `apoc.node.degree`, the algorithms, the `shortestPath(a, b)`
    function);
  - a path of a subquery body that no bound node reaches;
  - `MERGE`'s match: under a scope a hidden relationship is absent to the
    statement, so `MERGE` creating a visible one is the scoped answer.
- `block` reports the count in a NOTICE. NOTICEs reach SQL clients only,
  not Bolt. Past `plexaridb.cypher_max_visited_nodes` the count is
  a lower bound ("at least N").
- `error` refuses the statement (`42501`) at the shallowest such step,
  naming its depth only. Past the visited limit it refuses as well.
- The audit is advisory: the isolation is the filtering, which applies to
  every step. Under `tenant_id`, a session in `block` mode learns how many
  of its patterns' relationships lead to another tenant's nodes: a count
  of cross-tenant adjacency, inherent to the mode, which the operator
  chooses (the setting is locked against a tenant).

Pinned by `plexaridb_tenant_isolation` (each step kind under `block` and
`error`) and `scripts/check-acl-audit.sh`.

**A setting that does not parse is refused, not ignored.** Each of these
raises an error on the first statement:
- an empty entry in `allowed_labels` or `allowed_edge_types` (`'A,'`, `','`);
- an unknown entry in `allowed_operations`, or a value with no entry;
- a traversal mode other than `filter`, `block` or `error`.

The row-security policies read the label, type and operations lists
through the engine's own parsers (`pdb_scope_names`,
`pdb_scope_operations`). A value means the same in both:
`'A, B'` is A and B, and a malformed value raises under row security as
it does in Cypher. Pinned by `plexaridb_tenant_isolation` (the parity
matrix, and a generic prepared plan that follows `SET LOCAL`).

**Upgrading row security.** The policies are created by
`pdb_enable_rls`, so a database whose policies predate this release (the
scope parsers, or a relationship read by its own `tenant_id`) keeps the
old ones until an operator re-runs `pdb_enable_rls` with the same
arguments.  The relationships' policies may not read their properties
(those follow the relationship, so the two would recurse): `pdb_enable_rls`
refuses to run while such a policy is installed, and names it.  User
isolation installed by an earlier release has one; run
`pdb_enable_user_isolation()` again first.  `pdb_enable_rls` re-creates
only its own policies: user isolation's, under names of their own, stay as
they are, and row security stays on (see "Writes under a user").  The
write rule is restrictive per command, so it holds when user isolation is
installed after it.

**`allowed_operations`** lists `all`, `write`, `read`, `create`,
`delete`, `merge`, `set` and `remove`, in any case, separated by commas,
semicolons or spaces.
- Reading is always allowed; `read` adds nothing to that.
- A statement with a write the list does not name is refused:
  `'read,create'` refuses a SET.
- Every part of the statement is checked: both arms of `WHEN ... ELSE`, a
  `FOREACH` body, a `MERGE`'s `ON CREATE` and `ON MATCH` (which need
  `set`), a `CALL { ... }` subquery, and a `COLLECT { ... }` subquery body.
- These need every write operation (`write` or `all`):
  - index, constraint, database and procedure DDL;
  - `TERMINATE TRANSACTIONS` and `ANALYZE GRAPH`;
  - a `CALL` of any procedure except the catalog procedures the engine
    answers itself (`db.labels`, `db.indexes`, `pdb.procedures` and the
    like). A procedure may write.
- `LOAD CSV` and `LOAD JSONL` read. They open a file on the database
  server, so the role needs the privileges of `pg_read_server_files`, as
  `COPY FROM` a file does: a role without them is refused before any file
  is opened, whatever this setting says. Under any scoping setting a
  `LOAD` of a server file is refused whatever the role, a superuser
  included: the statement is a tenant's text. Both are pinned in
  `plexaridb_cypher_hardening`.
- A plan node of a kind the check does not classify needs `all`.

**Functions in expressions are checked too.** A function call anywhere
in an expression is classified before it runs. That covers `RETURN`,
`WITH`, `WHERE`, `ORDER BY`, `SET`'s right-hand side, a `CASE` or `WHEN`
arm, a comprehension, a subquery body and a user-defined function's
body.
- The APOC write families need their operation:
  - `apoc.create.node`, `apoc.create.relationship` and
    `apoc.nodes.link` need `create`;
  - `apoc.merge.*` needs `merge` and `set`: it sets its on-match
    properties, as a `MERGE`'s `ON MATCH SET` does;
  - `apoc.nodes.delete` needs `delete`;
  - `apoc.create.setProperty`, `addLabels` and `setLabels`,
    `apoc.atomic.*` and `apoc.refactor.normalizeAsBoolean` need `set`;
  - `apoc.refactor.rename.nodeProperty` and `rename.typeProperty` need
    `set` and `remove`: the old key goes;
  - `apoc.create.removeProperties` and `removeLabels` need `remove`.
- `apoc.periodic.*` and `apoc.do.*` run SQL text, so they need every
  write operation. So do the other refactors (labels, types, structure).
- `apoc.cypher.*` and `apoc.case` run Cypher, and that Cypher is checked
  as a statement of its own. `apoc.cypher.runMany` swallows a statement's
  error (it answers no row), except a privilege refusal, a cancel or a
  serialization failure or deadlock, which ends the call with its own
  SQLSTATE; a refused write writes nothing.
- Any other function is classified by its catalog entry:
  - an `IMMUTABLE` or `STABLE` one reads;
  - a `VOLATILE` one reads only if it is on the reviewed read-only list
    (uuid, random, current time and the like); otherwise it needs every
    write operation;
  - a C function the policy has not reviewed needs every write
    operation.
- An `apoc.*` name is resolved only among the functions in the
  extension's schema. A function of that name in another schema is
  never called, and a name that is not an identifier is an unknown
  function.
- `pdb_sql(...)` text runs as SQL.  The setting is a scope setting, so
  the text is held to the restricted session's policy ("`pdb_sql` text"
  below), which admits only text that writes nothing.

`test/sql/plexaridb_tenant_isolation.sql` shows each family under
`read`, under its own operation, under another operation and under
`write`, with nothing written where a call is refused.
`scripts/check-function-policy.sh` holds every expression path to the
policy. `scripts/check-function-volatility.sh` checks that the
volatility labels the policy trusts are honest.

`allowed_operations` limits what a statement may do, not what the role
may do. SQL that the role runs directly, and a function a statement
calls under a setting that allows it, run with the role's own
privileges. So the extension withholds the functions that run their
caller's SQL text from PUBLIC (step 2), and row security governs the
tables. `pdb_grant_tenant_access` grants no function, so a revoke from
PUBLIC binds every tenant at once.

**The custom predicates are trusted SQL.** `acl_node_predicate` and
`acl_edge_predicate` are raw SQL that only a superuser sets. The engine
puts each inside parentheses and adds it to every read and write of the
graph, ANDed with the tenant's predicate. It refuses a predicate that
would not stay inside those parentheses:
- an unbalanced parenthesis;
- a comment or a semicolon outside a literal;
- an unterminated string, quoted identifier or dollar quote.

This guards the parentheses, not the SQL: the predicate is otherwise run
as given, with the session's privileges.

**A predicate names the row's columns, unqualified.**
- A node predicate names the columns of `pdb_nodes`; an edge predicate,
  those of `pdb_edges` (`properties`, `edge_type`, `from_node`, ...).
- The engine evaluates it over the row itself. It is checked once per
  scope by preparing it against its relation: a column the relation lacks,
  or a qualified name (`n.properties`), is refused with the statement
  rather than resolving to another table's column.

**Pooled connections.** A pooled connection may set the scope per
request (`SET LOCAL plexaridb.tenant_id = ...`), or switch roles
(`SET ROLE`, as the Bolt server's pool does). The session's plan caches
are keyed on the scope and on the effective role, so a request is never
served a plan prepared under another tenant's settings or another role.

### The restricted session

A session is **restricted** when any of these holds:
- a scope setting is away from its default (the eight below, including
  `current_user_id` alone, an `acl_traversal_mode` alone or an
  `allowed_operations` list);
- row security confines the role on a graph table (`pdb_nodes`,
  `pdb_edges_topology`, `pdb_edge_payload`) -- not through `FORCE` on
  the tables' owner, and whatever `row_security` says: a tenant that
  sets it `off` stays restricted.  A superuser and a `BYPASSRLS` role
  are never confined;
- the session runs under a switched identity: a `SET ROLE` (or `SET
  LOCAL ROLE`) is in effect, or the session user differs from the
  authenticated one (`SET SESSION AUTHORIZATION`).

The first two make the session **confined**: its data is a tenant's.

In a restricted session:
- `CALL` and the `apoc.*` bridge run only what the list below admits; no
  `pg_catalog` function (`set_config`, `pg_terminate_backend`, ...) is
  found.  A user procedure is refused without its catalog being read,
  so a tenant role's `CALL` of a function the list admits works without
  any grant on `pdb_user_procedures`;
- the SQL-text functions are refused, and `pdb_sql(...)` text is checked
  ("`pdb_sql` text" below);
- the administrative commands that write a catalog every tenant shares or
  reach another session are refused: `CREATE`/`DROP DATABASE`,
  `CREATE`/`DROP PROCEDURE`, `CREATE`/`DROP CONSTRAINT`, `CREATE`/`DROP
  INDEX`, `TERMINATE TRANSACTIONS` and `ANALYZE GRAPH`.  Run them as a
  superuser or a `BYPASSRLS` role with no scope setting and no switched
  identity.  A table owner under its own forced row security keeps them;
- `SHOW TRANSACTIONS` lists the session's own backend alone;
- `SHOW DATABASES` lists the default graph and each named graph that
  holds a node the session sees; a graph with no node the session sees
  is not listed, empty graphs included;
- `USE <graph>` runs, and what the session sees in the graph is decided
  by the scope and row security as anywhere.  An unknown graph name
  raises `DatabaseNotFound`, so graph names are visible to every tenant;
- user-defined Cypher functions run: the body is looked up by its exact
  name as the registry's owner and evaluated as the caller, under the
  caller's scope.  The bodies table is not readable by a tenant role.

In a confined session, `LOAD CSV` and `LOAD JSONL` of a server file are
refused whatever the role.  A bare `SET ROLE` does not confine: the role
loads only with its own `pg_read_server_files` grant.

Pinned by `plexaridb_tenant_isolation` (every admin command and every
`CALL set_config` route under a scope, the role backstop, `SET ROLE` and
`SET LOCAL ROLE`), `test/tap/t/028_restricted_session.pl` (a direct
login confined by row security alone, `row_security = off`, and the
forced owner), and `drivers/python/tests/test_bolt_auth.py` (a session
under a mapped role cannot `CALL set_config` back to the pool login).  `scripts/check-restricted-session.sh`
holds every route to the one predicate and every plan node to a
classification.

**Cypher's SQL surface in a restricted session.** A procedure `CALL` and
an `apoc.*` function in an expression run only:
- the built-in procedures the engine answers itself (`db.labels`,
  `db.relationshipTypes`, `db.propertyKeys`, `db.schema.visualization`,
  `db.indexes`, `pdb.procedures` and the like), as before;
- nested Cypher: `apoc.cypher.*`, `apoc.case`, `pdb.cypher` and
  `pdb.graph_table`. The nested statement runs under the same
  settings and is checked again;
- `apoc.node.degree`, `apoc.node.degree.in` and `apoc.node.degree.out`
  (each with an optional relationship-type argument), `apoc.rel.startNode`,
  `apoc.rel.endNode` and `apoc.node.labels`. The engine answers these
  itself, over the rows the statement sees, with or without a scope;
- the apoc functions computed from their arguments alone (`apoc.coll.*`,
  `apoc.text.*`, `apoc.map.*`, the conversions and the like). Each is on
  a reviewed list: `IMMUTABLE`, not `SECURITY DEFINER`, reading no table;
- by `CALL` alone, with no engine scope setting in force and `SELECT` on
  `pdb_nodes`, `pdb_edges_topology` and `pdb_edge_payload`, eight graph
  readers that read as the caller, so row security confines them as it
  does their SQL call: `pdb.betweenness_centrality`,
  `pdb.closeness_centrality`, `pdb.clustering_coefficient`,
  `pdb.connected_components`, `pdb.global_clustering_coefficient`,
  `pdb.node_triangle_count`, `pdb.triangle_count` and
  `pdb.triangle_count_typed` (`scripts/check-restricted-procedures.sh`;
  `plexaridb_tenant_isolation` and TAP 028 compare each with its SQL call
  for two tenants).

Everything else is refused before it reads anything, with an error that
names the function:
- the apoc functions that read the graph without the scope: the meta
  functions (`apoc.meta.*`; use `db.schema.visualization()` and
  `db.labels()`), the neighbour and path helpers, `apoc.rel.type`, and the
  writers (`apoc.create.*`, `apoc.merge.*`, `apoc.refactor.*`; write with
  `CREATE`, `MERGE` and `SET`);
- the other graph algorithm procedures (`pdb.pagerank` and the rest), and
  the eight readers above under an engine scope setting, which SQL does
  not apply;
- the explicit vector search (`pdb.vector_search_cypher` and the SQL
  searches). Rank in the statement instead:
  `ORDER BY cosineSimilarity(n.embedding, $q) DESC LIMIT k` reads under
  the scope;
- the functions that run SQL text (`apoc.periodic.*`, `apoc.do.*`). They
  also refuse at their own entry in a restricted session, however they
  are reached;
- `pdb_sql(...)` text its policy refuses ("`pdb_sql` text" below);
- `LOAD CSV` and `LOAD JSONL` of a server file, whatever the role (in a
  confined session);
- user procedures (`CREATE PROCEDURE`): they answer rows stored with the
  declaration, which no scope reaches;
- any other function, the store's readers by id (`pdb_node_key`) among
  them.

A `CALL` in a restricted session names its function in the extension's
schema, so `pg_catalog`'s functions (`ts_stat`, `query_to_xml`,
`set_config`) are not found. The same holds under an `allowed_operations` without every write,
where a `CALL` of anything but a built-in procedure is refused first.

Pinned by `plexaridb_tenant_isolation`: each admitted form against the
trimmed-graph answer under every setting, as a superuser and as a tenant
role, and each refused form under every setting.
`scripts/check-cypher-sql-scope.sh` holds the list to the extension's SQL
(each entry pure, each nested entry reaching `pdb_cypher`), and every
`CALL` site, the bridge, `pdb_sql` and the SQL-text functions to the
check.

**Settings through `CALL`.** In an unrestricted session (no scope
setting, no row security confining the role, no switched identity),
`CALL set_config(...)` keeps working. A scope setting is refused
there as on every other route, unless the role may set it: a superuser,
or a role granted `SET` on it. While any of the eight scope settings is
away from its default -- `current_user_id` alone, an
`acl_traversal_mode` alone or an `allowed_operations` list included --
no statement reaches `set_config`, even one the granted middleware runs.
So the pooled middleware role (granted `SET`, and not the extension's
owner) may `SET LOCAL` the tenant for each request, and the request's
Cypher cannot change it (pinned in `plexaridb_errors`).

**`pdb_sql` text.** The text of `pdb_sql(...)` runs as SQL inside the
engine's statement, as the session's role.  In every session it must be
one `SELECT` (no `;`, no `SELECT INTO`), which cannot leave the
parentheses the engine puts it in.  In a restricted session it is
analysed and rewritten first, and admitted only when everything it
reaches, view bodies, aggregate support functions and row-security policy
expressions included, passes:
- **Functions:** built-in, PlexariDB's own reviewed to write nothing and
  `IMMUTABLE`, or pgvector's; none `VOLATILE`, `SECURITY DEFINER`, setting
  more than `search_path`, or not parallel safe; none taking or returning
  a catalog type (`regclass`, `oid`, ...).  A `STABLE` built-in only from a
  reviewed list (time and date, text search, JSON and text conversions):
  no `current_setting`, `pg_*`, `has_*_privilege`, `current_user` or
  `session_user`.
- **Relations:** tables, partitions and materialized views (views are
  expanded), named with their schema, since an unqualified name could bind
  to the engine's own `WITH` queries; no foreign table, sequence or system
  catalog; an extension's relation only when row security confines it for
  the session, so a tenant reads `pdb_nodes` and `pdb_edges_topology`
  through its policies, and `pdb_edges` (which joins the per-type counts)
  is refused.
- **Types:** built-in, pgvector's, enums and composites of them; no
  coercion to a domain of the database's own.

The policies are the table owner's: they may read what the text may not,
but not write.  Statement timeout bounds a text that reads a lot
(`generate_series`, a cross join).  `pdb_vector_search` (VOLATILE) stays
for unrestricted sessions: a restricted one orders by a pgvector distance
over a `vector` column (`ORDER BY v OPERATOR(public.<=>) ...`).  `plexaridb_tenant_isolation` pins
each case for a tenant login, a scope setting and an unrestricted session;
`scripts/check-function-policy.sh` holds the check's steps and the
parentheses every site puts the text in.

**A graph is a namespace, not a tenancy boundary.**
`plexaridb.current_graph` (and `USE`) chooses which graph a statement
reads. Any role may set it, and it is not a scoping setting. Isolate
tenants with the scoping settings and row security, or with separate
databases.

**The SQL ACL helpers apply the scope.** `pdb_acl_check`,
`pdb_acl_validate_path` and `pdb_acl_accessible_nodes` answer what a
Cypher statement run now would see. The engine's own builder reads and
renders the scope for them:
- the current graph's membership;
- the tenant, and the label and relationship-type lists;
- both predicates;
- a relationship's two endpoints.

A missing id is not visible. Each helper raises rather than answering
part of a question:
- for a predicate that would leave its parentheses;
- for an unknown graph or traversal mode;
- for a malformed path element;
- for a reachable set larger than `plexaridb.cypher_max_visited_nodes`.

`pdb_acl_traversal_info` reports the parsed mode. Its `has_acl` is true
under any filter, the tenant included. Called through a Cypher `CALL`,
the statement's graph (its `USE`) applies. Under a scope that `CALL` is
refused, as for any function outside the allowlist. All of this is pinned
in `plexaridb_tenant_isolation`. None of the helpers takes a predicate as
an argument.

**Not covered.** These are gaps for a role that bypasses row security.
Row security covers a tenant role's table access; to deny some tenants
the algorithms, see "Restricting function access for some tenants".
- **SQL a role runs itself:** the settings bind Cypher statements, not
  SQL. A superuser or an owner calling `pdb_pagerank`,
  `pdb_node_key` or `apoc_node_degree` from SQL reads every tenant.
- **Label sizes:** `EXPLAIN`'s estimates read the count store, which
  holds every tenant's label and relationship counts.
- **Relationship ids:** `pdb_edge_committed(id)` tells any role, a
  read-only one included, whether a relationship id is taken (one bit; an
  insert under the id shows it too, through its unique violation).  The
  relationship properties' insert policy reads it.
- **The recursion refusal reads policy text:** a policy on the
  relationships that reads their properties through a function is not
  caught by `pdb_enable_rls`.  Only the table's owner creates such a
  policy, and the cycle then fails closed, with a stack-depth error.
- **`plexaridb.current_user_id`** filters reads through the row-security
  policies only: a role row security does not hold reads every user's
  nodes.  Its writes are held by user isolation's trigger (see "Writes
  under a user").

---

## Row security after a logical restore

`pg_dump` does not carry the row security on the graph's tables: the
policies that `pdb_enable_rls` and `pdb_enable_user_isolation` create, any
policy of your own on a graph table, the `ENABLE`/`FORCE ROW LEVEL
SECURITY` those calls set, and user isolation's triggers.  It does carry
`plexaridb.pdb_rls_record`, where those calls record what they set up, so
a restored database whose catalog lacks part of it is locked: every role
but a superuser is refused the graph, `BYPASSRLS` roles included, until
a superuser runs:

```sql
SELECT * FROM plexaridb.pdb_rls_reapply();
```

and recreates any policy of their own on the graph tables, which the
record does not track.  The record names its policies, and a policy of
that name meets it whatever its condition: the owner of a graph table,
who can create policies on it, is trusted not to lift the lock with a
policy of the same name and a looser condition.  A restore that leaves out the record's data
(schema only, or excluding `pdb_rls_record`) carries no lock and no
confinement: run the source's enable calls again before tenants connect.
The details are in
[Backups: row security in a dump](/operations/backups/#row-security-in-a-dump);
`test/tap/t/072_rls_record_restore.pl` is the proving test.

## Setup checklist

For a deployment that is about to expose PlexariDB to multiple tenants:

- [ ] `pdb_enable_rls()` has been called and `pg_tables.rowsecurity`
      is `true` for `pdb_nodes` and `pdb_edges`.
- [ ] `plexaridb` is in `shared_preload_libraries` (`pdb_enable_rls`
      refuses otherwise).
- [ ] The scope settings refuse a tenant: as a tenant role, `SET
      plexaridb.tenant_id = 'x'` and `RESET plexaridb.tenant_id` both
      ERROR with "permission denied to set parameter".
- [ ] Only the middleware's role holds `SET ON PARAMETER` on the scope
      settings (`SELECT parname, paracl FROM pg_parameter_acl WHERE
      parname LIKE 'plexaridb.%'`), and it serves no raw SQL.
- [ ] PUBLIC executes none of the SQL-text runners (step 2's
      verification returns no rows), and no role a tenant's statements
      run as was granted them.
- [ ] Tenants connect through middleware, not directly, and the
      middleware's role is not the extension's owner or a superuser.
- [ ] Middleware issues `SET LOCAL plexaridb.tenant_id = '<id>'` in
      every request's transaction, never a session-level `SET` (`RESET
      ALL` and `DISCARD ALL` do not clear one), and `pdb_enable_rls` ran
      with `default_deny := true`.
- [ ] TLS is enabled for client→middleware and middleware→PostgreSQL
      connections.  See [`tls.md`](tls.md) for the recommended cipher
      list, minimum TLS version, and mTLS configuration.
- [ ] Auxiliary-table information disclosure has been documented as
      an accepted limitation in the deployment's threat model,
      OR Pattern A is in use so tenants never connect directly.

---

## Operator runbook — switching a single-tenant deployment to multi-tenant

If you are converting an existing single-tenant deployment:

1. **Backfill `tenant_id` on existing data.** The RLS policies match
   on `properties->'tenant_id'`, which must be a JSON **string** equal
   to the tenant (`"acme"`, `"5"`): a number such as `5` matches no
   tenant.  Every existing node and edge needs one before you turn RLS
   on, or queries return empty after RLS takes effect.

   ```sql
   -- Example: backfill a single-tenant deployment to tenant 'legacy'
   UPDATE plexaridb.pdb_nodes
      SET properties = properties || '{"tenant_id": "legacy"}'::jsonb
    WHERE NOT (properties ? 'tenant_id');
   UPDATE plexaridb.pdb_edges
      SET properties = properties || '{"tenant_id": "legacy"}'::jsonb
    WHERE NOT (properties ? 'tenant_id');
   ```

2. **Plan a maintenance window.**  `pdb_enable_rls()` is fast (it
   creates policies, not rewrites tables), but the moment it runs,
   any in-flight session without a `tenant_id` GUC set will start
   seeing empty results.  Coordinate with application restarts.

3. **Run the steps above in order** (RLS, role restructuring, GUC
   lock; the SQL-text runners are already withheld).  Verify each before
   moving to the next.

4. **Smoke test with two test tenants** before exposing real ones.
   Confirm tenant A cannot see tenant B's nodes, edges, or
   (in your threat model) structural metadata.

---

## Cross-references

- [playbook SEC-03 — locked GUCs](playbook.md#sec-03)
- [playbook SEC-13 — RLS coverage](playbook.md#sec-13)
- [open-issues SEC-13a — auxiliary tables](open-issues.md#sec-13a)
- [open-issues SEC-13b — APOC grants](open-issues.md#sec-13b)
- `pdb_enable_rls()` source: [`sql/extension/versions/plexaridb--0.1.0.sql`](../../sql/extension/versions/plexaridb--0.1.0.sql)
- `pdb_check_operation_allowed()` source: same file, search for the function name
