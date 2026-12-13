# PlexariDB Security Playbook

**Audience:** human contributors AND AI agent sessions.
**Scope:** every bug class we've found in this codebase, with a triage path.

## How to use this document

You are reading this because you are about to **change code** or **review a
PR** in a security-sensitive area. The playbook is organized by bug class.
For each class, three tiers tell you who catches it:

- **Tier 1 — automated**. Grep / clang / CodeQL / fuzzing catches it
  before review. If `make audit` is clean and the tests pass, this tier
  has already done its job. You can skim.
- **Tier 2 — reviewer-prompted**. Automation cannot see this directly;
  a human reviewer answers a yes/no question against the diff. The PR
  template surfaces these questions.
- **Tier 3 — AI-agent / threat-model**. Requires understanding intent
  across files, languages, or design docs. `Agent(subagent_type=
  "security-auditor")` runs the same checks against arbitrary changes.

**If you have 5 minutes:** read the [TL;DR table](#tldr-by-severity) and
check whether your change touches any of the listed paths.

**If you are reviewing a PR:** open this playbook and the diff in
parallel. The PR template's checklist points at specific sections here.

**If you are an AI agent:** invoke `Agent(subagent_type="security-auditor")`
with the diff; it parses the headings of this file as bug-class records
and applies the matching tier-2 / tier-3 questions.

---

## TL;DR by severity

| ID | Title | Severity | CWE | Tier 1 | Last regression |
|---|---|---|---|---|---|
| SEC-01 | SQL injection via raw `%s` to SPI | high | [CWE-89](https://cwe.mitre.org/data/definitions/89.html) | partial | af2f7cf6 |
| SEC-02 | SQL injection via Cypher temporal literal `timezone` | high | [CWE-89](https://cwe.mitre.org/data/definitions/89.html) | no | af2f7cf6 |
| SEC-03 | PGC_USERSET on a security-enforcement GUC | critical | [CWE-732](https://cwe.mitre.org/data/definitions/732.html) | no | c6f6485c, b141c59f |
| SEC-04 | Parser self-recursion stack overflow | medium | [CWE-674](https://cwe.mitre.org/data/definitions/674.html) | no | d02fb5a4, 7038581b, 2aa7f731 |
| SEC-05 | `cap *= 2` integer-overflow / `void`-returning ensure() + direct write | high | [CWE-190](https://cwe.mitre.org/data/definitions/190.html), [CWE-787](https://cwe.mitre.org/data/definitions/787.html) | yes | 9f66ae01, 1f187e2f, 32fdc397, fc84117e, fecea6c4 + 95d4bd3d |
| SEC-06 | JWT validator: oversize-payload bypass + missing alg check | high | [CWE-345](https://cwe.mitre.org/data/definitions/345.html), [CWE-347](https://cwe.mitre.org/data/definitions/347.html) | no | 1d0566ec |
| SEC-07 | mmap'd file header offset > mmap_size | low (DoS) | [CWE-125](https://cwe.mitre.org/data/definitions/125.html) | no | 08a9cd45, 154e3f03 |
| SEC-08 | strdup-OOM auth-bypass at server startup | critical (rare) | [CWE-755](https://cwe.mitre.org/data/definitions/755.html), [CWE-287](https://cwe.mitre.org/data/definitions/287.html) | no | 32cf2cce |
| SEC-09 | JSON dup-key out-param leak | low | [CWE-401](https://cwe.mitre.org/data/definitions/401.html) | no | fec9ce7a, 223719a3 |
| SEC-10 | Log injection via control chars in user input | low | [CWE-117](https://cwe.mitre.org/data/definitions/117.html) | no | e5719ab1 |
| SEC-11 | Hand-rolled `'`-doubler instead of quote_literal_cstr | low | [CWE-89](https://cwe.mitre.org/data/definitions/89.html) | partial | edce7ec3, 152cb688 |
| SEC-12 | malloc/calloc with no NULL check (parser path) | low | [CWE-690](https://cwe.mitre.org/data/definitions/690.html) | yes | ce3d5055, 0eb50387 |
| SEC-13 | Multi-tenant RLS coverage gaps | NEEDS_REVIEW | [CWE-1230](https://cwe.mitre.org/data/definitions/1230.html) | doc'd | [multi-tenant.md](multi-tenant.md) |
| SEC-14 | Function without explicit `SET search_path` (pgspot PS005) | medium | [CWE-426](https://cwe.mitre.org/data/definitions/426.html) | yes | (full sweep — 837 extension + 1970 module functions) |
| SEC-15 | Sensitive info leak via errors + heap-release hygiene | medium | [CWE-209](https://cwe.mitre.org/data/definitions/209.html), [CWE-226](https://cwe.mitre.org/data/definitions/226.html), [CWE-244](https://cwe.mitre.org/data/definitions/244.html) | yes | 9968bbe3 |
| SEC-16 | SECURITY DEFINER admin function w/o caller-privilege check | critical | [CWE-862](https://cwe.mitre.org/data/definitions/862.html), [CWE-269](https://cwe.mitre.org/data/definitions/269.html), [CWE-639](https://cwe.mitre.org/data/definitions/639.html) | yes | 16f9f0b8 |
| SEC-17 | Driver / MCP / k8s — Cypher+SQL injection via f-string, plaintext password in container args | high | [CWE-89](https://cwe.mitre.org/data/definitions/89.html), [CWE-94](https://cwe.mitre.org/data/definitions/94.html), [CWE-798](https://cwe.mitre.org/data/definitions/798.html), [CWE-319](https://cwe.mitre.org/data/definitions/319.html) | yes | 58b811d9, 21f15601 |
| SEC-18 | JWT nbf/iss/aud + TLS context hardening (CRIME, downgrade, renego) | medium | [CWE-294](https://cwe.mitre.org/data/definitions/294.html), [CWE-310](https://cwe.mitre.org/data/definitions/310.html), [CWE-326](https://cwe.mitre.org/data/definitions/326.html) | yes | fea35fd5 |
| SEC-19 | sql/modules — `%s` SQL injection + `quote_literal()`-as-shell-quote OS-command injection | high | [CWE-89](https://cwe.mitre.org/data/definitions/89.html), [CWE-78](https://cwe.mitre.org/data/definitions/78.html) | partial | (this commit) |
| SEC-20 | Integrity / authz control fails OPEN on an edge case (NULL field, missing record, unknown version) | high | [CWE-636](https://cwe.mitre.org/data/definitions/636.html), [CWE-754](https://cwe.mitre.org/data/definitions/754.html) | no | (this commit) |
| SEC-21 | A relation the engine opens by name resolved outside the extension's schema (`public`, namespace 0, a session-set schema name) | high | [CWE-427](https://cwe.mitre.org/data/definitions/427.html) | yes | (this commit) |
| SEC-22 | A C path sets `search_path` with `public` ahead of `pg_catalog`, or re-paths a function whose declaration pins it | high | [CWE-426](https://cwe.mitre.org/data/definitions/426.html) | yes | (this commit) |
| SEC-23 | A cache key built from statement text written bare (the Cypher plan-cache fingerprint) | high (shared backend), medium | [CWE-116](https://cwe.mitre.org/data/definitions/116.html) | yes | (this commit) |
| SEC-24 | A catch that swallows a privilege refusal or a cancel (CALL IN TRANSACTIONS ON ERROR, apoc.periodic) | high | [CWE-390](https://cwe.mitre.org/data/definitions/390.html), [CWE-778](https://cwe.mitre.org/data/definitions/778.html) | yes | (this commit) |
| SEC-25 | SQL run as another role (a table's owner) resolves names through the caller's `search_path` | high | [CWE-426](https://cwe.mitre.org/data/definitions/426.html), [CWE-250](https://cwe.mitre.org/data/definitions/250.html) | yes | 9384069e |
| SEC-26 | A procedure a restricted session may CALL reads more than the caller, or cannot be stopped | high | [CWE-863](https://cwe.mitre.org/data/definitions/863.html), [CWE-400](https://cwe.mitre.org/data/definitions/400.html) | yes | 964fe700 |
| SEC-27 | A decoder of a binary argument any role can pass (the packed Bolt parameters) trusts a count, a length or the nesting | high | [CWE-130](https://cwe.mitre.org/data/definitions/130.html), [CWE-674](https://cwe.mitre.org/data/definitions/674.html) | yes | (this commit) |

Cross-references: this table is the index. Each row links to the full
section below. If you have time for only one thing, scan the **critical**
and **high** severities for any code path your change touches.

---

## SEC-01 — SQL injection via raw `%s` to SPI

**Severity:** high.
**CWE:** [CWE-89](https://cwe.mitre.org/data/definitions/89.html) (SQL injection).
**Affects:** anything that builds SQL via `appendStringInfo` / `snprintf` and
hands it to `SPI_execute` / `SPI_exec` / `PQexec`.
**Last regression:** `af2f7cf6` (and earlier).

### TL;DR
A user-controlled string interpolated as raw `%s` into a SQL fragment
that ends up in `SPI_execute` is a SQL injection. The fix is always
`quote_literal_cstr` (for VALUEs) or `quote_identifier` (for table /
column / function names).

### Tier 1 — automated
- `scripts/ci/audit.sh § 5` greps for `snprintf.*%s.*[a-z_]*[Ee]xec`
  patterns. Catches the obvious shape. Triage hits as **SAFE-VALIDATED**,
  **SAFE-CONTEXT**, **FIX**, or **SAFE-FEATURE** per the audit doc.
- Triggered by `make audit-deep`.

### Tier 2 — reviewer question
For each new `appendStringInfo(&sql, "...%s...", x)` or
`snprintf(sql, "...%s...", x)` where `sql` is later passed to
`SPI_execute` / `PQexec`:
- **Is `x` user-controllable?** (function argument from `PG_GETARG_TEXT`,
  field extracted from JSONB, value from a HTTP body, etc.)
- **Is `x` wrapped in `quote_literal_cstr` / `quote_identifier`?**
- If neither — this is a real injection. Fix.

### Tier 3 — AI-agent / data-flow
Some flows span multiple files. Example: a Cypher query's parameter map
flows from `cypher_jsonb_to_cstring()` in `cypher_func.c` through
`appendStringInfo` 1000 lines later. Grep cannot follow this.

Agent prompt:
> "List every value in the diff that originated from
> `cypher_jsonb_to_cstring`, `text_to_cstring`, or `PG_GETARG_TEXT`.
> For each, trace where it ends up.
> If any value reaches `SPI_execute` / `PQexec` without going through
> `quote_literal_cstr` or `quote_identifier`, flag it."

### Repro (post-fix; would have hit pre-fix)
```sql
SELECT pdb_cypher('
  RETURN duration.between(
    datetime({year:2024, month:1, day:1, hour:10, timezone:"UTC"}),
    datetime({year:2024, month:1, day:1, hour:12,
              timezone:"UTC''; SELECT pg_database_size(''plexaridb''); --"}))');
```

### Fix template
```c
char *quoted = quote_literal_cstr(user_str);
appendStringInfo(&sql, "... AT TIME ZONE %s ...", quoted);
pfree(quoted);
```

Note the format string is `%s` (no surrounding quotes); `quote_literal_cstr`
returns a string that already includes its own `'...'`.

### Where this is currently safe
- All `cypher_func.c` temporal sites — fixed in `af2f7cf6`.
- All `cypher_exec*.c` sites that use `q = quote_literal_cstr(...)` — convention.
- The Bolt server (`bolt/`) sends only the constant statements in
  `bolt/src/sql.rs`, every client or credential value bound as a
  parameter; `scripts/check-bolt-sql-binding.sh` fails on any other
  query text in `bolt/src`.

### Related
- SEC-02 (specific instance: temporal literals)
- SEC-03 (security GUC values reach SQL the same way)
- SEC-11 (hand-rolled escape — same risk class, different fix)

---

## SEC-03 — PGC_USERSET on a security-enforcement GUC

**Severity:** critical.
**CWE:** [CWE-732](https://cwe.mitre.org/data/definitions/732.html) (Incorrect Permission Assignment for Critical Resource); related [CWE-284](https://cwe.mitre.org/data/definitions/284.html) (Improper Access Control).
**Affects:** any new `DefineCustom*Variable` call (most live in
`src/runtime/guc/plexaridb_guc.c`), and any `plexaridb.*` name read by
name (`current_setting`, `GetConfigOption`): a name no library defines
is a placeholder any session can set, whatever context it was meant to
have.
**Last regression:** `c6f6485c` (ACL predicates),
`b141c59f` (tenant_id, current_user_id, allowed_operations);
the license key and the count-store switch, read by name and never
defined, until the core defined them and reserved the prefix; the six
`PGC_USERSET` scope settings behind a check hook, which PostgreSQL never
calls on a reset, so `RESET plexaridb.tenant_id` cleared a tenant's own
scope (2026-10-09).

### TL;DR
`PGC_USERSET` lets any user `SET <guc> = <value>` for their own session.
For *configuration* GUCs (work_mem, search_path) this is correct. For
GUCs that ARE the security mechanism (RLS policy predicate, tenant
isolation key, operation allow-list), `PGC_USERSET` means the tenant
can simply override their own restriction.

### Tier 1 — automated
`scripts/check-settings-defined.sh` (in the gate) fails when the tree
names a `plexaridb.*` setting that no `DefineCustom*Variable` call
defines, and the core reserves the prefix, so an undefined name cannot
be set on PostgreSQL 15+.  Whether a *defined* GUC is a security
mechanism is not greppable: the audit script lists known security GUCs
by name; new ones must be added manually.
`scripts/check-scope-settings.sh` (in the gate) holds every setting a
scope reader or a row-security policy's `current_setting` consults to
`PGC_SUSET` with `GUC_NO_RESET_ALL` and no check hook, and to the
restricted-session test (`pdb_engine_scope_set`) and the regress matrix
naming the same set.

### Tier 2 — reviewer question
For each new GUC:
- **Does this GUC's value affect a security/access-control decision?**
  (Examples: filters what rows the user can see, controls what operations
  they can execute, scopes them to a specific tenant.)
- If yes: it MUST be `PGC_SUSET` with `GUC_NO_RESET_ALL`, read by
  `pdb_engine_scope_set`, and named in `check-scope-settings.sh`.  A
  `PGC_USERSET` setting with a check hook is not a lock: PostgreSQL calls
  no check hook when a setting is reset (`RESET`, `SET ... TO DEFAULT`,
  `set_config(name, NULL)`, `RESET ALL`, `DISCARD ALL`).
- If no: `PGC_USERSET` is fine.

### Tier 3 — AI-agent / threat-model
- "Is this GUC's value `current_setting()`'d inside an RLS policy
  (`sql/extension/010_sql_functions.sql`)?" → security-enforcement.
- "Is this GUC's value used in a `pdb_cypher` plan check (e.g.
  `cypher_query.c:3295`)?" → security-enforcement.
- "Is this GUC's value interpolated into raw SQL anywhere?" → see SEC-01.

### Repro
```sql
-- DBA configures tenant restriction:
ALTER ROLE tenant_a SET plexaridb.tenant_id = 'a';

-- Tenant connects, bypasses:
\c plexaridb tenant_a
SET plexaridb.tenant_id = 'other_tenant';  -- pre-fix: succeeds
SELECT * FROM pdb_nodes;                    -- now sees other tenant

-- With a check hook on a PGC_USERSET setting, the SET above is refused,
-- but a reset never calls the hook:
RESET plexaridb.tenant_id;                  -- hook era: succeeds
SELECT * FROM pdb_nodes;                    -- every tenant's rows
```

### Fix template
```c
DefineCustomStringVariable("plexaridb.X",
    "human description",
    "long help text",
    &plexaridb_X,
    "default",
    PGC_SUSET,          /* PostgreSQL checks the privilege first */
    GUC_NO_RESET_ALL,   /* RESET ALL and DISCARD ALL check none */
    NULL, NULL, NULL);
```

PostgreSQL checks the privilege to set a `PGC_SUSET` parameter before it
handles any value, so every change path -- a reset included -- refuses a
role that is neither a superuser nor granted `SET ON PARAMETER`
(PostgreSQL 15+).  `ALTER ROLE` / `ALTER DATABASE ... SET` by a superuser
still applies at login, and a pooled middleware is granted `SET`
([`multi-tenant.md`](multi-tenant.md#who-may-set-a-scope-setting)).  Add
the setting to `pdb_engine_scope_set` too, so a session under it cannot
reach `set_config` through Cypher.

### Currently-locked GUCs
All `PGC_SUSET` with `GUC_NO_RESET_ALL`:
- `plexaridb.tenant_id`
- `plexaridb.current_user_id`
- `plexaridb.allowed_operations`
- `plexaridb.allowed_labels` (feeds the RLS node-visibility policy)
- `plexaridb.allowed_edge_types` (feeds the RLS edge-visibility policy)
- `plexaridb.acl_traversal_mode` (ACL-enforcement posture — error/block/filter)
- `plexaridb.acl_node_predicate` (a raw-SQL fragment)
- `plexaridb.acl_edge_predicate` (same)

When ADDING a security-relevant GUC, default to `PGC_SUSET` with
`GUC_NO_RESET_ALL` unless it is provably not used in any RLS policy, ACL
decision, or plan check.
The labels/edge/acl-mode GUCs above, and a node-id offset since removed, shipped `PGC_USERSET` with a
NULL hook (a tenant could `SET ... = ''` to clear its own restriction); found by
the June 2026 audit, locked in the same commit.

### Related
- SEC-13 (multi-tenant RLS gaps that this fix doesn't cover)
- SEC-01 (if the GUC value flows into raw SQL — see acl_*_predicate)
- SEC-20 (the empty-string RLS branch fails open; locking the GUC removes the
  tenant-reachable path to it)

---

## SEC-05 — `void`-returning ensure() + direct buf[len++] write

**Severity:** high (heap corruption / OOB write of attacker-controlled bytes).
**CWE:** [CWE-787](https://cwe.mitre.org/data/definitions/787.html) (Out-of-bounds Write); related [CWE-754](https://cwe.mitre.org/data/definitions/754.html) (Improper Check for Exceptional Conditions).
**Affects:** anything implementing a grow-on-demand byte buffer.
**Last regression:** `95d4bd3d` (packstream).

### TL;DR
A `void ensure(buf, n)` helper that "grows the buffer" looks safe but
isn't. If the realloc fails, ensure() can only log+return. Then the
calling code does `buf->data[buf->len++] = val;` and writes past the
not-grown buffer — OOB heap write. If that write contains
attacker-controlled bytes (e.g. inbound network chunk-read), it's a
remote heap-overflow exploit primitive.

### Tier 1 — automated
None. Grep can find `ensure(` and `buf->data[buf->len++]` but cannot
correlate "the latter follows the former without an error check."

### Tier 2 — reviewer question
For each new `ensure(buf, n)`-style helper, AND for each new caller of
an existing one:
- **Does the helper return success/failure?** (`bool`, `int`, or sets
  an error flag the caller checks.)
- **If void: does the caller assume success?** If yes, that's the bug.
- **If the caller does a direct write like `buf->data[buf->len++] =
  val;` after the ensure: is failure handled?**

### Tier 3 — AI-agent / cross-file
The most dangerous instance is *across* call sites: ensure() is in one
file, the direct-write loop is in another, and the bug is the absence
of an error check at the call boundary.

Agent prompt:
> "List every call to ps_ensure / similar grow-helper in the diff.
> For each, determine: did the original code check the return? Does
> the new code? If the original was void-returning and the call site
> writes via `buf->data[buf->len++] = ...` afterward, this is an
> OOB-on-OOM primitive."

### Fix template
```c
/* ensure() returns bool — true on success, false on OOM/overflow */
bool ps_ensure(PackStreamBuffer *buf, int extra) {
    /* ... grow logic ... */
    if (realloc_failed) {
        buf->oom = true;     /* sticky flag */
        return false;
    }
    return true;
}

/* Every caller checks. Sticky flag means subsequent writes also bail. */
void ps_write_uint8(PackStreamBuffer *buf, uint8_t val) {
    if (!ps_ensure(buf, 1)) return;
    buf->data[buf->len++] = val;
}

/* Network-receive paths return -1 on failure → connection dropped */
if (!ps_ensure(msg, chunk_size))
    return -1;
if (conn_read(conn, msg->data + msg->len, chunk_size) < 0)
    return -1;
```

### Related
- SEC-07 (similar: bounds-check on mmap'd headers)
- General defense: any cleanup-on-failure path that abandons resources
  needs careful error returns through the call stack.

### Companion class — `cap *= 2` integer-overflow ([CWE-190](https://cwe.mitre.org/data/definitions/190.html))

A second flavor of SEC-05: capacity-doubling loops without an
`INT_MAX/2` guard.  On a 32-bit `int cap`, doubling past 2^30
overflows to negative, the subsequent `palloc(cap * sizeof(T))`
allocates a tiny buffer, and the next `array[count++] = val`
writes OOB.  Same OOB-write outcome as the void-ensure() class,
different root cause.

**Tier 1 — automated:** `scripts/ci/audit.sh` section 2 lists every
`cap *= 2` site, with a 15-line lookback for an INT_MAX/2 guard.

**Fix idiom:**
```c
if (cap > INT_MAX / 2)
    ereport(ERROR,
            (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
             errmsg("<descriptive limit message>")));
cap *= 2;
arr = repalloc(arr, cap * sizeof(T));
```

For stdlib-only paths (malloc, not palloc), use `SIZE_MAX / 2`
on a `size_t cap` and return NULL on overflow:
```c
if (cap > SIZE_MAX / 2) { free(buf); return NULL; }
```

The **May 2026 audit** swept the codebase in two rounds and guarded
**68 sites across 22 files** (see commit list in the TL;DR table
above):
- Round 1 (45 sites): cypher_*/core/bolt/HTTP paths.
- Round 2 (23 sites): uncovered after improving `audit.sh` section 2
  to recognize `INT_MAX/N` (any divisor) guards.  Found in util/,
  apoc/, atch/, memory/, network/, structure/, traversal/.

Remaining unguarded sites use the alternate "post-overflow" idiom
(`new_cap *= 2; if (new_cap <= 0) handle_overflow();`), which is
also safe under signed-int wrap.  The audit script's section 2 now
recognizes both idioms and reports zero unguarded sites as of the
sweep.

---

<!-- The remaining 10 bug classes follow the same template. Each section
is a complete unit. The TL;DR table above is the index. -->

## SEC-02 — SQL injection via Cypher temporal-literal `timezone`

**Severity:** high.
**CWE:** [CWE-89](https://cwe.mitre.org/data/definitions/89.html).
**Affects:** `src/query/cypher/cypher_func.c` temporal-type handlers.
**Last regression:** `af2f7cf6`.

*Specific instance of SEC-01.* The data-flow chain is:
`PG_GETARG_JSONB_P` → `cypher_jsonb_get_field("timezone")` →
`cypher_jsonb_to_cstring()` → embedded as raw `%s` into
`appendStringInfo(..., "... AT TIME ZONE '%s' ...", tz)` →
`SPI_execute()`.  See SEC-01 for the general pattern.

## SEC-04 — Parser self-recursion stack overflow

**Severity:** medium (DoS via Cypher).
**CWE:** [CWE-674](https://cwe.mitre.org/data/definitions/674.html) (Uncontrolled Recursion); related [CWE-400](https://cwe.mitre.org/data/definitions/400.html) (Uncontrolled Resource Consumption).
**Affects:** any recursive-descent parser function that recurses *directly*
into itself rather than going through a depth-counter.
**Last regression:** `d02fb5a4`, `7038581b`,
`2aa7f731`, `b5679394`.

### TL;DR
`parse_unary()` calling `parse_unary()` directly on consecutive `-`/`+`
operators recurses unbounded. `check_stack_depth()` in
`parse_primary()` only fires when the recursion reaches it — too late.
Need either an explicit depth counter in the function signature, or a
sticky counter on the parser struct.

### Tier 1 — automated
None. The audit script lists known guarded recursive parsers but cannot
find new ones automatically.

### Tier 2 — reviewer question
For any new function in `src/query/cypher/cypher_parser.c` that takes a
`Parser *p` argument and contains a call to itself (or to a function that can call back into it):
- **Does the function check `check_stack_depth()` at entry?**
- **Does it have an explicit depth counter capped at some constant?**
- For binary parsers (iterative `while` loops over precedence levels):
  usually fine — the loop doesn't recurse.
- For unary parsers (recursive on the SAME function for `-`, `+`, NOT,
  `!`, `~`, `EXISTS`, etc.): MUST have the guard.

### Tier 3 — AI-agent / cross-cycle
Some recursion cycles span multiple functions:
`parse_value → parse_step_chain → parse_single_step → parse_value`.
Agent prompt:
> "Build a call graph of parser functions in the diff. For each cycle,
> identify the choke point. Does the choke point have
> `check_stack_depth()` or an explicit depth counter?"

### Fix template
```c
/* For self-recursion (parse_unary calling parse_unary): */
#define CYP_MAX_UNARY_CHAIN 256

static CypherAstNode *
parse_unary_depth(CypherParser *p, int depth)
{
    if (depth >= CYP_MAX_UNARY_CHAIN) {
        parser_error(p, "Unary operator chain too deep");
        return NULL;
    }
    check_stack_depth();    /* belt-and-suspenders */
    /* ... */
    operand = parse_unary_depth(p, depth + 1);
}

static CypherAstNode *
parse_unary(CypherParser *p) {
    return parse_unary_depth(p, 0);    /* wrapper for callers */
}
```

For cross-function cycles, use a sticky counter on the parser struct:
```c
typedef struct CypherParser {
    /* ... */
    int clause_depth;   /* incremented at each subquery entry */
} CypherParser;

#define CYP_MAX_CLAUSE_DEPTH 64

/* At the entry to parse_clause(): */
if (p->clause_depth >= CYP_MAX_CLAUSE_DEPTH) {
    parser_error(p, "Clause nesting too deep");
    return NULL;
}

/* At subquery entry (CALL {}, COLLECT {}, etc.): */
p->clause_depth++;
inner = parse_query(p);
p->clause_depth--;
```

### Currently-guarded
- `parse_unary_depth` (cap 256)
- `parse_not_expr_depth` (cap 256)
- `parse_primary` (check_stack_depth)
- `parse_clause` (clause_depth cap 64)
- The Bolt server's decoders, each capped at its `MAX_DEPTH`: the
  PackStream decoder (`bolt/src/packstream.rs`), the JSON parser for
  token claims (`bolt/src/json.rs`), and the result writer
  (`bolt/src/values.rs`).  The decoder's and the parser's tests feed
  them nesting past the cap, and the three are fed generated or mutated
  input (`make bolt-test`).

### Related
- SEC-13 (deep nesting + RLS interaction not fully explored)

## SEC-06 — JWT validator pitfalls

**Severity:** high.
**CWE:** [CWE-345](https://cwe.mitre.org/data/definitions/345.html) (Insufficient Verification of Data Authenticity); [CWE-347](https://cwe.mitre.org/data/definitions/347.html) (Improper Verification of Cryptographic Signature).
**Affects:** `Auth::verify_jwt` in `bolt/src/auth.rs` (Bolt bearer
authentication) and the claims parser `parse_claims` in
`bolt/src/json.rs`.
**Last regression:** `1d0e89b4` (strict
JSON-claim parser closing 4 bypass classes in iss/aud/exp/nbf).

### TL;DR
JWT validators accumulate several bug classes that substring-based
claim matching makes silent:
1. Oversize payload (>buffer size) silently treated as "no payload"
   → exp check skipped → leaked tokens accepted forever.
2. Algorithm header not validated → in principle vulnerable to
   alg-confusion (RS256→HS256). Not directly exploitable in our model
   (HMAC secret is local config, not a known public key) but
   defense-in-depth.
3. Issuer prefix bypass — `strstr(payload, "\"iss\":\"trusted\"")`
   matches `"iss":"trustedX"`.  Must use an anchored key parser +
   exact value compare.
4. Audience cross-claim — a broad scan window after `"aud"` will
   match the configured value inside other claims (e.g. iss).
5. String-typed exp/nbf — `strtol("\"x\"", ...)` returns 0; the
   `if (exp > 0 && exp < now)` guard then accepts.

### Tier 1 — automated
None. base64 decode return values and JWT claim parsing are not
greppable patterns.

### Tier 2 — reviewer question
For changes to `Auth::verify_jwt`, `json::parse_claims`, or any code
that calls them:
- **Is the signature checked first, over the token's own text, with
  the algorithm pinned to HS256 (not taken from the header)?**
- **Is the alg header still required to say HS256?**
- **Is an oversize, non-UTF-8 or unparseable payload refused, never
  read as "no claims"?**
- **Are claims read from the parsed object (exact key, exact value),
  never matched as substrings of the payload text?**  Duplicate claim
  names and escaped names are refused by the parser.
- **Is `exp` required, and are `exp`/`nbf` accepted only as integers
  (a string or a float is refused)?**

### Tier 3 — AI-agent / crypto
For any new auth flow:
> "Identify how the signature is validated. Is the constant-time
> compare used? Is the algorithm bound to a specific expected value?
> What happens if the token payload is larger than the decode buffer?
> What happens if the signature length is wrong?"

### Fix template
The checks in order, each refusing on failure: three base64url parts;
the signature (32 bytes, in their one base64url spelling) verified over
`header.payload` with ring's HMAC-SHA-256 (`signature_ok`); the header's
`alg` is `HS256`; the payload within
its size cap and parsed by `parse_claims` (no duplicate or escaped
names, member and depth caps); `exp` an integer not in the past; `nbf`
(when checked) an integer within the skew; `iss` and `aud` exact; the
`role` claim a valid role name.  `bolt/src/auth.rs` is the reference;
its tests refuse each bad token in turn and feed it mutated tokens.

### Related
- SEC-08 (auth-related: a secret that fails to load at startup)
- nbf/iss/aud claim parsing — the strict claims parser in
  `bolt/src/json.rs`; see open-issues.md.

---

## SEC-07 — mmap'd file header section offset > mmap_size

**Severity:** low (DoS / crash from corrupted file).
**CWE:** [CWE-125](https://cwe.mitre.org/data/definitions/125.html) (Out-of-bounds Read); related [CWE-129](https://cwe.mitre.org/data/definitions/129.html) (Improper Validation of Array Index).
**Affects:** anywhere we mmap a server-written file and walk its header.
**Last regression:** `08a9cd45` (CSR),
`154e3f03` (projection_store).

### TL;DR
Walking a corrupted on-disk header field (e.g. `hdr->node_count *
sizeof(int64)`) can accumulate offsets past the mapped region. Derived
pointers then SIGBUS or read OOB into adjacent mappings. The file is
server-written so this is hardening, not an exploitable input — but
the check is cheap and catches torn-write scenarios.

### Tier 1 — automated
None.

### Tier 2 — reviewer question
For any new code that does `mmap(...)` and walks header fields to
derive pointers via `((char *)base + offset)`:
- **Is the accumulated `offset` compared against `mmap_size` at the end?**
- **On failure: is the caller told (return false / munmap+return NULL)?**

### Fix template
```c
/* After walking all header sections: */
if (offset > mmap_size) {
    elog(WARNING, "header section sizes (%zu) exceed mapped file size (%zu)",
         offset, mmap_size);
    munmap(base, mmap_size);
    return false;
}
```

### Currently-bounded
- `graph_store.c::ensure_loaded` (CSR mmap)
- `projection_store.c::projection_cache_wire`

---

<!-- Sections SEC-08 through SEC-13 follow the same shape.
     For brevity, each gets a short stub here pointing at the relevant
     commit; expand inline when adding new code in the affected area. -->

## SEC-08 — strdup-OOM auth-bypass at server startup

**Severity:** critical (rare trigger but auth-bypass impact).
**CWE:** [CWE-755](https://cwe.mitre.org/data/definitions/755.html) (Improper Handling of Exceptional Conditions); [CWE-287](https://cwe.mitre.org/data/definitions/287.html) (Improper Authentication).
**Affects:** the Bolt server's startup (`bolt/src/config.rs`,
`Auth::from_config` in `bolt/src/auth.rs`), and any code that loads auth
secrets or config where a failed load could read as "none configured".
**Last regression:** `32cf2cce`.

### TL;DR
`auth_api_key = strdup(auth_api_key)` overwrites the global pointer.
If strdup fails (OOM), the global is NULL. Downstream check
`if (!auth_api_key && !auth_jwt_secret) return true /* open access */`
then grants unauthenticated access. **Auth-bypass-via-OOM.**

### Tier 1 / 2 / 3
- Tier 2 question: "Can loading an auth secret, role or global config
  fail (an allocation, an unreadable file, an empty value) and leave a
  state that a downstream consumer reads as 'no auth configured'?"
- Fix: a failed load stops the server at start.  The Bolt server does
  this: an unreadable secret file and an empty secret are errors in
  `bolt/src/config.rs` (its test
  `secrets_need_their_partner_and_are_never_empty`), and with no
  credential configured it listens on loopback only unless
  `--insecure-open-access` is given (`bolt/src/main.rs`).

---

## SEC-09 — JSON dup-key out-param leak

**Severity:** low.
**CWE:** [CWE-401](https://cwe.mitre.org/data/definitions/401.html) (Missing Release of Memory after Effective Lifetime); for the credentials variant, also [CWE-244](https://cwe.mitre.org/data/definitions/244.html) (Improper Clearing of Heap Memory Before Release).
**Affects:** hand-rolled JSON-body parsers in C that assign by-key to
`char **` out-params; in the Rust Bolt server, any code that reads a key
from a client's map.
**Last regression:** `fec9ce7a` (an HTTP request
parser since removed), `223719a3` (Bolt HELLO/LOGON).

### TL;DR
Repeated keys in attacker-controlled JSON / packstream maps overwrite
the prior out-param without freeing. Each duplicate key leaks a few
bytes; for credentials the leak is unzeroed-secret-on-heap (worse).

### Fix template
```c
if (strcmp(key, "X") == 0) {
    free(*out_x);            /* free prior value */
    if (is_credentials) {
        memset(*out_x, 0, strlen(*out_x));  /* zero before free */
        free(*out_x);
    }
    *out_x = decode_value(...);
}
```

### The Bolt server
A duplicate key leaks nothing in Rust, but it still asks which
occurrence counts.  The PackStream decoder keeps a map's entries in
order, duplicates included (`bolt/src/packstream.rs`, test
`a_map_keeps_its_order_and_duplicates`); `Value::get` returns the first
occurrence, so HELLO and LOGON read the first `scheme` and
`credentials`.  The JWT claims parser refuses a duplicate claim name
outright (`bolt/src/json.rs`).  A new reader of a client's map takes
one of those two rules, never "the last one wins" in one place and
"the first" in another.

---

## SEC-10 — Log injection via control chars in user input

**Severity:** low (operational confusion).
**CWE:** [CWE-117](https://cwe.mitre.org/data/definitions/117.html) (Improper Output Neutralization for Logs).
**Affects:** any log line that includes attacker-controlled text.
**Last regression:** `e5719ab1`.

### TL;DR
User-controlled strings written into a log line (a query, a principal,
a scheme name) can contain `\n`, `\r`, etc., letting an attacker
inject forged log lines.

### Fix template
Neutralize control chars (< 0x20, 0x7f) before logging.  The Bolt
server passes every client string through `sanitize` in
`bolt/src/log.rs` (printable ASCII only, anything else as `?`, capped
in length).

---

## SEC-11 — Hand-rolled `'`-doubler instead of `quote_literal_cstr`

**Severity:** low (defense-in-depth).
**CWE:** [CWE-89](https://cwe.mitre.org/data/definitions/89.html) (specifically the standard_conforming_strings=off variant).
**Affects:** older code paths that pre-date the `quote_literal_cstr`
convention.
**Last regression:** `edce7ec3`,
`152cb688`.

### TL;DR
Hand-rolled `if (*p == '\'') append("''"); else append(*p)` loops are
correct under `standard_conforming_strings = on` (default since PG 9.1)
but fragile if a DBA turns that GUC off. Always use `quote_literal_cstr`.

---

## SEC-12 — malloc/calloc with no NULL check (parser path)

**Severity:** low (OOM crash, not exploit).
**CWE:** [CWE-690](https://cwe.mitre.org/data/definitions/690.html) (Unchecked Return Value to NULL Pointer Dereference).
**Tier 1:** `scripts/ci/audit.sh § 7` covers this with the awk-deep-window
sweep.
**Last regression:** `ce3d5055` (calloc in an HTTP
parser since removed), `0eb50387` (5 sites in the same
removed code).

Mostly handled by the audit script. New parser code should always check
malloc/calloc returns or use `palloc` (which raises ERROR on OOM in PG
context).

---

## SEC-13 — Multi-tenant RLS coverage gaps

**Severity:** NEEDS_HUMAN_REVIEW (deployment decision).
**CWE:** [CWE-1230](https://cwe.mitre.org/data/definitions/1230.html) (Exposure of Sensitive Information Through Metadata); related [CWE-200](https://cwe.mitre.org/data/definitions/200.html), [CWE-639](https://cwe.mitre.org/data/definitions/639.html) (Authorization Bypass Through User-Controlled Key).
**Status:** partial — deployment guidance written in
[`multi-tenant.md`](multi-tenant.md); per-table RLS still tracked in
[`open-issues.md`](open-issues.md) (SEC-13a residual).

### TL;DR
`pdb_enable_rls()` only adds RLS to `pdb_nodes` and `pdb_edges`. Other
tables (`pdb_node_graphs`, `pdb_edge_scope`, `pdb_label_counts`,
`pdb_edge_type_counts`, `pdb_pagerank_state`, ...) are accessible to any role
with USAGE on the plexaridb schema. Information-disclosure risk.

apoc functions (`apoc_periodic_iterate`, `apoc_do_*`) and the other
functions that run SQL text their caller supplies (the `EXPLAIN` and
query helpers, the query-taking loaders) run it with caller privileges.
The extension withholds every one of them from PUBLIC
(`scripts/check-sql-text-runners.sh` finds them and holds each to its
`REVOKE`), and `pdb_grant_tenant_access` grants no function, so no
tenant has them; only the owner, or a role the owner grants them to,
calls them.

This is a **deployment-pattern decision**. Operators using
multi-tenant must follow [`docs/security/multi-tenant.md`](multi-tenant.md):
1. Call `pdb_enable_rls()` BEFORE granting any tenant role USAGE on
   the plexaridb schema.
2. Grant the SQL-text runners to no role a tenant's statements run as;
   the middleware's role is not the extension's owner.
3. Prefer "Pattern A — middleware-only" so tenants never connect
   directly to PostgreSQL (sidesteps the auxiliary-table leak).

Per-table RLS (option (a) in `open-issues.md`) is the architectural
fix and remains tracked as future work.

---

## SEC-14 — Function without explicit `SET search_path`

**Severity:** medium (high if SECURITY DEFINER).
**CWE:** [CWE-426](https://cwe.mitre.org/data/definitions/426.html) (Untrusted Search Path).
**Affects:** every `CREATE FUNCTION` in `plexaridb--*.sql` and
`sql/extension/*.sql` that doesn't have `SET search_path = pg_catalog,
pg_temp` in its options.
**Found by:** pgspot PS005 (200+ sites).

### TL;DR
PG functions resolve unqualified references (`now()`, not
`pg_catalog.now()`) using the caller's `search_path` at execution
time.  A malicious user with CREATE privilege on a schema in their
search_path can shadow a function name and intercept the call.

The risk is highest for `SECURITY DEFINER` functions (run as
function-owner, often a superuser).  Our core extension has 11
SECURITY DEFINER functions — all the `_pdb_*_maintain_*` aux-table
trigger maintainers — and every one carries
`SET search_path = plexaridb, pg_catalog, pg_temp` (verified by
`scripts/ci/lint.sh`, which fails the build if a definer lacks it).
`sql/modules/advanced/enterprise.sql` has some too — and even
SECURITY INVOKER functions have reduced impact but real risk.

### Tier 1 — automated
- `make audit-pgspot` runs pgspot against the extension SQL.  PS005
  is the search_path warning.
- 200+ hits currently outstanding — see open-issues.md.

### The exception: a C function that resolves no name, called per row
A `SET` clause on a function makes every call go through
`fmgr_security_definer` (a GUC save-and-restore around the call), about
0.5 µs a call.  For a C function that runs no SPI and looks nothing up by
name there is nothing for the clause to protect, and when the planner
substitutes the function for an operator on every row (`pdb_node_key_scan` /
`pdb_node_key_scan_text` for `properties -> 'k'` on a store-backed node table)
the clause was the whole cost: 0.97 µs a call with it, 0.2 without, 16 ms
against 10 on a 7,955-row label scan.  Such a function carries no `SET`
clause, with a comment at its declaration saying why; every function that
resolves a name at execution keeps it.

### The second exception: `pdb_statement_graph_id()` alone
This exception covers one function, `pdb_statement_graph_id()`.  Any other
function needs a ruling recorded here before it takes it.

`pdb_statement_graph_id()` carries no `SET` clause and stays executable by
PUBLIC: row-security policies call it per row, and the clause's cost would
fall on every row.  It qualifies because it meets every condition:
- it is a C function, SECURITY INVOKER;
- it runs no SPI and looks no name up except behind the pinned switch:
  its one read, the graph registry, runs as the registry's owner through
  `graphs_read`, which pins `search_path` to `pg_catalog, pg_temp` for
  the SQL it runs and names the registry by schema ([SEC-25](#sec-25));
- its declaration carries a comment saying why it has no clause.

`plexaridb_algorithm_roles` plants a text `=` ahead of `pg_catalog`,
resolves a named graph through it, and fails if the planted operator runs
as the owner.

### The third exception: `_pdb_scope_end_visible(bigint)` alone
Ruled for this one function under the owner's delegation; any other still
needs its own ruling here.

The scope helpers ask each end of a relationship through
`_pdb_scope_end_visible` for every relationship a caller row security
restricts on `pdb_nodes` reads, so the clause's setting save and restore
would fall on two calls a row.
It qualifies because it meets every condition:
- it is a C function, SECURITY INVOKER, that runs one query through SPI,
  a plan it keeps for the backend (PostgreSQL's plan cache plans it again
  when a policy on `pdb_nodes` changes, another role runs it, or
  `row_security` differs);
- every name the query resolves is schema-qualified:
  `plexaridb.pdb_nodes` and `OPERATOR(pg_catalog.=)`; the rest is
  grammar (`SELECT 1 FROM`, `WHERE`);
- the answers it keeps are its own call site's, and only while the role,
  the session role, `row_security`, the top-level statement, the command,
  the transaction and the snapshot's view of other transactions are the
  ones they were had under: a cursor's next FETCH, the next statement of
  a PL/pgSQL loop holding the call site, or another role finds them
  forgotten.  A setting a policy reads, changed by `set_config` inside one
  statement, is what a STABLE function may already assume fixed for that
  statement.  Their memory is bounded by `work_mem`;
- its parameter and the column it compares are both bigint, so no cast
  or operator candidate is looked up;
- its declaration carries a comment saying why it has no clause.

`plexaridb_rls_node_only` plants a bigint `=` and a `pdb_nodes` ahead of
`pg_catalog` and `plexaridb` -- in a schema on the path and in the
caller's temporary schema -- and shows the guard and the ends answer as
before and the planted operator never runs; with the operator
unqualified the same pin raises from the planted operator.

The probe is skipped, never weakened, where the relationship table's own
policy already applies it: the C helpers' guard,
`_pdb_scope_ends_unenforced(role, enforced_then)`, answers false only when
the role the text was written for is the one running it (a plan carries the
policies of the role it was made for), the rule applied to that role when
the text was written (joining a group or losing BYPASSRLS invalidates no
plan, so a kept plan made earlier keeps the probe), both relationship views
run as their caller, no topology graph's source restricts the statement,
and one of the quals PostgreSQL's `get_row_security_policies` hands the
role -- each of which is ANDed into the read -- is the ends rule node for
node.  Any other shape, role or setting keeps the probe.  A SQL body cannot name the role its plan is for,
so it keeps `_pdb_scope_nodes_hidden()` (`check-sql-edge-scope.sh`).
`plexaridb_rls_node_only` pins every shape that must keep the probe, the
cursor fetched after `SET ROLE`, the policy dropped between two runs, and a
plan kept before its role joined the policy's group.

### The fourth exception: the SQL scope helpers
Ruled under the owner's delegation for six functions in
`sql/extension/015_multigraph_ops.sql`: `_pdb_scope_topology`,
`_pdb_scope_edges`, `_pdb_scope_edges_undirected`, `_pdb_scope_nodes`,
`_pdb_visible_topology` and `_pdb_visible_edges`.  Any other function still
needs its own ruling here.

The SQL and PL/pgSQL graph readers scan these in place of the tables.
PostgreSQL inlines a SQL set-returning function into the calling query
only when it has no `SET` clause.  With the clause, a caller's qualifier
(`WHERE from_node = $1`) could not reach the table's indexes, and every
call would read the whole graph.  They qualify because they meet every
condition:
- each is LANGUAGE sql, STABLE, SECURITY INVOKER and not STRICT, which
  are the conditions for inlining;
- every name the body resolves is schema-qualified: the tables and
  functions as `plexaridb.<name>` and every operator as
  `OPERATOR(pg_catalog.<op>)`;
- no SECURITY DEFINER function calls one, directly or through a reader,
  so the row security applied is always the caller's;
- a comment at their declarations says why they have no clause.

`scripts/check-sql-edge-scope.sh` holds all four conditions.  Its teeth
in `check-rule-teeth.sh` show that it fails on each of these:
- a helper made STRICT;
- a helper given a `SET` clause;
- an unqualified relation or operator;
- a definer reaching a helper.

`plexaridb_multigraph` plants `pdb_edge_scope` and `pdb_node_graphs` in
the caller's temporary schema and an `=` operator ahead of `pg_catalog`,
and shows the answers unchanged.

The helpers apply graph membership and the both-ends rule the same way
the C readers do.  They are not a confidentiality boundary: a caller's
own qualifier can run on a row before the end probe does
(`plexaridb_rls_node_only` records the ordering case).  The writers,
administration functions, integrity checks and storage reports are not
row security aware ([graph model](/concepts/graph-model/#sql-functions-and-graph-scope)).

### Tier 2 — reviewer question
For every new `CREATE FUNCTION` or `CREATE OR REPLACE FUNCTION`:
- **Does the function definition include `SET search_path = ...` in
  its options?**  Example:
  ```sql
  CREATE FUNCTION foo() RETURNS int
  LANGUAGE plpgsql
  SET search_path = pg_catalog, pg_temp
  AS $$ ... $$;
  ```
- If the function is `SECURITY DEFINER`: this is **REQUIRED**, not
  optional.

### Tier 3 — AI-agent
The pgspot output is the data source.  Agent prompt:
> "Run `make audit-pgspot`.  For each PS005 hit, check whether the
> function is SECURITY DEFINER.  Flag those as high-severity; flag
> SECURITY INVOKER hits as medium.  Report new vs pre-existing."

### Fix template
```sql
CREATE OR REPLACE FUNCTION pdb_foo(args)
RETURNS ret
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp   -- <-- add this
AS $$
    -- function body
$$;
```

### Status (2026-05-19): full sweep complete

`tools/add_search_path.py` swept BOTH the extension source files
AND the runtime module source files, adding `SET search_path =
plexaridb, pg_catalog, pg_temp` to every `CREATE OR REPLACE FUNCTION`
that didn't already have it.

Total functions modified:
- **837** across `sql/extension/001-018_*.sql` (baked into the
  `plexaridb--0.1.0.sql` extension SQL, loaded by `CREATE EXTENSION`)
- **1970** across `sql/modules/{core,utilities,extensions,advanced}/*.sql`
  (loaded at runtime by `scripts/setup_db.sh`)
- **Total: 2807 functions secured**

Schema order rationale: **plexaridb FIRST**, then `pg_catalog`, then
`pg_temp`.
- `plexaridb` first lets existing unqualified `pdb_*` references
  continue to resolve to the extension's own tables/functions — no
  large-scale code change required.
- Only the extension owner can CREATE in `plexaridb` (per PG schema
  ownership) → an unprivileged attacker cannot use the schema as a
  shadowing vector.
- `pg_catalog` is second; we verified zero plexaridb functions
  shadow a pg_catalog builtin (no `CREATE FUNCTION plexaridb.now`,
  `.cast`, etc.).
- `pg_temp` is last; attacker controls their own pg_temp but it's
  looked up after both.

This is more permissive than pgspot's strict
`SET search_path = pg_catalog, pg_temp` (which would force qualifying
~3500 references across SQL and C source).  The form we chose is
the standard pattern for PG extensions with their own schema and is
**equivalent in actual attack-resistance** for our threat model.

pgspot will still report the PS005 search_path hits (183 in the
current extension SQL) plus PS003/PS004 on each of the 11 SECURITY
DEFINER trigger maintainers, because it strict-checks for exactly
`pg_catalog, pg_temp`.  These are expected noise for our chosen form.
The crucial point for the DEFINER functions: all 11 carry
`SET search_path = plexaridb, pg_catalog, pg_temp`, so even though
they run as the table owner, an unprivileged caller cannot influence
their name resolution — `plexaridb` is owner-only and `pg_temp` is
last.  `scripts/ci/lint.sh` enforces this: it parses every SECURITY
DEFINER function body and **fails the build** if one lacks the
plexaridb-first search_path, so a new unguarded definer can't slip in.

C-side SPI calls that issue DDL (`CREATE TABLE`, `DROP TABLE`) now
qualify with `plexaridb.` explicitly:
- `src/engine/algorithms/traversal/dijkstra.c` (pdb_sp_landmarks)
- `src/engine/storage/plexaridb.c` (pdb_matview_*)
- `sql/extension/010_sql_functions.sql` (pdb_graph_projections)

### Related pgspot findings — `CREATE ... IF NOT EXISTS` / `CREATE OR REPLACE`

`make audit-pgspot` also reports PS011 (unsafe sequence creation),
PS012 (unsafe table creation), and PS015 (unsafe view creation) on
the extension SQL.  pgspot's own documentation confirms these are
**mitigated by PostgreSQL ≥ 14.5**:

> "PostgreSQL versions 14.5+, 13.8+, 12.12+, 11.17+ and 10.22+ will
> block the CREATE IF NOT EXISTS in an extension script if the
> statement would replace an object not belonging to the extension
> which will prevent exploitation in an extension context."

PlexariDB targets PG 14-18.  All currently supported PG branches are
well past 14.5, so PS011/12/15 are not exploitable in any release
the operator can install.  No code change needed; documented here
so future audits don't relitigate.

If we ever need to support a PG version older than 14.5 (we don't
today), revisit by either dropping `IF NOT EXISTS` from extension
SQL or pinning the minimum PG version.

---

## SEC-15 — Sensitive info leak via errors + heap-release hygiene

**Severity:** medium (information disclosure to authenticated low-privilege client).
**CWE:** [CWE-209](https://cwe.mitre.org/data/definitions/209.html) (Sensitive Info in Errors), [CWE-226](https://cwe.mitre.org/data/definitions/226.html) (Sensitive Info Not Removed Before Reuse), [CWE-244](https://cwe.mitre.org/data/definitions/244.html) (Improper Clearing of Heap Memory Before Release).
**Status:** fixed in commit 9968bbe3.

### TL;DR
Two failure modes:

1. **PG error messages leak schema and data.** When an SPI call fails
   with an unexpected status (5xx-class), the raw `PQresultErrorMessage`
   contains table names, column names, constraint names, and sometimes
   the actual data values that triggered the error.  Returning this to
   the client leaks the schema layout and some user data.

2. **Auth secrets persist in memory past shutdown.** `auth_api_key` and
   `auth_jwt_secret` strdup'd at server start sit in the heap until
   the process exits.  A core dump, swap-file leak, or post-mortem
   memory scrape can recover them.

### Tier 1 — automated
None — both are class-of-fix decisions, not regex-detectable.

### Tier 2 — reviewer
For each new code path that returns a `PGresult` error to a client:
- **Does it pass 4xx messages through (the client caused them and
  needs the detail) and log a 5xx message server-side, answering the
  client with a generic one?**  (The REST API's `rest_error_pg` did
  this; it was removed on 2026-11-07 with the REST API.)

For each new auth-secret-holding allocation:
- **Is there a matching `explicit_bzero` + `free` in the shutdown path?**

### Tier 3 — AI-agent
Agent prompt:
> "Walk every site in bolt/src/ that answers a client with a
> PostgreSQL error (`map_error` in session.rs and its callers).
> Identify any that sends DETAIL, HINT or a server-class message
> verbatim.  Identify every place an auth secret is held and whether
> it is cleared when no longer needed."

### Fix template

Heap hygiene at shutdown:
```c
if (auth_jwt_secret) {
    explicit_bzero((char *) auth_jwt_secret, strlen(auth_jwt_secret));
    free((char *) auth_jwt_secret);
    auth_jwt_secret = NULL;
}
```

### Current state of the Bolt server
- Errors: `map_error` in `bolt/src/session.rs` answers the client with
  a PostgreSQL error's primary message only, never its DETAIL or HINT
  (a DETAIL may echo data).  It does not replace the message of a
  server-class error with a generic one.
- Secrets: the API keys and the JWT secret are held for the life of
  the process (`bolt/src/config.rs`, `bolt/src/auth.rs`) and are not
  cleared from memory at exit.

---

## SEC-16 — SECURITY DEFINER admin function without caller-privilege check

**Severity:** critical (authenticated low-privilege user → arbitrary GRANT or RLS bypass).
**CWE:** [CWE-862](https://cwe.mitre.org/data/definitions/862.html) (Missing Authorization), [CWE-269](https://cwe.mitre.org/data/definitions/269.html) (Improper Privilege Management), [CWE-639](https://cwe.mitre.org/data/definitions/639.html) (Authorization Bypass Through User-Controlled Key).
**Affects:** any SECURITY DEFINER function that performs privileged operations (GRANT, REVOKE, CREATE POLICY, ALTER TABLE … RLS, INSERT into a privilege-tracking table).
**Found:** session audit, May 2026 — `sql/modules/advanced/enterprise.sql`.

### TL;DR
A `SECURITY DEFINER` plpgsql function runs with the **function owner's**
privileges (typically the extension installer, often `postgres`).
Inside the function, `current_user` is the OWNER, so a naïve
`current_setting('is_superuser') = 'on'` check ALWAYS passes —
defeating the check entirely.

If the function performs a privileged action and doesn't explicitly
check the **session user's** authorization, ANY authenticated user
who can EXECUTE the function can escalate to the privileges that
action confers.

We found 9 such functions in `enterprise.sql`:
- `pdb_grant_label` / `pdb_revoke_label`
- `pdb_grant_relationship` / `pdb_revoke_relationship`
- `pdb_mask_property` / `pdb_unmask_property`
- `pdb_security_audit`
- `pdb_enable_graph_rls` / `pdb_disable_graph_rls`
- `pdb_refresh_rls_policies`

A tenant calling `pdb_grant_label('myself', 'AdminLabel', 'ALL')`
would grant themselves access to a label they had no right to see.

**A `session_user` check assumes a direct login.**  Behind a pool that
logs in once (often as a superuser) and switches to the client's role
with `SET ROLE` -- the Bolt server does -- `session_user` is the
pool login, so a body check that reads it admits every role the pool
switches to.  The body check is defense in depth.  The control is the
function's EXECUTE grant, which PostgreSQL checks as `current_user`: every
administrative definer is withheld from PUBLIC and granted to
`pdb_grant_admin` and `pg_database_owner` (enterprise/sql/990_admin_acl.sql),
and every SIEM worker function is withheld and granted to the roles that
run it.  The admit-set of the body check, in one helper
(`pdb_is_grant_admin()`), is a superuser, a member of `pdb_grant_admin`,
or a member of `pg_database_owner`.

The same holds for `pdb_break_glass_close()`: its actor is
`session_user`, so the close guard holds for direct logins only.  Behind
a `SET ROLE` pool every switched role is the same actor and can close
another's marker.

### Tier 1 — automated
`scripts/check-definer-functions.sh` lists every SECURITY DEFINER function
with its class -- trigger, withheld, withheld+guarded, granted, public --
and the reason it runs as its owner; `test/sql/plexaridb_definer_functions.sql`
holds the installed catalog to the list (PUBLIC executes a definer exactly
when its class is public; administrative ones are granted to
`pdb_grant_admin` and `pg_database_owner`; every one pins `search_path`).
A withheld+guarded function's body also calls `pdb_check_grant_admin()`.

### Tier 2 — reviewer question
For every new `SECURITY DEFINER` function:
- **Does the function perform a privileged operation** (GRANT,
  REVOKE, CREATE POLICY, INSERT into a privilege table, RLS toggle)?
- **Does it call `pdb_check_grant_admin()` (or check `session_user`)
  as its first statement**, before any side effect?
- **Does `current_user` show up inside the function?**  If yes,
  remember it's the function OWNER, not the caller.  Use
  `session_user` for authorization decisions.

### Tier 3 — AI-agent / threat model
Agent prompt:
> "List every SECURITY DEFINER function in sql/modules/.  For each,
> determine: does it perform a state-changing operation that the
> caller could exploit?  Does it check session_user authorization
> as the first body statement?  Identify the privilege escalation
> path if the check is missing."

### Fix template

Authorization helper (already added to `enterprise.sql`):
```sql
CREATE OR REPLACE FUNCTION pdb_check_grant_admin()
RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
DECLARE
    v_session_user TEXT := session_user;
    v_is_super     BOOLEAN;
BEGIN
    SELECT rolsuper INTO v_is_super FROM pg_roles WHERE rolname = v_session_user;
    IF v_is_super THEN RETURN; END IF;
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'pdb_grant_admin')
       AND pg_has_role(v_session_user, 'pdb_grant_admin', 'MEMBER') THEN
        RETURN;
    END IF;
    RAISE EXCEPTION 'permission denied: session_user % is not a superuser and not a member of pdb_grant_admin', v_session_user
        USING ERRCODE = '42501';
END;
$$ LANGUAGE plpgsql STABLE;
```

Every admin function calls it first:
```sql
CREATE OR REPLACE FUNCTION pdb_grant_label(...)
RETURNS VOID
SET search_path = plexaridb, pg_catalog, pg_temp
AS $$
BEGIN
    PERFORM pdb_check_grant_admin();  /* SEC-16 / CWE-862 */
    -- ... rest of body
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;
```

### Also fixed: pdb_apply_property_mask used current_user incorrectly

`pdb_apply_property_mask` (then SECURITY DEFINER) was using
`current_user` to look up masks — which means the lookup was always
against the function owner (typically postgres → superuser → mask
bypassed → properties never masked).  It was first fixed to use
`session_user`.  It now runs with the caller's rights and applies the
masks of both `current_user` and `session_user`, read through the
`pdb_my_property_masks` barrier view, so `SET ROLE` can only add masks
(enterprise/docs/property-masking.md).

### Currently safe
- `sql/modules/advanced/enterprise.sql`: 9 SECURITY DEFINER admin
  functions all gated by `pdb_check_grant_admin()`.
- `pdb_apply_property_mask`: runs with the caller's rights and keys
  the masks on both `current_user` and `session_user`.
- `sql/extension/`: 11 SECURITY DEFINER functions in the core
  extension — the `_pdb_*_maintain_*` aux-table trigger maintainers,
  which run as the table owner so tenant roles need zero direct grants
  on the junction/count tables.  All 11 carry
  `SET search_path = plexaridb, pg_catalog, pg_temp`; none takes
  caller-supplied input, none is an admin entry point.  Enforced by
  `scripts/ci/lint.sh` (fails the build on a definer missing that path).

### Operator note: granting access to admin functions

By default, only superusers can call `pdb_grant_label` etc.  To
delegate to a non-superuser admin role:
```sql
CREATE ROLE pdb_grant_admin NOINHERIT;
GRANT pdb_grant_admin TO admin_user;
GRANT EXECUTE ON FUNCTION pdb_grant_label(text, text, text)
    TO pdb_grant_admin;
```
Members of `pdb_grant_admin` can call the function; non-members
are rejected with `permission denied`.

---

## SEC-17 — Driver / MCP / deploy: SQL+Cypher injection, plaintext password in args

**Severity:** high (LLM/AI tool callers can compose injection payloads;
container password visible in `ps`).
**CWE:** [CWE-89](https://cwe.mitre.org/data/definitions/89.html) (SQL Injection), [CWE-94](https://cwe.mitre.org/data/definitions/94.html) (Code Injection — Cypher), [CWE-798](https://cwe.mitre.org/data/definitions/798.html) (Hard-coded / Plaintext Credentials), [CWE-319](https://cwe.mitre.org/data/definitions/319.html) (Cleartext Transmission).
**Affects:** `drivers/python/`, `deploy/k8s/`, `deploy/helm/`.  At the
time of the fix also the MCP server and the LangChain and LlamaIndex
drivers, which have since left this repository for the graphrag
sister repository; items 1, 2 and 2b below are the record of that
fix, and the checks after them apply to what remains here.

### TL;DR
Several auxiliary surfaces (MCP server, LangChain driver, Kubernetes
deploy manifests) had not been audited until the May 2026 sweep
extended past `src/` + `sql/extension/` + `sql/modules/`.  Findings:

1. **MCP server (`drivers/mcp/plexaridb_mcp/server.py`)** — multiple
   f-string SQL composition sites where LLM-supplied
   `labels`/`metric`/`property_filters`/`node_type`/`edge_types`/
   `vertex_collections`/`direction` were interpolated raw into SQL.
   Switched all to parameterized `psycopg2` calls + value whitelisting
   for identifier-position arguments (algorithm name, metric).

2. **LangChain driver (`drivers/langchain/langchain_plexaridb/graph.py`)**
   — Bolt-mode `add_graph_documents` built Cypher with f-string
   interpolation of `id` (user input from `node.id` / `rel.source.id`).
   The custom `_escape` function escapes `\\` and `'` but NOT
   Cypher's `\u{27}` Unicode escape — a label or id like
   `\u{27}; MATCH (n) DETACH DELETE n` breaks out of the string
   literal.  Switched to Cypher parameters (`session.run("...
   $id ...", {"id": value})`); `_escape` retained with a docstring
   warning recommending parameters over string escaping.

2b. **LlamaIndex driver (`drivers/llamaindex/llama_index/graph_stores/plexaridb/`)**
   — same CWE-94 class as langchain.  Both `plexaridb.py` (legacy
   `GraphStore`) and `property_graph.py` (newer
   `PropertyGraphStore`) had f-string Cypher composition through the
   same broken `_escape`.  Additional bug: `query()` and
   `structured_query()` accepted a `param_map` but **didn't pass it**
   — callers thinking they were using parameters were actually
   sending raw queries.  Refactored both files to use Cypher
   parameters everywhere; `param_map` now plumbed through.  Same
   `_sanitize_label` reject-on-control-chars hardening.

3. **Python driver (`drivers/python/plexaridb/driver.py`)** — TLS
   defaulted to OFF unconditionally.  Changed default to: TLS off
   for localhost (typical dev), TLS on for any remote host.  Either
   default can be overridden explicitly.

4. **k8s manifests (`deploy/k8s/statefulset.yaml`,
   `deploy/helm/plexaridb/templates/statefulset.yaml`)** — Postgres
   password was passed on the command line as part of the connstr
   (`--pg-connstr "... password=$(POSTGRES_PASSWORD)"`).  This makes
   it visible in `ps -ef` output and `/proc/<pid>/cmdline` to any
   process in the same PID namespace.  Switched to env var:
   `plexaridb-bolt` reads `PLEXARIDB_PASSWORD` (already supported by
   the bolt server, mapped via `secretKeyRef` to the existing
   `POSTGRES_PASSWORD` secret).

5. **k8s `secret.yaml`** — placeholder password "changeme" → renamed
   to "CHANGE_ME_BEFORE_DEPLOY" and added a header warning about
   not applying as-is in production.  Helm chart already had
   `required` template enforcement, which is the better pattern.

6. **k8s `securityContext`** — added pod-level `runAsNonRoot`,
   `seccompProfile: RuntimeDefault`, and per-container
   `allowPrivilegeEscalation: false` + `capabilities.drop: [ALL]`.
   Bolt sidecar additionally gets `readOnlyRootFilesystem: true`.

### Tier 1 — automated
Grep:
```bash
# F-string SQL composition
grep -rE 'f"[^"]*\{[^}]*\}[^"]*(SELECT|FROM|WHERE|INSERT|UPDATE|DELETE|CREATE)' drivers/

# Plaintext password in container args
grep -rE 'password=\$\(POSTGRES_PASSWORD\)|password=\$\{POSTGRES_PASSWORD' deploy/

# Insecure pod defaults
grep -rE 'runAsNonRoot' deploy/ | grep -v "true" || echo "MISSING runAsNonRoot"
```

### Tier 2 — reviewer
- For every new Python or Rust driver method that builds SQL:
  **uses parameterized query (`%s`/`$1`/`$id`) — not f-string interpolation?**
- For every new Cypher composition (Bolt mode):
  **uses `session.run("... $param ...", {"param": value})` — not f-string?**
- For every new k8s manifest:
  **password sourced via `env: valueFrom: secretKeyRef` (not command args)?**
  **`securityContext.runAsNonRoot: true`?**

### Tier 3 — AI-agent / threat model
Agent prompt:
> "Walk every driver/* and deploy/* file.  For each, identify any
> SQL/Cypher built by string concatenation or f-string formatting
> with user-supplied input.  Identify any credential passed via
> command-line argument that should be an env var or mounted file."

### Fix template

**Python driver — SQL parameterization:**
```python
# Bad: f-string interpolation
sql = f"SELECT * FROM pdb_vector_search({vec_literal}, {k}, '{metric}')"

# Good: parameterized
sql = "SELECT * FROM pdb_vector_search(%s::REAL[], %s, %s)"
rows = _query(sql, params=(vec, k, metric))
```

**Cypher driver — query parameters:**
```python
# Bad: f-string Cypher
session.run(f"MATCH (n {{id: '{_escape(id)}'}}) RETURN n")

# Good: Cypher parameters
session.run("MATCH (n {id: $id}) RETURN n", {"id": id})
```

**k8s — env var instead of command arg:**
```yaml
# Bad: visible in `ps`
args:
  - --pg-connstr
  - "host=... password=$(POSTGRES_PASSWORD)"

# Good: env-only
args:
  - --pg-connstr
  - "host=..."
env:
  - name: PLEXARIDB_PASSWORD
    valueFrom:
      secretKeyRef:
        name: plexaridb-secret
        key: POSTGRES_PASSWORD
```

### Operator note
After upgrading: existing k8s deployments will continue to work
(the env var path is additive — the password env was already
injected via `envFrom`).  Helm users should re-run `helm upgrade`
to pick up the connstr change.

---

## SEC-19 — sql/modules: `%s` SQL injection + `quote_literal`-as-shell-quote OS-command injection

### TL;DR
Two recurring patterns in `sql/modules/` flow attacker-controllable text
into either SPI or `COPY ... FROM PROGRAM` without proper escaping:

1. **SQL injection via `%s` on identifiers** — e.g. `EXECUTE format('DROP
   FUNCTION IF EXISTS pdb_udf_%s(...)', p_name)`. Direct injection if
   `p_name` is caller-controlled; second-order injection if it's read
   back from a row a less-privileged session previously inserted.
2. **OS-command injection via SQL `quote_literal()` used as shell quote**
   — e.g. `'curl ... ' || quote_literal(p_url)` then `COPY ... FROM
   PROGRAM`. SQL doubles `'` → `''`; the shell parses `''` as two
   adjacent strings, so an embedded `'` ends the argument rather than
   escaping it.

Both are gated by Postgres ACL today: SECURITY DEFINER admin functions
land under SEC-16, and `COPY FROM PROGRAM` requires superuser on PG ≥ 11.
But a future SECURITY DEFINER wrapper around either path would escalate
to arbitrary SQL / shell as superuser, so they need defense-in-depth.

### Tier 1 — automated
- Grep for `EXECUTE format(.*%s.*\b(p_|v_)\w+` in `sql/modules/` —
  flags identifier-shaped interpolation; manual triage required.
- Grep for `quote_literal\(.*\)` inside any string that ultimately flows
  into `FROM PROGRAM` — there is no built-in detector; rely on review.

### Tier 2 — reviewer question
> Does this `EXECUTE format()` interpolate any identifier-like text with
> `%s`? If so, is the input validated against `^[a-zA-Z_][a-zA-Z0-9_]*$`
> (or schema-qualified equivalent), or quoted with `%I`?

> Does this `COPY ... FROM PROGRAM` interpolate any text that comes from
> a user (URL / path / message)? If so, is it escaped with
> `pdb_shell_quote()` rather than `quote_literal()`?

### Tier 3 — AI-agent / cross-file
Trace each `%s` site to its source. Three legitimate exemptions:

- **Numeric scalars**: `%s` of `INTEGER`/`NUMERIC`/`BIGINT` parameters
  is safe — PG renders only digits. Annotate the call site if not
  obvious from the surrounding declaration.
- **Whole-query inputs**: `pdb_explain(p_query TEXT)` and similar
  diagnostic helpers take an entire SQL query as the input and run it
  as the caller. There is no separate target to inject into; this is
  the documented contract, equivalent to running the query via psql.
- **Body of a CREATE FUNCTION**: `pdb_define_function(p_body TEXT)`
  takes arbitrary SQL as the function body — that is the feature.
  Validate the NAME / RETURN TYPE / PARAM NAMES but not the body.

### Repro (post-fix; would have hit pre-fix)
```sql
-- SQL injection via pdb_drop_function:
INSERT INTO pdb_user_functions(func_name, param_names, body)
  VALUES ($$evil; DROP TABLE pdb_nodes; --$$, '{}', 'SELECT 1');
SELECT pdb_drop_function($$evil; DROP TABLE pdb_nodes; --$$);
-- pre-fix: pdb_nodes is dropped.
-- post-fix: ERROR: invalid function name

-- OS injection via pdb_csv_fetch_url:
SELECT pdb_csv_fetch_url($$https://x' ; touch /tmp/owned ; echo '$$);
-- pre-fix: /tmp/owned created (gated by COPY FROM PROGRAM superuser).
-- post-fix: ERROR: URL contains shell-special characters
```

### Fix template
**Identifier interpolation:**
```sql
-- before
EXECUTE format('DROP FUNCTION IF EXISTS pdb_udf_%s(...)', p_name);

-- after: validate shape + use %I
IF p_name !~ '^[a-zA-Z_][a-zA-Z0-9_]*$' THEN
    RAISE EXCEPTION 'invalid function name: %', p_name;
END IF;
EXECUTE format('DROP FUNCTION IF EXISTS pdb_udf_%I(...)', p_name);
```

**Shell argument:**
```sql
-- before
v_cmd := format('curl ... %s', quote_literal(p_url));

-- after: use the POSIX shell-quote helper
v_cmd := format('curl ... %s', pdb_shell_quote(p_url));
```

`pdb_shell_quote(TEXT)` lives in `sql/modules/utilities/core.sql` and
emits `'...'` with embedded `'` rewritten to `'\''`.

### Currently-locked sites
- `pdb_define_function` / `pdb_drop_function` — name + return-type +
  param names validated; body intentionally unrestricted.
- `pdb_csv_fetch_url` — URL must match `^https?://` and contain no
  shell metacharacters; curl args use `pdb_shell_quote`.
- `pdb_csv_extract_zip` — zip path + entry name validated; the inline
  Python script is still single-quote-spliced (the validation prevents
  breakout). TODO: rewrite to use argv via `python3 -c "..." arg1 arg2`.
- `pdb_csv_extract_gzip` — path validated; gunzip args use
  `pdb_shell_quote`.
- All `rm -f` cleanup paths in `pdb_load_csv_from_url` / `pdb_load_csv_from_zip`
  use `pdb_shell_quote` (defensive; `v_local_path` is server-internal).

### Related
- [SEC-11](#sec-11) — same "hand-rolled `'`-doubler" anti-pattern on
  the C side.
- [SEC-16](#sec-16) — if any of these functions later acquire
  `SECURITY DEFINER`, the injections escalate to caller-of-owner.
- [SEC-17](#sec-17) — same injection class in the driver layer.

---

## SEC-20 — Integrity / authz control fails OPEN on an edge case

**Severity:** high (a security control silently stops enforcing under a
reachable state, so tampering / unauthorized access goes undetected).
**CWE:** [CWE-636](https://cwe.mitre.org/data/definitions/636.html) (Not Failing
Securely — 'Failing Open'), [CWE-754](https://cwe.mitre.org/data/definitions/754.html)
(Improper Check for Unusual or Exceptional Conditions).
**Affects:** any control that *enforces* something — audit tamper/truncation
detection, RLS predicate construction, an authz gate, a signature/seal check.
**Found:** session audit, June 2026 — `enterprise/sql/200_audit_integrity.sql`
per-shard seal verification.

### TL;DR
A security control is wrapped in a condition, and one branch of that condition
**skips the check entirely instead of failing closed.** The happy path enforces;
an edge case (a NULL column, a missing record, an older format version, an empty
set) silently does *nothing* — and "does nothing" for an enforcement control
means "allows."

The found instance: `pdb_audit_verify`'s tail-truncation check was gated on
`shard_tips IS NOT NULL`. A verified seal whose `shard_tips` was NULL (a seal
recorded before the per-shard format, or one an upgrade left behind) fell
through the `IF` and ran NO truncation check at all — so a truncated audit log
verified as `ok`. The fix added an `ELSE` branch that falls back to the global
`sealed_max_id > MAX(id)` check: still enforcing, just coarser.

This is distinct from SEC-16 (a control that is *absent*). Here the control
*exists* but is *bypassed* on a reachable input.

### Tier 1 — automated
No clean grep — failing-open is semantic. But a useful heuristic for review
targets:
```bash
# Enforcement checks gated on a nullable/optional condition:
grep -rnE "IS NOT NULL|IS NULL|COALESCE|= 'v[0-9]'|FOUND" \
    enterprise/sql/ sql/ | grep -iE "verify|seal|truncat|rls|policy|grant|auth|check"
```
For each, ask whether the *negative* branch fails closed or silently skips.

### Tier 2 — reviewer questions
1. **Enumerate the branches.** For each `IF`/`CASE`/early-return guarding a
   security control, what happens on the FALSE/ELSE/NULL/empty path? If the
   answer is "the check doesn't run," that is a fail-open unless the skipped
   state is provably safe.
2. **Is the edge state reachable?** NULL columns from an older schema, a missing
   row, an unknown version tag, an empty result set, a disabled feature — can a
   real (or attacker-influenced) state hit the skip branch?
3. **Does it degrade or disable?** Failing to a *coarser* enforcement (global
   instead of per-shard) is acceptable; failing to *no* enforcement is the bug.
4. **Version/format gates.** A `version <> 'N'` or `IS NOT NULL` format check
   must reject or fall back, never silently pass. (Same shape as SEC-06's
   missing-alg JWT bypass, generalized beyond JWT.)

### Fix template
Give every enforcement guard an explicit closed default:
```sql
IF <modern precondition> THEN
    <full check>;
ELSE
    <fall back to a coarser check, OR raise/return 'cannot verify'>;
    -- never: fall through and enforce nothing
END IF;
```

### Related
- [SEC-06](#sec-06) — JWT missing-alg check is a fail-open of the signature
  control; SEC-20 is the same failure generalized to any enforcement.
- [SEC-16](#sec-16) — control *absent* (no gate) vs SEC-20 control *bypassed*.
- [SEC-13](#sec-13) — RLS coverage gaps are a fail-open of row visibility.

---

## SEC-21 — A relation the engine opens by name resolved outside the extension's schema

**Severity:** high (a role that can create in `public` replaces or empties
graph data; the node table keeps its rows only in the store).
**CWE:** [CWE-427](https://cwe.mitre.org/data/definitions/427.html) (Uncontrolled
Search Path Element).
**Affects:** C code that opens one of the extension's relations by name —
`get_relname_relid`, `LookupExplicitNamespace`, `RangeVarGetRelid`.
**Found:** review pass, September 2026 — the store build (`graph_store.c`).

### TL;DR
The build resolved `pdb_nodes` and `pdb_edges_topology` as
`get_relname_relid(name, InvalidOid)`, then `public`, then `plexaridb`.  A
lookup in namespace 0 never matches, so `public` came first.  `CREATE` on
`public` belongs to the database owner on PG15+ and to every user on PG14,
and `pdb_graph_store_build()` is callable by anyone.

On a PG 16 dev database, `CREATE TABLE public.pdb_nodes (LIKE
plexaridb.pdb_nodes)`, left empty, followed by one build, removed every
node from `plexaridb.pdb_nodes` for good: `pdb_nodes` is a store-backed
table, and the store is the only copy.  A row planted in the public table
read back as a row of the extension's table, and survived the plant's drop.

The janitor runs the same build as the bootstrap superuser in every
database with a store.

A schema a session names is the same hole.  `plexaridb.schema_name` was
settable by any role (it is removed; the extension's schema is the one
`pg_extension` records), and the label-count commit resolved
`pdb_label_counts` through it.  That commit writes as the role that
staged the deltas, which is the table's owner when the `SECURITY DEFINER`
count triggers staged them, so the owner's write would land in whatever
schema the session named.  The node-epoch bump and read, which every
session's mirror follows, resolved the same way.

### Tier 1 — automated
`scripts/check-store-relation-lookup.sh` (gate step 4b10, and section 14
of `scripts/ci/audit.sh`) fails on any of these under `src/`:

- `LookupExplicitNamespace("public"`;
- `get_relname_relid(..., InvalidOid)`;
- an operator or function looked up by a bare name;
- the removed `plexaridb.schema_name` setting, anywhere in `src/`,
  `sql/` or `enterprise/`.

The regress pins in `plexaridb_graph_store` (W224) check two things:

- copies of both tables planted in `public`, with a marker row each, and
  a build reads neither marker;
- a node written while the setting names a schema that does not exist
  still counts in the extension's `pdb_label_counts` and bumps its epoch.

### Tier 2 — reviewer questions
1. Does this code open a relation by name?  Through `pdb_relid()`?
2. Is there a fallback schema after the first lookup?  A fallback is the
   bug: a missing extension table is an error, not a search.
3. Does the lookup run in a background worker, or in a function any role
   can call?  Then the answer to 1 must be yes.

### Fix template
```c
Oid relid = pdb_relid("pdb_nodes");     /* the schema pg_extension records */

if (!OidIsValid(relid))
    ereport(ERROR, (errcode(ERRCODE_UNDEFINED_TABLE),
                    errmsg("pdb_nodes not found in the extension's schema")));
```

### Related
- [SEC-22](#sec-22) — the same boundary for names SQL resolves through
  `search_path`.
- [SEC-14](#sec-14) — a function declaration without `SET search_path`.

---

## SEC-22 — A C path sets `search_path` with `public` ahead of `pg_catalog`, or re-paths a pinned function

**Severity:** high (an operator, function or aggregate a role created in
`public` runs with the privileges of whoever runs the statement — the
bootstrap superuser in a background worker).
**CWE:** [CWE-426](https://cwe.mitre.org/data/definitions/426.html) (Untrusted
Search Path).
**Affects:** `SPI_execute("SET LOCAL search_path = ...")` and helpers that
set a path (`pdb_ensure_schema_path()`), in workers and in functions whose
declaration pins `search_path`.
**Found:** review pass, September 2026 — the janitor's fold, the store
build, `pdb_cypher`.

### TL;DR
SEC-14 pins a function's `search_path` in its declaration.  A C path that
runs `SET LOCAL search_path` inside the function replaces the pin for the
rest of the call, and the replacement put `public` ahead of `pg_catalog`.
Three places did this:

- **The janitor's fold** set `plexaridb, public, pg_catalog` as the
  bootstrap superuser, then ran `SELECT count(*) FROM pdb_graphs`.  A
  `public.count(*)` aggregate would have run as superuser.  This needs
  `plexaridb.segmented_store = on`.
- **`pdb_ensure_schema_path()`** set `<schema>, public, pg_catalog`.  The
  store build, `pdb_cypher`, and the slow-query logger inside
  `pdb_cypher` each called it, and all three are pinned
  `plexaridb, pg_catalog, pg_temp`.

### Tier 1 — automated
`scripts/check-spi-search-path.sh` (gate step 4b11, and section 14 of
`scripts/ci/audit.sh`) fails in three cases:

- a `search_path` literal under `src/` that lists `public` ahead of
  `pg_catalog`;
- `public` named in a background worker's path;
- a `pdb_ensure_schema_path()` call in a C function that a pinned SQL
  declaration reaches, directly or through a chain of static helpers in
  the same file.

The regress pin reads `proconfig` of the build and fold functions.

### Tier 2 — reviewer questions
1. Does this code set `search_path`?  In a worker, it names the
   extension's schema, `pg_catalog` and `pg_temp`, and nothing else.
2. Is the enclosing function, or any function that reaches it, declared
   with `SET search_path`?  Then it sets none of its own.
3. Does any unqualified name run as a role other than the one that could
   create it?  Workers run as the bootstrap superuser.

### Fix template
```c
/* in a worker, or anywhere a pin does not already cover it */
SPI_execute("SET LOCAL search_path = plexaridb, pg_catalog, pg_temp", false, 0);
```
```sql
CREATE OR REPLACE FUNCTION pdb_foo() RETURNS ...
SET search_path = plexaridb, pg_catalog, pg_temp   -- and no re-path in C
AS 'MODULE_PATHNAME', 'pdb_foo' LANGUAGE C;
```

### Related
- [SEC-14](#sec-14) — the declaration's pin this class undoes.
- [SEC-21](#sec-21) — relations opened by name from C.

---

## SEC-23 — A cache key built from statement text written bare

**Severity:** high where one backend serves more than one principal (the
Bolt server's pool): another principal's statement runs, under its own
role, a plan a client planted -- reading or writing the names (labels,
properties, graphs) that client chose. Medium where a backend serves one
principal (a statement answers with another statement's plan).
**CWE:** [CWE-116](https://cwe.mitre.org/data/definitions/116.html) (Improper
Encoding or Escaping of Output).
**Affects:** any cache, dedup or equality key that concatenates fields of
the input with its own punctuation. The found instance is the Cypher plan
cache's structural fingerprint (`fp_node`, `src/query/cypher/cypher_query.c`).
**Found:** plan-cache review, October 2026.

### TL;DR
A key that writes text from the input between its own delimiters is
ambiguous when the text can hold those delimiters. A Cypher backtick name
holds anything, so the plan cache keyed `RETURN n.a.b` and
``RETURN n.`a.b` `` alike, and the label `` `A:B` `` like the labels `A`
and `B`: the second statement ran the first's plan. A collision also
turns an error into rows: an unknown function, procedure or graph whose
backtick name spells the first statement's key answered with the first's
rows.

The cache is per backend, but a backend can serve more than one
principal: the Bolt server's pool hands a backend to successive clients
(`bolt/src/pool.rs`), each under its own role (`set_config('role', ...)`,
`bolt/src/sql.rs`), and `DISCARD ALL` on return does not clear the
cache, which keeps no role in its key. A client that knows another's
statement text can plant the plan that statement then runs.

### Tier 1 — automated
`scripts/check-fingerprint-fields.sh` fails when a function over a
`FingerprintCtx` writes to the fingerprint anything but a constant, an
`fp_intern()` name, or text through `fp_quote()`; when the buffer is
aliased, used by a macro or in a positional conversion; and when
`fp_quote()` is missing or no longer escapes both `'` and `\`.
`scripts/ci/audit.sh` runs it (section 15).

### Tier 2 — reviewer questions
1. Does the change add a field to a cache or equality key? Can the input
   choose its text (a backtick name, a string value, a procedure or graph
   name)?
2. Is the field quoted or length-prefixed, so where it ends does not depend
   on what follows it?
3. Can two different inputs reach one key by moving text between a name and
   the structure around it?

### Tier 3 — AI-agent / threat-model
For each key builder, list every field written from the input and build a
pair: a first statement, and a second whose name or string spells the
first's structure. Run them in one session, the second after the first,
against the second alone. Then ask who else the cache serves -- a pool, a
background worker, a role switch -- and whether a plan holds anything
decided for the principal that planned it.

### Repro (post-fix; would have hit pre-fix)
`test/sql/plexaridb_cypher_pattern_bugs.sql`, the section after the
64-variable pairs: a pair per field (property name, string, labels, label
alternatives, relationship types, label check, SET and REMOVE labels, map
key, alias, function, procedure, YIELD items and aliases, graph name, USE,
hint), each second statement against its answer alone and its key against
the first's.

### Fix template
```c
/* text from the statement: quoted, with ' and \ escaped */
appendStringInfoChar(fp->buf, '.');
fp_quote(fp, pa->prop_name);
/* never: appendStringInfo(fp->buf, ".%s", pa->prop_name); */
```

### Currently-locked sites
- `fp_node` (`src/query/cypher/cypher_query.c`): every name, label, type,
  key, alias, function, procedure, YIELD item, graph, index and database
  name, and every string value goes in through `fp_quote()`.

### Related
- [SEC-01](#sec-01) — the same bare `%s`, there into SQL.
- [SEC-11](#sec-11) — hand-rolled quoting; `fp_quote()` is the one quoting
  helper the fingerprint uses.
- [SEC-20](#sec-20) — a key that merges two inputs is an identity control
  failing on an edge case.

---

## SEC-24 — A catch that swallows a privilege refusal or a cancel

**Severity:** high. A swallowed refusal becomes a silent row, so a role
can probe, one bit per batch, what its scope hides, and the refusal never
reaches the server's log, which defeats the alerts the security-locked
settings exist for. A swallowed cancel or statement timeout leaves a
backend running past it, unstoppable short of a restart.
**CWE:** [CWE-390](https://cwe.mitre.org/data/definitions/390.html)
(Detection of Error Condition Without Action),
[CWE-778](https://cwe.mitre.org/data/definitions/778.html) (Insufficient
Logging).
**Affects:** any PG_CATCH that flushes the error and goes on: CALL { }
IN TRANSACTIONS ... ON ERROR CONTINUE / BREAK (`exec_call_subquery`),
`apoc.periodic.iterate` / `commit`, and the helpers that turn an error
into a null; on the SQL side, any PL/pgSQL `EXCEPTION WHEN OTHERS` (or
another broad handler) in a function a statement reaches:
`apoc.cypher.runMany`, `pdb_merge_batch`, `pdb_cypher_timed`,
`pdb_bulk_execute` and about a hundred others.
**Found:** a review of the ACL audit modes, October 2026; the SQL side in
a later review sweep the same month.

### TL;DR
`CALL { MATCH (a)-[*]->(b) ... } IN TRANSACTIONS OF 1 ROWS ON ERROR
CONTINUE` under `acl_traversal_mode = 'error'` answered a null row where
the plain MATCH raised 42501, and logged nothing. ON ERROR FAIL wrapped
the refusal as 40000. A cancel raised inside a batch was skipped too, and
nothing raised it again, so the loop ran to its end.

### Tier 1 — automated
`scripts/check-error-swallow.sh` fails when a flushing catch under
`src/query` or `src/engine/algorithms/apoc` does not copy the error and
re-throw what `pdb_error_never_swallowed()` names (42501, 57014), when the
classifier names other codes, when a catch spells either code itself, and
when a scope guard refuses with another SQLSTATE than 42501. Its item 6
parses every PL/pgSQL body under `sql/extension` (the versions bundle
included) and `sql/modules`, and fails when an EXCEPTION block with a broad
handler (OTHERS, class 42, 57 or 40) does not start with
`WHEN insufficient_privilege OR query_canceled OR transaction_rollback THEN RAISE;`,
or a later handler names one of them. The regress test
`plexaridb_cypher_call_intx` holds the installed functions
(`pg_proc.prosrc`) to the same line.
`scripts/ci/audit.sh` runs it (section 16).

### Tier 2 — reviewer questions
1. Does the change add a PG_CATCH that does not re-throw? Can a statement
   reach it?
2. Can a privilege refusal or a cancel be raised inside its PG_TRY (any
   SPI call, any CHECK_FOR_INTERRUPTS)?
3. Does a refusal the change adds raise 42501, so no catch can take it
   for an ordinary error?

### Tier 3 — AI-agent / threat-model
For each catch that goes on after an error, list what can be raised in
its try block: refusals from the scope, the tenant and the operation
gates, row security, and the interrupts. Run each under every mode the
catch has, and check that the statement ends with the original SQLSTATE
and that the server log holds it.

### Repro (post-fix; would have hit pre-fix)
- `test/sql/plexaridb_cypher_call_intx.sql`, the section "A privilege
  refusal or a cancel is never swallowed by ON ERROR": the audited ACL
  error and a tenant's `pdb_sql` refusal under CONTINUE, BREAK and FAIL,
  an earlier batch's write rolled back, and `apoc.periodic.iterate` with
  a refusal and a statement timeout.
- the same file, the section "No SQL function swallows a privilege
  refusal, a cancel or a rollback": `apoc.cypher.runMany` (from SQL and
  through `CALL`, a refused CREATE included), `pdb_merge_batch` and
  `pdb_cypher_timed` under the audited ACL error and a statement timeout,
  a result-JSON, a warn-and-go and a wrapping function under a refusal
  raised inside them, and relationship writes under a tenant, a user and
  the ACL error mode keeping the count tables in step.
- `test/tap/t/026_call_in_tx_errors.pl`: a statement timeout and
  `pg_cancel_backend` end a CONTINUE loop, and the refusal is in the
  server log.

### Fix template
```c
PG_CATCH();
{
    ErrorData *edata;

    MemoryContextSwitchTo(saved_context);
    edata = CopyErrorData();
    FlushErrorState();
    RollbackAndReleaseCurrentSubTransaction();
    /* ... restore state ... */
    if (pdb_error_never_swallowed(edata->sqlerrcode))
        ReThrowError(edata);      /* surfaces as itself, and is logged */
    /* ... the error this catch may skip ... */
}
```

### Currently-locked sites
- `exec_call_subquery` (`src/query/cypher/cypher_exec.c`), every ON ERROR
  mode;
- `apoc_periodic_iterate` and `apoc_periodic_commit`
  (`src/engine/algorithms/apoc/apoc_periodic.c`);
- `apoc_text_sql_or_null`, `tostring_zone_offset`, `apoc.convert.fromJson*`
  and the APOC bridge (`src/query/cypher/cypher_func.c`);
- every broad PL/pgSQL handler in `sql/extension` and `sql/modules`
  (out of scope by name: `sql/migrations/` and install-time `DO`
  blocks).

### Related
- [SEC-20](#sec-20) — a control that fails open on an edge case; a
  swallowed refusal is that control's answer thrown away.
- [SEC-03](#sec-03) — the security-locked settings whose refusals must
  reach the log.

---

## SEC-25 — SQL run as another role resolves names through the caller's `search_path`

**Severity:** high: a role that can create in any schema has its own
function or operator run as the table's owner (a superuser in the tests).
**CWE:** [CWE-426](https://cwe.mitre.org/data/definitions/426.html),
[CWE-250](https://cwe.mitre.org/data/definitions/250.html).
**Affects:** every `SetUserIdAndSecContext` to a role other than the saved
user that then runs SQL: `pdb_read_as_owner`, `graphs_read`, the
label-count and node-writer staging at commit, the planner's count-store
read, the mapped checks, the node key cascade.
**Found:** security audit rounds, October 2026.

### TL;DR
A switch to the owner keeps the session's `search_path`.  SQL that names
`pg_current_xact_id()`, `=`, or `count(*)` unqualified resolves them in
whatever schema the caller put first.  At a node writer's commit the label
counts are staged as their owner under the session's own path, so a
planted `pg_current_xact_id()` ran as the owner.  Through
`pdb_statement_graph_id()`, which has no `SET` clause, a planted text `=`
ran as the registry's owner.

### Tier 1 — automated
`scripts/check-spi-search-path.sh` item 4 fails when:
- a switch to another role lacks `pdb_owner_search_path_pin()`, taken
  unconditionally in the block of the switch, or lacks
  `pdb_owner_search_path_restore()` after it (in `PG_FINALLY` where the
  function has a `PG_TRY`);
- the pin is not `pg_catalog, pg_temp` at a new GUC nest level with
  changeVal true, or the restore does not call `AtEOXact_GUC`;
- another switch mechanism appears: `SetCurrentRoleId`,
  `SetSessionAuthorization`, `set_config_by_name`, the role or
  session-authorization setting, or role-switching SQL in a literal.

`scripts/check-rule-teeth.sh` carries a mutation of each.  The tests are in
`plexaridb_algorithm_roles` (a planted `pg_current_xact_id` and text `=`)
and TAP 031 (a planted epoch-query function).

### Tier 2 — reviewer questions
1. Does this code switch to another role and then run SQL?  Then it takes
   the pin before the switch and restores it after, on error too.
2. Does the SQL name the extension's relations by schema
   (`pdb_ext_qualified`), and qualify its operators and casts?  With the
   pin, only `pg_catalog` and, last, `pg_temp` are searched.

### Fix template
```c
GetUserIdAndSecContext(&save_userid, &save_sec);
nest = pdb_owner_search_path_pin();
SetUserIdAndSecContext(owner, save_sec | SECURITY_LOCAL_USERID_CHANGE |
                       SECURITY_RESTRICTED_OPERATION);
PG_TRY();
{
    ret = SPI_execute(psprintf("SELECT ... FROM %s", pdb_ext_qualified("pdb_graphs")),
                      true, 1);
}
PG_FINALLY();
{
    SetUserIdAndSecContext(save_userid, save_sec);
    pdb_owner_search_path_restore(nest);
}
PG_END_TRY();
```

### Related
- [SEC-14](#sec-14): the declaration's pin, and its exception for a
  function whose owner-run SQL is behind this switch.
- [SEC-22](#sec-22): a C path that sets `search_path` itself.

---

## SEC-26 — A procedure a restricted session may CALL reads more than the caller, or cannot be stopped

**Severity:** high: a tenant's Cypher `CALL` of an admitted procedure
answers from rows its policies hide, runs with another role's rights, or
starts work no one can cancel.
**CWE:** [CWE-863](https://cwe.mitre.org/data/definitions/863.html),
[CWE-400](https://cwe.mitre.org/data/definitions/400.html).
**Affects:** the procedures a restricted session (row security or a role
switch) may CALL: `scope_rls_readers` in `src/query/cypher/cypher_func.c`,
admitted through `cypher_scope_admit_call` from `call_function_sql` alone;
and the scope gate's own lists (`scope_nested_cypher`, `scope_pure_apoc`).
**Found:** security review of the restricted CALL, October 2026.

### TL;DR
A graph reader admitted to a restricted CALL must read exactly what the
same SQL call reads as the caller.  It must:
- switch no identity;
- write nothing;
- read only the graph's relations, and the store only past its gate;
- keep nothing across calls;
- splice no argument unquoted.

It is admitted only:
- with no engine scope setting in force, since SQL applies none of them;
- with SELECT on the store's source tables;
- with every overload of the name the extension's, a plain function, not
  SECURITY DEFINER, setting nothing but `search_path`, at the pinned
  count, checked at every call.

A reader whose store path runs a loop that never polls for interrupts is
not admitted: a tenant could start full-graph work no one can cancel.
Betweenness, closeness and the typed triangle count are out for that
reason: each takes a parallel (OpenMP) loop in the store.  The five
admitted readers' per-node and per-edge loops call `CHECK_FOR_INTERRUPTS`
on every path.

### Tier 1 — automated
`scripts/check-restricted-procedures.sh` admits a reader only when its C
call graph, followed transitively, passes the rules above; it holds each
reader to a CALL case and a SQL comparison in `plexaridb_tenant_isolation`,
the gate's branches by their logic, `scope_reader_admitted` to
`cypher_scope_admit_call` alone, the ruled-out readers out, and the
user-procedure catalog behind `!pdb_session_restricted()`.
`scripts/check-rule-teeth.sh` carries the mutations.  The tests are in
`plexaridb_tenant_isolation`, where each gate branch is broken in turn and
put back, and TAP 028, where tenants log in directly.

### Tier 2 — reviewer questions
1. Does a new entry poll for interrupts in every loop over the graph
   (`CHECK_FOR_INTERRUPTS`), parallel loops included?
2. Does it read anything but the graph's relations, or the store before
   its gate?
3. Is it reachable from a bridged expression (per row) rather than a CALL?

### Related
- [SEC-13](#sec-13): row security over the graph tables.
- [SEC-25](#sec-25): owner-run SQL inside a reader's path.

---

## SEC-27 — A decoder of a binary argument any role can pass trusts a count, a length or the nesting

**Severity:** high: a role that can call the function crashes the backend
(and, by its restart, every session) or makes it allocate without bound.
**CWE:** [CWE-130](https://cwe.mitre.org/data/definitions/130.html),
[CWE-674](https://cwe.mitre.org/data/definitions/674.html).
**Affects:** `pdb_cypher_bolt_packed(query, params bytea)`, whose
`cypher_packed_walk` (`src/query/cypher/cypher_packed.c`) reads the packed
parameters the Bolt server sends, and any role's bytes.
**Found:** design review of the packed parameters, December 2026.

### TL;DR
The decoder reads the bytes as hostile:
- every count and length is checked against the bytes left before anything
  is read or allocated for it;
- the nesting and the number of values are capped at the Bolt server's own
  limits (`MAX_DEPTH`, `MAX_VALUES`), with `check_stack_depth()` at each
  level;
- nothing may follow the top map, and only nulls, booleans, integers,
  strings (strict UTF-8, no NUL), lists and maps are read;
- the bytes are walked once to prove them and only then to build, so a
  refusal allocates nothing.

The error names the offset, never a key or a value.

### Tier 1 — automated
`scripts/check-packed-params.sh` holds the two readers' limits equal, the
walk's guards in their order, the proving walk before the building one, and
the Bolt server's choice of what goes packed.  `scripts/check-rule-teeth.sh`
carries the mutations.  `make cypher-fuzz` (`fuzz/gate.sh`, a gate step) replays the corpus
under ASan and UBSan and runs coverage-guided libFuzzer.  The harness aborts
on any broken promise of the walk.  `plexaridb_packed_params` holds every
accepted form and every refusal, compared with the JSON path.
`test_bolt_packed_params.py` sends the same statements through a server
each way.

### Tier 2 — reviewer questions
1. Does a new form the walk accepts reach the builder with every length
   checked first?
2. Does the Bolt server send anything the walk refuses (`params_packed`
   against the case lines the Rust tests read)?
3. Is the error still free of the caller's data?

### Related
- [SEC-04](#sec-04): parser recursion.
- [SEC-05](#sec-05): sizes and counts.

---

## Appendices

### Severity rubric
- **critical:** unauthenticated remote attacker → arbitrary code / auth bypass / data exfiltration. Or *all* installs vulnerable by default.
- **high:** authenticated attacker (low privilege) → privilege escalation / data exfiltration / arbitrary code.
- **medium:** authenticated attacker → DoS / panic / resource exhaustion.
- **low:** defense-in-depth; fragile under non-default config; hygiene.

### Where each tier comes from
- **Tier 1** = `scripts/ci/audit.sh` + CodeQL queries in
  `docs/security/codeql/` + sanitizer-instrumented test suite + libFuzzer
  harnesses in `fuzz/`. Run via `make audit-deep && make test-main &&
  make fuzz-all`.
- **Tier 2** = `.github/pull_request_template.md` surfaces these
  questions on every PR.
- **Tier 3** = `Agent(subagent_type="security-auditor")` reads this
  playbook + diff and applies tier-2 + tier-3 questions.

### How to add a new bug class
1. Find / fix the bug in code; commit normally.
2. Add a section to this playbook in the same shape (TL;DR / Tier 1 / 2 / 3 / Fix template / Currently-X).
3. Add the bug ID and title to the TL;DR table above.
4. If grep-detectable: add to `scripts/ci/audit.sh` with a comment
   pointing at the playbook anchor (`# See playbook.md#sec-NN`).
5. If reviewer-question: add to `.github/pull_request_template.md`.
6. Done. The subagent picks up new sections automatically (it parses
   this file's headings).

### When this playbook is wrong
The playbook is a **living document**. If you find a bug class that
isn't here, add it. If a section's advice is no longer true (better
fix exists), update it. The commit message + audit-history.md is the
authoritative record of past fixes; this playbook is the
forward-looking guidance.
