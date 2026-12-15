# Security review

Read this before reviewing or committing a change to a parser, authentication,
SQL composition, row security, a graph-store reader, GUC registration or a
memory-mapped file, under `src/`, `bolt/src/` and `sql/`.

## What this is

[`docs/security/playbook.md`](../../docs/security/playbook.md) is the rule
set: one section per bug class (SEC-01, SEC-02, ...), each with a TL;DR, a
tier-1 line (what automation catches), tier-2 reviewer questions, often
tier-3 data-flow questions, and a fix template.  Its TL;DR table is the
index.  [`docs/security/README.md`](../../docs/security/README.md) says how
the tiers fit together.  This guide is the procedure for applying the
playbook to one diff; it does not restate the playbook.  Where this guide
and the playbook disagree, the playbook wins.

A review is read-only.  It names findings; the fix is a separate step, and
the fix is reviewed the same way (step 7).

## Procedure

1. **Read the playbook's TL;DR table**, then keep the playbook open.

2. **Find what changed.**

   ```bash
   git diff --stat <base>...HEAD
   git diff <base>...HEAD
   ```

3. **Map paths to bug classes.**

   ```bash
   bash scripts/ci/pre-commit-audit.sh <base>   # or: make audit-precommit REV=<base>
   ```

   It prints the SEC-NN sections for each changed path it knows.  Its map
   covers fewer classes than the table, so also read each section's
   **Affects** line against the diff yourself.  The script does not match
   `sql/modules/` (SEC-19), `SET search_path` and SECURITY DEFINER
   declarations (SEC-14, SEC-16, SEC-22, SEC-25), relations opened by name
   (SEC-21), plan-cache keys (SEC-23), error handlers that catch (SEC-24),
   procedures a restricted session may CALL (SEC-26), or the packed Bolt
   parameters (SEC-27).

4. **Answer every tier-2 question** of every matched section, with evidence
   from the diff: the line, the value's origin, the quoting call or check
   that guards it.  "Looks fine" is not an answer.

5. **Answer the tier-3 questions** where the diff spans files or crosses a
   trust boundary.  The common one is taint: trace each value that came from
   a caller (`PG_GETARG_TEXT`, `text_to_cstring`, a JSONB parameter, a Bolt
   message) to every place it reaches SPI, and say where it is quoted with
   `quote_literal_cstr` or `quote_identifier`.  Follow a finding into its
   callees: a gate is only as good as what the functions it calls do.

6. **Run the tier-1 tools.**

   ```bash
   make audit-deep                    # scripts/ci/audit.sh; every hit is triaged
   make audit-codeql                  # docs/security/codeql/*.ql, needs the CodeQL CLI
   make cypher-fuzz                   # parser or decoder changes
   make cypher-libfuzz                # coverage-guided, for active hunting
   ```

   Then the `scripts/check-*.sh` that hold the area's rule (list below).
   Each one's header comment states the class and the rule; read it when it
   fails rather than editing the check.

7. **Re-apply the playbook to the fix.**  A fix is a new diff in the same
   area; it gets steps 3 to 6 again.  Fixes introduce findings too.

8. **Write the report** (format below).

## Row security and the graph store

The graph store (the files under `$PGDATA/pdb_csr` that hold the graph,
mapped into each backend; see the
[glossary](../../docs/src/content/docs/contributing/glossary.md)) holds every
node and relationship, and no row-security policy filters it.  So any code
that reads it must not answer a role that row security restricts.  Three
rules hold this, and a review of a store or tier change checks all three.

- **Every store reader refuses.**  Each SQL-callable function in
  `src/engine/csr/graph_store.c` calls `gs_refuse_under_row_security()` (or
  a gate that does), is a counter that returns no node or relationship
  data, or is listed in `scripts/check-store-row-security.sh` with its
  reason.  A new reader fails that check until it takes one of the three.
  The only readers that answer a restricted caller judge each row against
  the caller's policies (`src/query/cypher/cypher_visibility.c`, behind
  `plexaridb.store_row_filter`).

- **The predicates answer no rather than raise.**  A tier (one of the
  strategies an operator tries, cheapest first) asks
  `pdb_row_security_restricts()` and declines (returns no result, so the
  next strategy runs) when it answers true.  A function the fast paths
  consult while choosing a path must likewise return "no" under row
  security: if it raised the refusal, choosing a path would become a query
  error.  `gs_etouched_use()` in `graph_store.c` is the pattern.  Tiers ask
  `cypher_exec_scope_active()` rather than reading the scope fields
  (`scripts/check-scope-tiers.sh`), and every route a confined session can
  take asks `pdb_session_restricted()` (`scripts/check-restricted-session.sh`).

- **Store writers are withheld from tenants.**  The store's write and
  maintenance entry points write it directly and apply no policy, so each
  is revoked from PUBLIC in the extension's SQL;
  `scripts/check-store-row-security.sh` requires it.  The same holds for
  functions that run caller-supplied SQL text
  (`scripts/check-sql-text-runners.sh`, playbook SEC-13).

Questions to ask of a diff here:

- Does a new tier or reader go through the shared predicate, or a gate that
  carries it, and not a hand-written subset of the conditions?
- If a shared gate was relaxed for one caller, which other callers does it
  admit, and what covers each?  Grep every caller.  A tier that reads a
  node's base run while pending relationship changes are overlaid must check
  that node against the changed set (`scripts/check-relaxed-gate.sh`).
- Was the change tested as a restricted role, not only as the superuser:
  user isolation, `pdb_enable_rls()` policies, a tenant scope with pending
  writes, and a plain role granted the tables?  The regress tests
  `plexaridb_rls_store`, `plexaridb_rls_store_walks`,
  `plexaridb_tenant_isolation` and `plexaridb_topology_rls` show the setups.

**A new access-control surface ships in the fast-path differential.**  A
policy or scope rule on a new kind of read gets cases in
`test/fastpath/gen.py`, which already draws row policies on `pdb_nodes`, so
`./scripts/ci/fastpath-diff.sh` compares the fast paths with PostgreSQL's
own row security on it.  Where the generator cannot reach the surface, the
test compares a tenant's rows with what a superuser reads when the policy
is applied by hand in SQL.

## Checks by area

| Area | Check scripts |
|---|---|
| SQL composed in C | `check-c-sql-interpolation.sh`, `check-spi-search-path.sh` |
| Definer functions, grants | `check-definer-functions.sh`, `check-sql-text-runners.sh` |
| Store readers, tiers | `check-store-row-security.sh`, `check-store-gates.sh`, `check-scope-tiers.sh`, `check-relaxed-gate.sh` |
| Restricted sessions | `check-restricted-session.sh`, `check-restricted-procedures.sh`, `check-function-policy.sh` |
| Row-security features | `check-rls-features.sh`, `check-topology-row-security.sh` |
| Packed Bolt parameters | `check-packed-params.sh` |

All live in `scripts/`; the gate (`./docker-dev.sh check`) runs every one.

## Report format

```markdown
## Security review: <base>..<head>, <N files, +X / -Y>
Sections applied: SEC-NN, ...

### Findings
#### [SEC-NN] <title> (severity: critical | high | medium | low)
Site: path/to/file.c:LINE
Failure scenario: who sends what, and what they get (rows, a crash, a role)
Evidence: the quoted line or the trace
Fix: the playbook's fix template, or the specific change

### Checked and sound
- SEC-NN: the questions asked and the evidence that answers them

### Tier 1
make audit-deep: clean | N hits, each triaged
check scripts run: ...

### Open questions
- threat-model questions the diff cannot answer (is this surface multi-tenant?)
```

Severity follows the playbook's
[severity rubric](../../docs/security/playbook.md#severity-rubric): critical
and high block the change; medium is fixed or explained; low is noted.
Every finding names a site and a concrete failure scenario; a finding
without one is a question, and goes under open questions.  Before a finding
is acted on, read the site: a reviewer who read only a tier's own condition
list can miss a check carried inside a helper it calls.  Say where coverage
stops ("traced the new recursion; did not map every existing cycle") rather
than claiming more.

## Depth

- [`docs/security/playbook.md`](../../docs/security/playbook.md): the bug
  classes; "How to add a new bug class" when a review finds one.
- [`docs/security/multi-tenant.md`](../../docs/security/multi-tenant.md):
  how row security and tenant roles are deployed.
- [`docs/security/threat-model.md`](../../docs/security/threat-model.md):
  the surfaces and their trust boundaries.
