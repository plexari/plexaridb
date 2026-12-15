# Regression tests

Read this before adding or changing a pg_regress test, under `test/sql/`,
`test/expected/`, `test/schedule/` and `test/run_regress.sh`.

## What this is

A regression test is a SQL file, `test/sql/<name>.sql`, and the output it
must print, `test/expected/<name>.out`.  pg_regress runs the file and
compares the output line by line: the expected file *is* the assertion.
Schedules in `test/schedule/*.schedule` name the tests (`test: <name>`);
`test/run_regress.sh all` runs every schedule but `destructive`.

`test/run_regress.sh` builds a template database once per run
(`contrib_regression_template`: the extension, every optional module,
pgcrypto, pg_trgm, the audit log), then clones it for **every test**, so a
test's rows, sequences and cleanup reach only itself.  Tests run four at a
time by default.  The template uses locale `C.UTF-8` and has autovacuum off
on every extension table (both explained below).

## Procedure

1. Put the test in the existing file for the area (`test/sql/plexaridb_<area>.sql`).
   A genuinely new area gets a new file, copying a neighbour's license
   header, and a `test: <name>` line in the right schedule:
   `scripts/check-test-isolation.sh` fails a file no schedule reaches.
2. Build and install first if C changed (see `AGENTS.md`: `make install`,
   then restart the container).  The runner tests the installed library.
3. Run the test; it writes `test/results/<name>.out`:
   ```bash
   ./test/run_regress.sh <name>            # one or several names
   ```
4. **Read the result** before you keep it: `diff test/expected/<name>.out
   test/results/<name>.out`.  Is every `ERROR:` line one the test means to
   provoke?  Is every value the right answer, not merely an answer?
5. Copy it inside the container (pg_regress writes root-owned files; remove
   them the same way, `docker exec plexaridb-dev rm ...`, never from the host):
   ```bash
   docker exec plexaridb-dev cp /plexaridb/test/results/<name>.out \
                                 /plexaridb/test/expected/<name>.out
   ```
   A test with variant files (`<name>_1.out`) passes when any variant
   matches; update the variant your output belongs to.
6. Run it again to confirm green, then the whole suite:
   `./test/run_regress.sh all`.
7. Commit the SQL, the expected file and the code change together.

### The runner

```bash
./test/run_regress.sh                 # the main schedule (also: make test-main)
./test/run_regress.sh all             # every schedule but destructive
./test/run_regress.sh full            # every file in test/sql
./test/run_regress.sh algorithms      # one schedule
./test/run_regress.sh --jobs 8 all    # N at a time (default REGRESS_JOBS or 4)
./test/run_regress.sh --serial <name> # one after another, in contrib_regression
```

`REGRESS_TEST_LIMIT` (seconds, default 600) fails a test still running past
it and writes its live statements into the diffs.  Each run writes
`test/regression.out`; a failing run also writes `test/regression.diffs`
and archives both, the failed tests' results and the server's log lines to
`test/failures/<UTC time>/`, so a later run cannot overwrite the evidence
of an intermittent failure.

**Never run two `run_regress.sh` against one container at once.**  Both use
the same database names (`contrib_regression`, `contrib_regression_w<k>`)
and the template, and each drops them `WITH (FORCE)`: the other run's
sessions die with "terminating connection due to administrator command".
The isolation suite uses a database of its own and may run beside it.

**Stopping a run.**  The tests run inside the container in one
`docker exec ... bash -s -- contrib_regression ...`, which keeps running
when the host-side script is killed.  Kill the host script, then:
```bash
docker exec plexaridb-dev pkill -f 'bash -s -- contrib_regression'
docker exec plexaridb-dev pkill pg_regress
```
and check with `docker exec plexaridb-dev pgrep -fa pg_regress` that
nothing is left before starting another run.

## Rules that bite

- **Cluster-wide state is not the test's own.**  Roles, and each backend's
  kept plans, outlive the cloned database.  A test that creates, alters or
  drops a role is listed in `SHARED_TESTS` in `test/run_regress.sh`; each
  top-level `CREATE ROLE` follows a `DROP ROLE IF EXISTS` of the same name,
  run with `client_min_messages` at `warning` (`check-test-isolation.sh`).
  Never list or count roles without naming yours
  (`check-test-cluster-roles.sh`).  A test that reads `planner_runs` from
  `pdb_expand_cache_stats()` goes in `ALONE_TESTS`, because a role change
  anywhere replans every backend's kept plans
  (`check-planner-count-alone.sh`).
- **Never `DROP EXTENSION plexaridb`** in a regress test, CASCADE or not:
  only a TAP test against its own cluster may (`check-drop-extension.sh`).
  Use `CREATE EXTENSION IF NOT EXISTS plexaridb`.  Never run
  `make install` or `installcheck` from a test: it replaces the running
  library.
- **Raw rows need labels.**  `INSERT INTO pdb_nodes` sets
  `node_labels = ARRAY['Label']`, or Cypher `MATCH` does not find the row.
- **Every assertion can fail** (`check-regress-vacuous.sh`): no
  `count(*) >= 0` or `IS NOT NULL` on a count; print the exact value.  A
  `MATCH` of a label the file never writes matches nothing in a fresh
  clone and tests nothing.
- **Collation is code-point order.**  The template is created from
  `template0` with locale `C.UTF-8` (`check-regress-locale.sh`), so
  `ORDER BY` on text does not depend on the host.  Any other script that
  creates a regress database must do the same.
- **The time zone has daylight saving.**  pg_regress runs every session
  under `America/Los_Angeles`, whatever the server's own setting.  A test
  that prints an offset wraps the statement in
  `SET timezone = 'Etc/GMT+7'` (a zone with no daylight saving), and a
  `TIMESTAMP` column such as `updated_at` is compared with
  `now()::timestamp`, not `now()`: in the hour the clocks repeat, the
  round trip through the session's zone makes them differ
  (`check-regress-locale.sh`).  A failure that names an offset is a clock
  question before it is a code question.
- **Assert behaviour, not format.**  Name columns (`RETURN count(*) AS
  cnt`); sort, or test membership, where order is not guaranteed
  (`collect()` has none); accept optimizer variations (`pushdown` *or*
  `Filter`).  Print object names, never OIDs: an OID can differ on the
  next template build (`check-expected-no-oids.sh`).
- **Plans need pinned statistics.**  Autovacuum is off on the extension's
  tables in every clone, so a test asserting a plan plans from no
  statistics or from an `ANALYZE` it runs itself
  (`check-plan-tests-pin-statistics.sh`).  Mask the parts of a Cypher
  `EXPLAIN` that vary: `test/sql/plexaridb_cypher_plan.sql` wraps
  `pdb_cypher_explain()` to replace `[est-rows=N]`, and checks a marker
  with `LIKE '%id=5000%'` rather than the whole plan.
- **A change to a plan marker or an engine statement reaches files you did
  not name.**  When a change alters what `pdb_cypher_explain()` prints, or
  the text of a SQL statement the engine runs (it appears in expected
  files as `CONTEXT:  SQL statement "..."`), grep for the old text:
  `grep -l '<marker>' test/expected/*.out`, and `scripts/check-*.sh`,
  some of which match statement text.  Run every file that holds it.
- **A test that uses pgvector says so** with the line
  `CREATE EXTENSION IF NOT EXISTS vector SCHEMA public;`, which
  `scripts/ci/build-matrix.sh` uses to run it on every PostgreSQL version
  (`check-pgvector-versions.sh`).
- **Comments in test SQL follow `docs/COMMENT_STYLE.md`**: say what is
  checked and why, with no issue ids or history.

## Assert against an outside reference

A value you worked out by hand shares your mistakes.  Where a reference
exists, test against it:

- **Cypher semantics**: the openCypher TCK, `./scripts/ci/tck-diff.sh`
  against `tck/baseline_pass.txt` (the gate runs it when `src/query/`
  changes).
- **Graph algorithms**: NetworkX.  `test/accuracy/gen_reference.py` prints
  the fixture rows and reference values that
  `test/sql/plexaridb_algo_accuracy.sql` embeds between `-- BEGIN <block>`
  and `-- END <block>`; NetworkX is needed only to regenerate them.  Store
  some edges high-to-low in a fixture: a loader that keeps only one
  direction then fails (`check-undirected-edge-load.sh`).
- **Neo4j's answer**: `test/differential/run_differential.py` runs the
  same Cypher against PlexariDB and Neo4j over Bolt (see its README).
- **The plain PostgreSQL path a fast path replaces**: run the statement
  with the `plexaridb.*` switch off and on in the same test and compare;
  the gate's differential (`./scripts/ci/fastpath-diff.sh`) does this for
  generated Cypher over every switch in `test/fastpath/switches.txt`.

## Verify

- `./test/run_regress.sh <name>` green after the copy, and
  `./test/run_regress.sh all` green (tests run side by side there, which
  is where shared-state mistakes show).
- `bash scripts/check-test-isolation.sh`, `check-regress-vacuous.sh`,
  `check-regress-locale.sh` and `check-plan-tests-pin-statistics.sh` pass.
- Before calling it done, `./docker-dev.sh check`.  The gate runs the
  regress suite on a throwaway server of its own; a failure seen only there
  usually reproduces with `./test/run_regress.sh all` rather than alone.

## More

- [`docs/src/content/docs/contributing/testing.md`](../../docs/src/content/docs/contributing/testing.md):
  the test tiers and the `.env` settings the suites expect.
- [`CONTRIBUTING.md`](../../CONTRIBUTING.md): Tiers 1-3 and the gate.
- [`agents/skills/isolation-and-tap.md`](isolation-and-tap.md):
  concurrency specs and TAP tests.
