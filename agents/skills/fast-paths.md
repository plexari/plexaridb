# Fast paths

Read this before adding or changing a fast path or a tier that answers from
the graph store instead of the SQL path, under `src/query/cypher/`,
`src/engine/csr/`, `src/engine/tam/` and `src/runtime/guc/`.

## What this is

Every Cypher statement can run on the SQL path: the executor composes SQL
over `pdb_nodes`, `pdb_edges_topology` and `pdb_edge_payload`, and
PostgreSQL applies privileges, row security and the snapshot.  A **fast
path** answers one query shape another way, usually by reading the graph
store (the compressed-sparse-row base plus the delta of changes since the
build).  An operator tries its **tiers** cheapest first; a tier that cannot
answer exactly **declines** (returns no result) and the next one runs.  A
decline is never an error and never a partial answer.  The terms are in
the [glossary](../../docs/src/content/docs/contributing/glossary.md).

The SQL path is the reference.  A fast path is correct only when it returns
the rows the SQL path returns, for every caller, in every store state.  The
gate proves that with the fast-path differential, which runs generated
Cypher with the fast paths on and off and compares the rows.

## Procedure

1. **Add the off switch.**  Define a boolean `plexaridb.<name>` with
   `DefineCustomBoolVariable` in `src/runtime/guc/plexaridb_guc.c`
   (`PGC_USERSET`), its C variable initialised to the same value as its
   boot value (`scripts/check-guc-boot-values.sh`).  The description says
   what the fast path does and that off sends the shape to the SQL path.
2. **Classify the switch** in `test/fastpath/switches.txt`:
   `<name> <class> <value> <reason>`.

   | Class | Meaning |
   |---|---|
   | `fallback` | on by default; `<value>` is the fallback the gate compares against |
   | `fast` | off by default; `<value>` turns it on; campaigns set it, the gate does not |
   | `build` | chosen when the store is built; the harness rebuilds under `<value>` |
   | `exempt` | not compared; `-` for a setting no result depends on, or the value a path is held at because it answers differently |

   `scripts/check-fastpath-manifest.sh` fails on a boolean switch the source
   defines and the file does not name, on a name the source no longer
   defines, and on a class that contradicts the boot value.
3. **Gate the tier on its switch.**  An executor tier is a `try_*` function
   in `cypher_exec*.c` or `cypher_expr.c`; `scripts/check-tier-switches.sh`
   requires each one, and each inline arm that reads the store in place of
   SQL, to be listed there with a switch classified `fallback off` that
   still gates it.  A tier no switch turns off runs on both sides of the
   differential and so can never differ, right or wrong.
4. **Decline for every caller the store cannot serve** (next section).
5. **Run the differential** and a regress test for the shape (below).

## Rules that bite

- **Row security: one predicate gates the tiers, every reader refuses.**
  The store holds every node and edge and applies no policy and no
  privilege.  `pdb_row_security_restricts()` (`src/engine/storage/plexaridb.c`)
  answers whether row security restricts the caller on a store source
  table or the caller lacks SELECT on one; a tier consults it, and
  `cypher_exec_scope_active(ctx)` for the engine's scope (allowed labels
  and edge types, the node and edge predicates), and declines when either
  answers yes.  Never read the context's scope fields directly
  (`scripts/check-scope-tiers.sh`).  A gate consulted while choosing a path
  must answer "no", not raise: raising turns a decline into a query error.
  Every SQL-callable reader in `src/engine/csr/graph_store.c` calls
  `gs_refuse_under_row_security()` at entry, is a counter, or is listed
  with a reason in `scripts/check-store-row-security.sh`; store writers are
  revoked from PUBLIC.  A tier that serves a restricted caller by judging
  each row goes through `src/query/cypher/cypher_visibility.c` behind
  `plexaridb.store_row_filter`, and owes the SQL form's errors as well as
  its rows.
- **The default graph alone proves nothing.**  The store is one file per
  database.  A tier that reads it unscoped tests `pdb_use_junction_fastpath()`
  or `pdb_ctx_default_graph()` (the default graph of a single-graph
  catalog, no row security), never a bare `graph_id == 1`
  (`scripts/check-store-gates.sh`).
- **A gate relaxed for one consumer is relaxed for all of them.**  Before
  loosening a shared admission test, find every caller and name, in the
  commit message, what still makes each one correct.  The common case is
  the overlay: a tier admitted while the delta holds edge changes must
  check every node whose base run it reads against the view's touched set,
  and read the view's copy or decline.  `scripts/check-relaxed-gate.sh`
  requires a touched check within the eight lines above every raw base-run
  read in such a function, or a `base-only: <why>` comment.  A node created
  since the build has no base index at all, so a per-node check needs its
  by-id half too.
- **Typed columns: clean gates predicates, not reads.**  A typed node
  column is clean when every node's value is held exactly.  A predicate or
  sort pushed onto the column requires it clean; a read serves any
  non-null slot whether the column is clean or not, because a node covered
  by the columns keeps no other record of those properties.  Assemble a
  node's properties through `gs_assemble_node`, which the plan side
  (`gs_plan_node_record`) also uses, so the record and the read cannot
  disagree.  A test that pins a value as missing for a node nobody wrote
  is pinning data loss; `test/sql/plexaridb_node_props.sql` reads older
  nodes back after a column turns dirty.
- **A hot property serves only while fresh**: a read uses its values only
  while no committed write has changed that property since the build, so a
  tier that reads one declines after such a write until the next build.
- **`known.txt` is not a parking place.**  `test/fastpath/known.txt` holds
  differences the gate tolerates until their fix lands, each under a
  cause.  `scripts/check-fastpath-manifest.sh` fails on a cause that
  `origin/main` does not hold, so the list only shrinks.  A difference your
  change introduces is fixed in the change.  Before deciding which side is
  wrong, check both against plain SQL: the fallback is not always right.
- **A new access-control surface ships in the generator.**  A policy or a
  scope rule on a new kind of read gets cases in `test/fastpath/gen.py`,
  which already draws row policies on nodes (`policy_shapes`) and runs the
  scoped, grants, login, policies, departed and named-graph profiles
  (described at the top of `test/fastpath/fastpath_diff.py`).

## Proving a faster primitive identical

When a change replaces a primitive that builds user-visible values (the
direct JSONB writers for nodes, relationships and result rows), keep the
old path in the code behind a verify setting that builds both and raises
on any byte difference.  `plexaridb.jsonb_direct_verify` is that setting
for the JSONB writers; `pdb_jsonb_direct_verified()` counts the
comparisons.  Hammer the primitive with edge-case values under the setting
first, then run the whole regress suite under it.  Regress clones a fresh
database per test, so a session `SET` does not reach it; set it server-wide
in the dev container and take it out afterwards:

```bash
docker exec plexaridb-dev psql -U postgres -c "ALTER SYSTEM SET plexaridb.jsonb_direct_verify = on" -c "SELECT pg_reload_conf()"
./test/run_regress.sh all
docker exec plexaridb-dev psql -U postgres -c "ALTER SYSTEM RESET plexaridb.jsonb_direct_verify" -c "SELECT pg_reload_conf()"
```

`ALTER SYSTEM` persists across restarts; confirm the setting is gone from
`postgresql.auto.conf`.  Pin the edge cases in a regress test that sets the
setting locally (as `test/sql/plexaridb_types.sql` does).

## Verify

```bash
bash scripts/check-fastpath-manifest.sh
bash scripts/check-tier-switches.sh
bash scripts/check-scope-tiers.sh
bash scripts/check-store-row-security.sh
bash scripts/check-relaxed-gate.sh
./scripts/ci/fastpath-diff.sh                 # the gate's run: seeds 1 and 2, every profile
./test/run_regress.sh <your test>
./docker-dev.sh check
```

`scripts/ci/fastpath-diff.sh` with no arguments runs the gate's split run;
arguments pass through to `test/fastpath/fastpath_diff.py`:

- `--seeds 7,8 --reads 400` for more statements, `--campaign SECONDS` to
  run fresh seeds until the time is up, `--subsets N` for sessions with a
  random subset of the switches;
- `--states fresh,overlay` to run some store states only;
- `--keep-db` keeps the database `fastpath_diff_<seed>` for probing;
  `--shrink-seconds` caps the shrinking of a finding;
- `--known ''` reports every difference, ignoring `known.txt`.  Any change
  to `gen.py` reshuffles the statements, so rerun this way after one.

Each finding names the switch whose fallback alone restores the other
answer and carries the statement shrunk to its smallest failing form; the
reports land in `test/fastpath/results/`.  The run also prints how many
statements each `pdb_*_hits()` counter served, which shows whether your
tier was reached at all.  A tier the generated graph never reaches needs a
regress test with a fixture that does.

Also run `./scripts/ci/tck-diff.sh` when `src/query/` changed, and the
compile matrix (`bash scripts/ci/compile-matrix.sh`) for a new PostgreSQL
API call.  The gate runs all of these.

Depth: [`docs/src/content/docs/operations/graph-store.md`](../../docs/src/content/docs/operations/graph-store.md),
[`docs/security/playbook.md`](../../docs/security/playbook.md) (store
readers and row security),
[`docs/src/content/docs/contributing/testing.md`](../../docs/src/content/docs/contributing/testing.md).
