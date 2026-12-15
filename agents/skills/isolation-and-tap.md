# Isolation specs and TAP tests

Read this before adding or changing a concurrency spec or a Perl TAP test,
under `test/isolation/` and `test/tap/`, or the runners
`scripts/ci/isolation.sh` and `scripts/ci/tap.sh`.

## What these are

- **Isolation specs** (`test/isolation/specs/<name>.spec`, expected output in
  `test/isolation/expected/<name>.out`) use PostgreSQL's
  `pg_isolation_regress`: sessions, steps, and permutations that interleave
  them.  They test what concurrent sessions see: snapshots, blocking,
  deadlocks, serialization failures.  `scripts/ci/isolation.sh` discovers
  every spec; there is no list to update.
- **TAP tests** (`test/tap/t/NNN_<name>.pl`) use PostgreSQL's
  `PostgreSQL::Test::Cluster` to make throwaway clusters of their own and
  test server lifecycle: crash and restart, recovery, replicas, backup and
  restore, `pg_upgrade`, several databases.  Shared helpers live in
  `test/tap/perl/` (not a `lib/` directory: `.gitignore` ignores `lib/`).

## Isolation: procedure

1. Write the spec.  Start the first setup block with
   `CREATE EXTENSION IF NOT EXISTS plexaridb;`, then delete your own id
   range, so a run that stopped part-way leaves nothing in the way.  Use a
   label and node and edge ids no other spec uses
   (`tam_delta_visibility.spec` uses `IsoTamDelta` and ids 922000-922099).
2. Run it alone (from the repository root; this recreates the suite's
   database, `contrib_regression_iso`, and loads the modules):
   ```bash
   bash -c 'source scripts/ci/lib.sh && run_isolation <name>'
   ```
3. Read `test/isolation/output_iso/results/<name>.out`, then copy it
   inside the container (the file is root-owned):
   ```bash
   docker exec plexaridb-dev cp /plexaridb/test/isolation/output_iso/results/<name>.out \
                                 /plexaridb/test/isolation/expected/<name>.out
   ```
4. Run the whole suite, `bash scripts/ci/isolation.sh`, not just yours
   (below says why).  `EVAL_FAST=1` runs three specs, for a quick look only.

## Isolation: rules that bite

- **All specs share one database**, one after another.  Teardown removes
  everything any permutation inserted, edges then nodes, committed before
  any store build: later specs expect an empty graph, and a leftover row
  fails a spec that passes alone.
- **A setup block is one transaction.**  Its statements go to the server
  as one multi-statement query.  A store build sees committed rows only,
  so `INSERT ...; SELECT pdb_graph_store_build();` in one block leaves
  those rows in the delta, not the base.  Use several `setup { }` blocks,
  each its own transaction, when rows must be in the base
  (`tam_delta_visibility.spec` shows the pattern).
- **Setup and teardown print nothing that depends on other specs.**
  `pdb_graph_store_build()` returns whether the whole database's store
  holds a node, so call it as `DO $$ BEGIN PERFORM
  pdb_graph_store_build(); END $$;` or print
  `pdb_graph_store_build() IS NOT NULL` (`check-isolation-shared-output.sh`).
- **A step's block cannot hold a closing brace.**  The spec scanner ends
  the block at the first `}`, even inside a string.  Write
  `CREATE (n:L) SET n.i = i` instead of a Cypher map `{i: i}`, and
  `jsonb_build_object()` instead of `'{}'::jsonb`.
- **Something must be held open across another session's step**
  (`check-isolation-interleave.sh`): an open transaction or a session
  advisory lock, or a step marked blocked.  Steps that each autocommit
  run one after another and can show no concurrency bug.  A spec that is
  sequential on purpose says why in a
  `# isolation-interleave: none -- <why>` line.
- **A spec that runs `EXPLAIN` analyzes its tables in setup.**  Autovacuum
  stays on in this suite and may analyze a graph table between specs
  (`check-plan-tests-pin-statistics.sh`).
- **The server allows prepared transactions.**  `run_isolation` refuses a
  server with `max_prepared_transactions = 0`; `docker-compose.yml` sets 8.
- **Turn the janitor off for local runs** (`PDB_JANITOR=off` in `.env`,
  then recreate the container): a store build the janitor starts between
  two steps makes a spec that asserts a stale store flaky.

## TAP: procedure

1. Copy the cluster set-up of a neighbouring test, for example
   `test/tap/t/002_crash_recovery.pl`:
   ```perl
   my $node = PostgreSQL::Test::Cluster->new('primary');
   $node->init;
   $node->append_conf('postgresql.conf', "shared_preload_libraries = 'plexaridb'");
   $node->append_conf('postgresql.conf', "plexaridb.csr_janitor_enabled = off");
   $node->start;
   $node->safe_psql('postgres', 'CREATE EXTENSION plexaridb');
   $node->safe_psql('postgres', 'ALTER DATABASE postgres SET search_path = plexaridb, public');
   ```
2. Run one file inside the container as the `postgres` user (`initdb`
   refuses root), with scratch directories of its own:
   ```bash
   docker exec plexaridb-dev sh -c 'mkdir -p /tmp/tap_one/data /tmp/tap_one/log && chown -R postgres:postgres /tmp/tap_one'
   docker exec plexaridb-dev su - postgres -c 'cd /plexaridb && \
     PATH=/usr/lib/postgresql/16/bin:$PATH \
     PG_REGRESS=/usr/lib/postgresql/16/lib/pgxs/src/test/regress/pg_regress \
     TESTDATADIR=/tmp/tap_one/data TESTLOGDIR=/tmp/tap_one/log \
     prove -v --exec "perl -I /usr/lib/postgresql/16/lib/pgxs/src/test/perl" test/tap/t/<file>.pl'
   ```
   The log is `/tmp/tap_one/log/regress_log_<file>`.
3. Run the suite, `bash scripts/ci/tap.sh` (files side by side,
   `TAP_JOBS`, default 8; a file past `TAP_FILE_LIMIT` seconds, default
   600, fails; `EVAL_FAST=1` runs three).  On failure it prints the end of
   each failed file's log.

## TAP: rules that bite

- **Every cluster preloads plexaridb.**  Without
  `shared_preload_libraries = 'plexaridb'` there is no shared delta pool
  and no WAL resource manager for the store: graph writes are refused, and
  a crash cannot be replayed.  `002_crash_recovery.pl` asserts the refusal
  on a cluster without it.
- **A test that builds the store turns the janitor off**
  (`check-tap-janitor.sh`): a janitor build beside the test's own makes
  that one skip with a NOTICE, and `safe_psql` fails on anything written
  to standard error.
- **Start a killed node with `start_after_crash($node)`**
  (`use FindBin; use lib "$FindBin::RealBin/../perl"; use StartAfterCrash;`).
  After `kill9` a backend can still be attached to shared memory, and a
  plain start then fails with "pre-existing shared memory block ... is
  still in use", which bails out every later file
  (`check-tap-crash-start.sh`).
- **After killing one backend, wait for the restart in the log**
  (`wait_for_log`) before the next statement
  (`check-tap-backend-kill-wait.sh`): the server answers until the
  postmaster notices the death.
- **A test that runs `EXPLAIN` runs `ANALYZE` or sets `autovacuum = off`**
  on its cluster (`check-plan-tests-pin-statistics.sh`).
- **`DROP EXTENSION plexaridb` is allowed only here**, against a cluster
  the test made itself (`check-drop-extension.sh`).
- **Perl `scalar(glob(...))` is not a count**; it returns one name, then
  `undef`.  Count with `my @f = glob($pat); scalar @f`.
- **Scratch clusters use disk.**  A file that passes removes its clusters;
  one that fails keeps them under `TESTDATADIR`, as does any run with
  `PG_TEST_NOCLEAN` set.  `tap.sh` empties its own `/tmp/tap_ci` at the
  start of each run; remove directories you made by hand with their full
  path (`docker exec plexaridb-dev rm -rf /tmp/tap_one`), and check free
  disk before a series of heavy runs.

## The assertion build

The packaged PostgreSQL compiles `Assert()` out, so a whole class of memory
errors passes every other suite.  `bash scripts/ci/build-matrix.sh
16-cassert` builds `docker/Dockerfile.pg16-cassert` (PostgreSQL 16 with
`--enable-cassert`), runs the main schedule and the tests that install
pgvector, then `isolation.sh` and `tap.sh` inside that container, and fails
on any failed assertion.  CI runs the same entry
(`.github/workflows/cross-version.yml`).  The container is started with
`--init`, so processes a TAP test orphans are not adopted by the server.
Logs: `/tmp/regress-pg16-cassert.log`, `/tmp/isolation-pg16-cassert.log`,
`/tmp/tap-pg16-cassert.log`.

Read a failure by three signals: a `TRAP:` line (an assertion; the backend
dies); `WARNING: problem in alloc set ...: detected write past chunk end`
(printed when the memory context is next checked, so the culprit is a
statement before it); and errors carrying the freed-memory fill byte, `0x7f`, such as
absurd column counts or "pfree called with invalid pointer".

## Verify

- Your spec or file passes alone, and the whole suite passes:
  `bash scripts/ci/isolation.sh`, `bash scripts/ci/tap.sh`.
- The rules above pass: `bash scripts/check-isolation-interleave.sh`,
  `check-isolation-shared-output.sh`, `check-tap-crash-start.sh`,
  `check-tap-janitor.sh`, `check-tap-backend-kill-wait.sh`,
  `check-plan-tests-pin-statistics.sh`, `check-drop-extension.sh`.
- For memory-sensitive C changes, `bash scripts/ci/build-matrix.sh 16-cassert`.
- Before calling it done, `./docker-dev.sh check`, which runs both suites.

## More

- [`docs/src/content/docs/contributing/testing.md`](../../docs/src/content/docs/contributing/testing.md):
  the tiers and the `.env` settings the suites expect.
- [`agents/skills/regress-tests.md`](regress-tests.md): pg_regress tests.
- PostgreSQL's `src/test/isolation/README` and `src/test/perl/README`: the
  spec format and the TAP cluster API.
