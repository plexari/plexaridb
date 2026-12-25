# SQL functions

Read this before adding, changing, renaming or removing a `pdb_*` SQL
function, under `sql/extension/`, `sql/modules/` and the C entry points in
`src/`.

## What this is

Every SQL-callable function lives in the `plexaridb` schema, not `public`.
It is declared in one of two places:

- `sql/extension/NNN_*.sql`, the schema layer.  `tools/build_extension_sql.sh`
  concatenates these files in lexical order into the install script
  `sql/extension/versions/plexaridb--0.1.0.sql` (committed), and the
  Makefile copies that to the repository root for `make install`.
- a default module directory, `sql/modules/{core,utilities,extensions,advanced}/`,
  which the same script appends to the install script.  `sql/modules/optional/`
  is not part of the extension; `scripts/load_runtime_modules.sh` loads it
  when `PDB_OPTIONAL_MODULES` names it.

A C function is declared `AS 'MODULE_PATHNAME', 'symbol' LANGUAGE C` and
implemented under `src/engine/`, `src/query/`, `src/runtime/` or
`src/services/` with `PG_FUNCTION_INFO_V1`.  The short checklist is
[CONTRIBUTING.md, "Adding a New Function"](../../CONTRIBUTING.md#adding-a-new-function);
this guide adds the generated files, the rules the static checks enforce,
and the PostgreSQL behaviours that have produced wrong answers here.

## Procedure

1. **Write the declaration** in the file that already holds the name's
   family.  A name is defined in one place only, overloads included: one of
   `sql/extension/`, or one module file (`scripts/check-module-shadowing.sh`).
   A C symbol must be named by a `LANGUAGE C` declaration, and a plpgsql or
   SQL definition of the same name and argument types would make the C code
   dead (`scripts/check-c-entry-shadowing.sh`).
2. **Give it its options.**  `SET search_path = plexaridb, pg_catalog, pg_temp`
   by default (see the exceptions below and SEC-14 in
   [`docs/security/playbook.md`](../../docs/security/playbook.md)).  A C
   function that is not `STRICT` tests `PG_ARGISNULL` before every
   `PG_GETARG_*` (`scripts/check-c-null-args.sh`); read array elements with
   `pdb_array_values` from `src/include/pdb_args.h`
   (`scripts/check-array-reads.sh`).  A `SECURITY DEFINER` function is
   listed with a class in `scripts/check-definer-functions.sh`.  A function
   that runs caller text as SQL is classified in
   `sql/generated/sql_text_classes.tsv` (`scripts/check-sql-text-runners.sh`).
3. **Write the `COMMENT ON FUNCTION`.**  The API reference is generated from
   it.  Double every apostrophe inside the literal (`Node2Vec''s`): `make`
   only concatenates files, so a lone `'` is caught only when the script
   runs, at `CREATE EXTENSION`.
4. **Build, install, and reload.**

   ```bash
   docker exec plexaridb-dev sh -c 'cd /plexaridb && make && make install'
   docker restart plexaridb-dev        # only when C changed
   make reload-sql                     # a module edit, into the dev database
   ```

   `make` rebuilds the install script.  `test/run_regress.sh` creates its
   template database with `CREATE EXTENSION plexaridb` from the *installed*
   script, so tests see a SQL change only after `make install`.
   `make reload-sql` (or `PDB_RELOAD_DEFAULT_MODULES=1
   scripts/load_runtime_modules.sh <container> <db>`) re-runs the default
   modules over an existing database; a function it creates for the first
   time is not a member of the extension until the database is created
   again.
5. **Test it** in `test/sql/plexaridb_<area>.sql` and regenerate the
   expected output as AGENTS.md describes.  A new module function must be
   named by a test (`scripts/check-module-tests.sh`; its baseline only
   shrinks), and a new schema-layer function must have a caller or a test
   (`scripts/check-extension-function-uses.sh`).
6. **Regenerate the gated files** (next section), read each diff, and commit
   them with the change.
7. **Write the CHANGELOG entry** (last section).

## Generated files that drift

Each of these is compared with the tree by a check the gate runs before it
builds, so a stale one fails the gate early.  The ones marked *installed*
read a fresh `CREATE EXTENSION` in the dev container: run them after
`make install`, or they reproduce the old build.

| File | Regenerate with |
|---|---|
| `sql/extension/versions/plexaridb--0.1.0.sql` | `./tools/build_extension_sql.sh` (`make` runs it; `--check` only compares; `scripts/check-extension-bundle.sh`) |
| `sql/generated/extension_functions.txt`, `function_arguments.txt` (*installed*) | `bash scripts/check-extension-inventory.sh --regenerate` |
| `sql/generated/installed_functions.tsv` (*installed*) | `bash scripts/check-reference-coverage.sh --regenerate` |
| `docs/src/content/docs/reference/`, `docs/src/data/stats.json` | `bash scripts/ci/docs.sh` (pinned Node in a container) |
| `sql/generated/sql_text_classes.tsv` | `SQLTR_WRITE=1 bash scripts/check-sql-text-runners.sh` |
| the function list in `test/sql/plexaridb_role_reads_sweep.sql` | `bash scripts/check-algorithm-role-reads.sh --regenerate` |
| `sql/generated/dump_marks.sql` (a new table, not a function) | an entry in `sql/dump_manifest.toml`; `tools/build_dump_marks.sh`, which the bundle build runs (`scripts/check-dump-manifest.sh`) |

Read the inventory diff before committing: it should list exactly the
functions you added or changed, and a shrinking inventory is a lost
function.  A function the reference should not document is matched by a
rule in `docs/scripts/reference-internal.tsv` instead.  The sweep calls
every graph-data function as a role that may read less; one it cannot call
meaningfully gets a row in its `rr_unexercised` list with the reason.
`scripts/check-doc-counts.sh` holds the test counts in AGENTS.md and
CONTRIBUTING.md and the docs site's generated figures; fix the stated
number, never type one by hand elsewhere.

`sql/generated/released_surface.txt` is the surface of the last release.
`scripts/release.sh` writes it; never edit it.

## Rules that bite

- **SPI DML runs with `tcount = 0`.**  A positive count can stop the
  statement before it completes, and the AFTER STATEMENT triggers that keep
  the graph store and the count store current must fire (see
  `spi_insert_node_absorbing` in `src/engine/storage/plexaridb.c`).
- **`read_only = true` SPI cannot see the current statement's writes.**  It
  reuses the statement's snapshot.  A trigger or a follow-up check that must
  see a row written earlier in the same statement passes `false`, which
  takes a fresh snapshot after a command-counter increment
  (`src/engine/storage/graph_constraints.c` does this for its checks).
- **A check called only for its error can be planned away.**  PostgreSQL
  drops a `STABLE` or `IMMUTABLE` call in a subquery column nothing reads,
  as in `SELECT count(*) FROM (SELECT check_fn(x) FROM t) s`.  Reference the
  result (`SELECT count(check_fn(x)) FROM t`, or `PERFORM` in PL/pgSQL), and
  read the plan with `EXPLAIN VERBOSE`.
- **A SET clause stops inlining and costs a call.**  PostgreSQL never
  inlines a `LANGUAGE sql` function that has a `SET` clause, so calling it
  once a row runs a separate executor per row.  A set-returning helper
  meant to inline is `STABLE`, not `STRICT`, not `SECURITY DEFINER`, has
  no SET clause, and schema-qualifies every name, operators included (the
  block before the helpers in `sql/extension/015_multigraph_ops.sql`).  A C
  function called once a row that runs no SPI and resolves no name may omit
  `SET search_path`, saying why at the declaration (`_pdb_edge_buf_add` in
  `001_schema.sql`); anything that runs SPI or resolves names keeps it.
- **pgvector is reached through its schema.**  With `SET search_path =
  plexaridb, pg_catalog, pg_temp`, an unqualified `vector`, `<=>` or
  `vector_cosine_ops` does not resolve where pgvector lives in `public`.
  Composed statements take the schema from `pdb_pgvector_schema()` and
  write `%I.vector`, `OPERATOR(%I.<=>)` and `%I.vector_cosine_ops`;
  qualifying only the type is not enough, because an operator is looked up
  by name in the search path, not through its operands' schema.
  pgvector's settings are read only through `pdb_pgvector_setting()`
  (`scripts/check-pgvector-settings.sh`).  A test drives every input of a
  multi-signal function at least once: a NULL vector leaves the vector
  statement unexecuted.
- **`x = ANY(array)` is hashed only for a constant array.**  Against an
  array from a CTE, a LATERAL column or a variable, PostgreSQL scans the
  array once per row.  For more than a few dozen computed ids write
  `x IN (SELECT v FROM unnest(arr) AS u(v))` and check the plan for a
  hashed semi join or hashed SubPlan.
- **Kept SPI plans.**  A plan kept with `SPI_prepare` runs custom plans
  first and may keep re-planning when a custom estimate always beats the
  generic one (common with an `int8[]` parameter).  Where the plan's shape
  does not depend on the parameter's value, prepare with
  `CURSOR_OPT_GENERIC_PLAN` (`SPI_prepare_cursor`).  A forced generic plan
  is planned from the statistics of that moment, so a point lookup on a
  table the same transaction grows can become a sequential scan; read the
  index directly there.  A regress test that counts planner runs
  (`pdb_expand_cache_stats()->>'planner_runs'`) is listed in
  `ALONE_TESTS` in `test/run_regress.sh` (`scripts/check-planner-count-alone.sh`).
- **CTEs over transition tables say `MATERIALIZED`**
  (`scripts/check-transition-table-ctes.sh`).
- **Volatility labels are trusted** by the Cypher function policy: a
  `STABLE` `apoc_*` function must not reach a writer
  (`scripts/check-function-volatility.sh`).
- **Querying the catalog**: schema-qualify, e.g.
  `WHERE pronamespace = 'plexaridb'::regnamespace`.

## CHANGELOG and breaking changes

A change a user would notice gets an entry under `## [Unreleased]` in
`CHANGELOG.md`, under a `### ` heading such as Added, Changed, Fixed or Removed,
with a `**Test:**` line naming the test that proves it
([CONTRIBUTING.md](../../CONTRIBUTING.md#pull-request-process)).

`scripts/check-changelog-breaking.sh` (through `tools/public_surface.py`)
compares the tree with `sql/generated/released_surface.txt`.  Anything the
last release offered that the tree no longer offers -- a removed or renamed
function, table, view, type or `plexaridb.*` setting, or a changed C
interface version -- must be named in backticks by an Unreleased entry that
carries a `  - **Breaking:**` line saying what the user must change.  A
function still counts as offered when some definition accepts every call
the released one did: the released arguments first, with their names and
types, and every added argument with a default or `VARIADIC`.  So adding a
defaulted argument at the end is not breaking; renaming an argument or
changing its type is.  A family may be named by a pattern with at least
eight characters before its first `*`.  What a function returns is not
checked: describe that change in the entry yourself.

## The upgrade script

Any change to `sql/extension/` or `sql/modules/` goes into
`sql/extension/versions/plexaridb--<last release>--unreleased.sql` as well,
with the same definitions; create the file if there is none.  While
`plexaridb.control` names a pre-release (`0.2.0-rc.1`), the change goes into the
upgrade script that ends at that version instead.
`test/tap/t/087_extension_update.pl` fails on a change it lacks
([RELEASING.md](../../RELEASING.md#upgrading-an-installed-extension)).

## Verify

```bash
bash scripts/ci/tap.sh 087_extension_update      # after the upgrade script changed
./tools/build_extension_sql.sh --check
bash scripts/check-extension-inventory.sh        # after make install
bash scripts/check-reference-coverage.sh
bash scripts/check-changelog-breaking.sh
bash scripts/check-doc-counts.sh
./test/run_regress.sh <your test>
./docker-dev.sh check                             # the gate, before calling it done
```

The gate's last step (`scripts/ci/verify-instruments.sh`) also checks that
the database the Bolt server serves holds every function in the inventory.
If it reports that database stale, follow the repair it prints; never
`DROP EXTENSION plexaridb`.

Depth: [`docs/README.md`](../../docs/README.md) (the generated reference),
[`sql/extension/versions/README.md`](../../sql/extension/versions/README.md)
(the install script), [`docs/security/playbook.md`](../../docs/security/playbook.md).
