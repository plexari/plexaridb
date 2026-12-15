# Cypher parser, planner and executor

Read this before changing how a Cypher statement is parsed, planned or run,
under `src/query/`.

## The area

Everything is in `src/query/cypher/`: the lexer and parser
(`cypher_lexer.c`, `cypher_parser.c`), the analyzer (`cypher_analyze.c`),
the planner and its optimizer passes (`cypher_planner.c`, plan nodes in
`cypher_plan.h`), the plan cache (`cypher_query.c`), and the executor
(`cypher_exec*.c`, expressions and subqueries in `cypher_expr.c`).  The
executor answers most steps through a fast path that reads the graph store,
and falls back to SQL it writes and runs through SPI; the words "tier",
"decline", "fast path", "stub" and "anchor" are defined in
`docs/src/content/docs/contributing/glossary.md`.

The mutate and scoping paths here are T1 in `AGENTS.md`: write the
semantics note before the code.  The parser is a security path: walk
`docs/security/playbook.md` for it before committing.

## Procedure

1. Give the openCypher TCK its Python once.  The runner renders named time
   zones through the pip `tzdata` package, and `tck/requirements.txt` holds
   it below the release that rewrote the pre-1970 history the fixtures
   expect:

   ```bash
   python3 -m venv .venv-tck
   .venv-tck/bin/python -m pip install -r tck/requirements.txt
   bash scripts/ci/tck-diff.sh --check-python
   ```

   A pass that turns to a fail in a temporal scenario with no engine change
   is a `tzdata` question first.
2. Run `./scripts/ci/tck-diff.sh` before you change anything, so a later
   difference is yours.  It compares each scenario with
   `tck/baseline_pass.txt`; `--serial` or `--jobs N` (`TCK_JOBS`) set the
   shards, and `--restart` restarts `plexaridb-dev` afterwards, which frees
   the delta slots the runner's databases held.
3. Make the change, then build, install and restart (`AGENTS.md`, Dev
   workflow): the planner is C, so a `make install` without the restart
   still runs the old one.
4. Add the tests (below) in the same change, and regenerate expected output
   by reading each diff.
5. Run `./scripts/ci/tck-diff.sh` again.  A scenario that stopped passing
   fails it: fix the engine.  A scenario that started passing is reported;
   `--update` rewrites the list, and the new list is committed with the
   change.
6. Run the gate, `./docker-dev.sh check`.  It runs the TCK whenever
   `src/query/` differs from `origin/main` (`GATE_TCK=always` forces it).

When a regress diff shows a different answer, ask which one is right
before restoring the old line.  Expected files were recorded from the
engine and can hold its bugs; check the new answer against the TCK or
Neo4j, and fix a test whose data depended on the bug.

If the TCK step runs far longer than usual, look at the runner's reset:
`tck/run_tck.py` empties the tables in `_RESET_TABLES` before every
scenario and raises when that fails.  A schema change that turns one of
those tables into a view, or splits it, must update that list.

## Rules that bite

**Every syntax-tree field that changes a plan is in the plan cache key.**
With `plexaridb.cypher_lit_normalize` on (the default), the cache keys a
statement by a structural fingerprint of its tree (`fp_node` in
`cypher_query.c`).  A field the fingerprint omits lets the second of two
statements in one session reuse the first's plan: `*2..` after `*2`
counts exactly two hops.  A fresh session for each probe never shows it,
so run such pairs in one `psql` session, each order, and compare with each
run alone.  `scripts/check-fingerprint-fields.sh` and
`scripts/check-plan-cache-keys.sh` enforce the key.

**A subquery body is planned once per outer row; nothing is stored into
the tree.**  `subq_evaluate` and `subq_collect_eval` (`cypher_expr.c`)
plan the inner query of an EXISTS, COUNT or COLLECT body for every outer
row, in a memory context deleted after the row.  A name, rewritten WHERE
or ORDER BY written into the shared tree from there dangles at the next
row, and what the next row reads depends on unrelated allocations.
Rewrite into planner-owned copies, or allocate in the node's own context
with `ast_strdup()`.  `scripts/check-planner-ast-strings.sh` flags the
writes.  A test needs
several outer rows: a one-row outer hides it.

**A per-row loop in a context you reset turns off the operand memo.**
`cypher_eval_binop_operand` caches row-invariant operands under
`ctx->filter_scan_gen`, which any enclosing Filter leaves non-zero.  Save
it, set it to 0 for the loop and restore it in `PG_FINALLY`, as the
frontier record filter in `cypher_exec_traverse.c` does.

**A tier that bails runs whatever was built before it.**  In the expand,
`build_expand_sql` prepares the SQL before the zero-SQL index tier is
tried, and the `gai_bail:` label restores `can_use_csr_topo` so a bail
still reaches the store-topology tier.  Widening one tier's admission
changes what its bails fall to, so check the next tier is still eligible.
A regress line that pins one tier's counter breaks when another tier
widens: switch the new tier off around it (each has a `plexaridb.*`
setting) and add a line that pins the new tier.

**The RETURN projection is the top Project with `is_final_return`.**
ProduceResults names no columns; the rows returned are that Project's, or
an Aggregate's that is itself the RETURN.  A pass that treats a Project
passing `x` through under its own name as a no-op must not apply that to
the RETURN.

**Pruning passes need every reader.**  Column and dead-variable pruning
ask `plan_references_var_above` whether anything above reads a variable.
A new plan node kind needs a case there or a listed reason
(`scripts/check-plan-reference-walk.sh`); a pass that walks down through a
WITH asks every reader, the WITH included
(`scripts/check-pruning-liveness.sh`).  Run the TCK for any pruning change.

**A path is planned from its first node.**  A variable-length pattern
anchored only at its far end walks the whole first label unless path
inversion (`plexaridb.opt_path_inversion`) plans it from the anchored end.
`pdb_cypher('EXPLAIN ...')` shows the ScanNodes the plan starts from; a
Filter above a VarExpand over a bare scan means no anchor reached it.

**A parameterised LIMIT gives no top-K.**  The planner sets a Sort's
`top_k` only from a literal `LIMIT`, so `LIMIT $k` turns off every pass
keyed on top-K, late materialization among them.  Test those
with literal limits.  Also read which settings a test file leaves on: a
section may run with a fast path off that a fresh session has on.

**A decline after a free must not free twice.**  A late decline that jumps
to a cleanup label after the success path freed a table frees it again;
the context header lands on the freelist twice and the crash comes far
away.  Aggregate tiers free their hash tables with `agg_hash_drop()`,
which nulls the pointer (`scripts/check-agg-hash-drop.sh`).  A decline is
never an error and never a partial answer.

**A parallel participant may not return nothing to dodge work.**  A
Parallel Append marks a partial branch finished once any participant
finishes it, so a worker that claims nothing drops that branch's rows for
everyone.  `scripts/check-parallel-worker-base.sh` holds the store's scans
to the leader's base; test any parallel change with a UNION ALL, as
`test/isolation/specs/store_build_mid_parallel.spec` does.

**A fast path ships with its off switch** in `test/fastpath/switches.txt`,
and the gate's differential compares it with the SQL path (`AGENTS.md`).

## Which tests to add

| Change | Test |
|---|---|
| a parse or semantics change | `test/sql/plexaridb_cypher_<area>.sql`, plus the TCK list if a scenario flips |
| a plan-affecting tree field | a pair of statements in one session in `test/sql/plexaridb_plan_cache.sql` or the `plexaridb_cypher_lit_normalize*` files |
| a subquery body | several outer rows, in `plexaridb_cypher_subqueries.sql` or `plexaridb_collect_subquery.sql` |
| a plan shape | `plexaridb_cypher_explain.sql` or `plexaridb_cypher_plan.sql`, asserting the node, not the format |
| a new fast path or tier | its switch in `test/fastpath/switches.txt`, and a counter line with the other tiers switched off |
| a concurrency or parallel path | `test/isolation/specs/<name>.spec` |

## Verify

```bash
./test/run_regress.sh <name>       # each file you touched
./scripts/ci/tck-diff.sh           # no scenario lost
./scripts/ci/fastpath-diff.sh      # fast paths agree with the SQL path
./docker-dev.sh check              # the gate
```

## Further reading

- `docs/src/content/docs/cypher/` - the language as users see it
- `docs/src/content/docs/contributing/testing.md` - the test tiers
- `docs/src/content/docs/contributing/glossary.md` - the executor's words
- `tck/README.md` - the TCK runner
