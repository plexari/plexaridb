---
title: Testing Guide
description: The PlexariDB test pyramid — pg_regress, isolation, TAP, health/metrics, and Bolt suites — how to run each tier, and how to add a test.
---

PlexariDB uses standard PostgreSQL test infrastructure plus Python suites for
the network protocols. All commands assume the dev container is running
(`./docker-dev.sh start` — see [Development](/contributing/development/)).

## The test pyramid

| Suite | Count | Runner | What it covers |
|-------|-------|--------|----------------|
| pg_regress | %%tests.regressSuites%% SQL tests | `bash test/run_regress.sh all` | SQL functions, Cypher, algorithms, error handling |
| Isolation | %%tests.isolationSpecs%% specs | `bash scripts/ci/isolation.sh` | Concurrent safety (`pg_isolation_regress`) |
| TAP | %%tests.tapScripts%% Perl scripts | `bash scripts/ci/tap.sh` | Server lifecycle: crash recovery, restart, backup/restore, multi-DB |
| Health / metrics | %%tests.restTests%% pytest tests | `python -m pytest test/test_rest_api.py -v` | `/health` and `/metrics` on the metrics port |
| Bolt driver | %%tests.boltTests%% pytest tests | `cd drivers/python && python -m pytest tests/ -v` | Bolt wire-protocol conformance |
| CI checks | — | `bash scripts/ci/run.sh` | build, lint, typecheck, regress, TAP, smoke |

The suites are tiered by cost: run the cheap ones constantly, the full gate
once before a PR.

## Tier 1 — inner loop (seconds)

```bash
make test-main        # the core pg_regress tests (the "main" schedule)
```

Run this after every meaningful change. It is fast enough to never break flow.

## Tier 2 — the pre-PR gate

```bash
./docker-dev.sh check    # or: make check-local
```

This is the one command that means "my change is safe to propose", and the longest:
it prints each step's wall time, and the whole gate's at the end. The steps after
the build run side by side, `GATE_JOBS` at a time (default 6), each in databases
of its own, and each step's output prints whole, in order; a step past its wall
limit is stopped and fails the gate. The regress suite, the TCK, the fast-path
differential, and the isolation specs with the regress tests that count planner runs
each run on a server of their own: a container from the dev container's image with
the build just installed and a fresh cluster on tmpfs, started after the build and
removed at the end, so no step meets another's databases, sessions or checkpoints.
`./docker-dev.sh check --serial` runs the steps one at a time; a parallel run and a
`--serial` run both start the four servers, and on top of the dev container they can
take up to 4 GB of shared buffers each and up to 32 GB each for their clusters, which
live in memory (`gate_server_start` in `docker-dev.sh`). `bash scripts/ci/gate-modes.sh`
checks that the two modes reached the same verdicts, every rule and step once. The
gate expects the dev container started with four settings in `.env` (gitignored), which
`docker-compose.yml` passes to the server:

| Setting | Why |
|---|---|
| `PDB_JANITOR=off` | the regress and isolation suites run their own store rebuilds and check stores that stay stale; a rebuild the janitor starts between two steps makes them flaky (a TAP test checks the janitor on a cluster of its own) |
| `PDB_DELTA_CAPACITY=250000` | the overflow tests fill the delta, and their time grows with its size |
| `PDB_DELTA_MAX_DBS=64` | the gate's steps run side by side, and every database they make holds a delta slot while it lives: more than the default 16 (64 slots of 250,000 entries are about 770 MB of shared memory) |
| `PDB_MAX_CONNECTIONS=300` | those steps side by side hold more sessions at once than the default 100 |

A change to `.env` takes effect only when the container is recreated
(`docker compose up -d --force-recreate plexaridb-dev`; the data volume stays). A
plain restart keeps the old values. Recreating also drops what was installed in the
container since it was created, so build and install again afterwards.

It runs:

| Stage | What |
|-------|------|
| static checks | every `scripts/check-*.sh`, each holding one rule, and the lint |
| build | compile + install the extension, every C file against each supported PostgreSQL's headers |
| fuzz | the Cypher lexer, parser, expression parser and packed-parameter decoder: each corpus replayed under ASan and UBSan, then 30 s of libFuzzer per target, each held to a coverage floor (`make cypher-fuzz`; `fuzz/gate.sh` says why) |
| regress | full pg_regress suite (%%tests.regressSuites%% tests) |
| isolation | all %%tests.isolationSpecs%% concurrency specs (auto-discovered, none hardcoded) |
| tap | server lifecycle suite |
| audit | fast advisory security scan (never fails the gate — read its output if you touched parsers, SQL composition, or auth) |
| instruments, fast paths, TCK | that the verifiers run; generated Cypher at the defaults and at every fallback; the openCypher TCK when `src/query/` changed |
| drivers | the Bolt and health/metrics suites, the bench harness and the README's examples |
| docs | every example on this site, and the site build with its link check |

Everything in this gate must pass before you open a PR.

## Tier 3 — targeted suites

Run the ones that match your change:

```bash
# Cypher parser/planner/executor → openCypher conformance against the baseline
bash scripts/ci/tck-diff.sh    # what the gate runs when src/query/ changes
make test-tck-quick            # fast spot-check (100 MATCH scenarios)

# Build/ABI/portability → PG version matrix
make test-pg-all               # every supported PostgreSQL, cold build each

# Memory management or a parser → sanitizers / fuzzing
bash scripts/ci/sanitizer.sh   # ASan + UBSan
docker exec plexaridb-dev sh -c 'cd /plexaridb && make cypher-fuzz'  # the fuzz targets as the gate runs them (needs clang, ~1 min)
bash scripts/ci/fuzz_cypher.sh # random Cypher queries against the running server

# Bolt server (bolt/) or the metrics port → its Rust tests, then the Python suites
# (need the running dev container)
make bolt-test
cd drivers/python && python -m pytest tests/ -v
python -m pytest test/test_rest_api.py -v

# Anything near the enterprise boundary
bash scripts/check-license-boundary.sh
```

## Running pg_regress in detail

`test/run_regress.sh` is the entry point for all regression runs. It builds a
template database (the extension, its SQL modules and every optional module),
then runs each test in a database of its own cloned from it, four at a time:

```bash
bash test/run_regress.sh              # the main schedule
bash test/run_regress.sh all          # every schedule
bash test/run_regress.sh <test_name>  # one or more specific tests
bash test/run_regress.sh algorithms   # a single schedule
bash test/run_regress.sh all --jobs 8 # more at a time (--serial for one)
```

Tests are grouped into schedules under `test/schedule/`:
`main`, `hardening`, `extended`, `cypher_extra`, `algorithms`, `features`.
A regress test never drops the extension (`scripts/check-drop-extension.sh`);
a test that must is a TAP test, against a cluster of its own.

On failure, the diff between actual and expected output is written to
`test/regression.diffs`. **The diff is the assertion** — pg_regress compares
the actual output of `test/sql/<name>.sql` against
`test/expected/<name>.out` line by line.

## Adding a regression test

Tests and their expected output are committed **together with the feature** —
one commit containing the implementation, the test SQL, and the expected
output. Never split them.

1. **Add SQL** to the appropriate existing file in `test/sql/` (one file per
   feature area — don't create a new file per feature). For a genuinely new
   area, create `test/sql/plexaridb_<area>.sql` and add a
   `test: plexaridb_<area>` line to the right schedule in `test/schedule/` so
   the suite picks it up.
2. **Generate the expected output**. pg_regress writes `test/results/` as the
   container's user, so copy it inside the container:
   ```bash
   bash test/run_regress.sh <test_name>
   docker exec plexaridb-dev cp /plexaridb/test/results/<test_name>.out \
                                 /plexaridb/test/expected/<test_name>.out
   ```
3. **Review the output before committing.** The `.out` file is both the
   assertion and the documentation of behavior. Check every `ERROR` line: is
   it an intentional error-handling test, or a real bug you just baked into
   the expected output?
4. **Re-run to confirm it passes** against the saved expected output, then
   run the full suite:
   ```bash
   bash test/run_regress.sh <test_name>
   bash test/run_regress.sh all
   ```
5. **Commit** `test/sql/<name>.sql` and `test/expected/<name>.out` together
   with the code change.

### Writing tests that don't break other tests

Each regress test runs in a database of its own, so its data reaches no other
test. Isolation specs, TAP clusters and the dev database are shared, so there:

- **Unique labels** — use `MyFeaturePerson`, not `Person`; other specs create
  `Person` nodes too.
- **Scoped cleanup** — `MATCH (n:MyFeaturePerson) DETACH DELETE n`, never a
  bare `MATCH (n) DETACH DELETE n` or unfiltered `DELETE`.
- **Idempotent setup** — `CREATE EXTENSION IF NOT EXISTS plexaridb;`. Never
  `DROP EXTENSION plexaridb` outside a TAP test's own cluster
  (`scripts/check-drop-extension.sh` holds this).

A regress test's own database does not cover what the whole cluster shares:
roles, and each backend's kept plans. `test/run_regress.sh` places those
tests in lists of its own:

- **A test that creates, alters or drops roles** goes in `SHARED_TESTS`.
  Those tests run one after another in `contrib_regression` while the
  other workers take from the queue.
- **A test that reads `planner_runs`** (from `pdb_expand_cache_stats()`)
  goes in `ALONE_TESTS`. A role change in any database makes every backend
  plan its kept plans again, so a count read beside other tests moves by
  chance. These tests run after every worker is done, with nothing else on
  the cluster. `scripts/check-planner-count-alone.sh` fails a test that
  reads the count and is missing from the list.

Everywhere:

- **Name your columns** — `RETURN count(*) AS cnt`, so the expected output is
  stable and readable.
- **Order-independent assertions** — `collect()` does not guarantee order;
  sort explicitly or check element presence.

## Isolation tests (concurrency)

Specs live in `test/isolation/specs/*.spec` and use PostgreSQL's
`pg_isolation_regress` format (sessions, steps, permutations).

```bash
bash scripts/ci/isolation.sh            # every spec (auto-discovered)
EVAL_FAST=1 bash scripts/ci/isolation.sh  # 3 representative specs
```

To add one: create `test/isolation/specs/<name>.spec` with its expected output
in `test/isolation/expected/`. The runner discovers specs automatically — no
list to update.

## TAP tests (server lifecycle)

Perl TAP tests in `test/tap/t/` spin up their own throwaway clusters via
`PostgreSQL::Test::Cluster`, covering extension lifecycle, crash recovery with
WAL replay, graceful and abrupt restart, data integrity across restarts,
resource limits, multi-database use, and `pg_dump`/`pg_restore` round-trips.

```bash
bash scripts/ci/tap.sh    # also runs as part of ./docker-dev.sh check
```

New TAP tests follow PostgreSQL TAP conventions and are picked up from
`test/tap/t/*.pl` automatically.

## Protocol tests (Python)

Both suites need the dev container running (PostgreSQL plus the Bolt server).

```bash
# Bolt conformance — exercises the wire protocol with real drivers
cd drivers/python && python -m pytest tests/ -v

# /health and /metrics on the metrics port
python -m pytest test/test_rest_api.py -v
```

Add Bolt tests to `drivers/python/tests/test_driver.py` and health/metrics
tests to `test/test_rest_api.py`.

## CI checks

```bash
bash scripts/ci/run.sh
```

runs, in order: `build`, `lint`, `typecheck`, `test` (main regress schedule),
`tap`, `smoke` — each a standalone script in `scripts/ci/` you can also run
individually. Other scripts in that directory cover sanitizers
(`sanitizer.sh`), Cypher fuzzing (`fuzz_cypher.sh`), crash safety
(`crash_safety.sh`), memory-leak checks (`memleak_check.sh`), and a diff-aware
security audit (`pre-commit-audit.sh`).

The license boundary check (`scripts/check-license-boundary.sh`) fails when
it finds, among other forms, C source that includes an enterprise header or
SQL that uses one of the enterprise extension's function-name prefixes
(`LICENSE-BOUNDARY.md` in the repository root lists them all). It is a
search, not a proof.

## Don't delete tests to make them pass

"Make the tests pass" means fix the code. If a test is genuinely wrong,
document why in the commit message before changing its expected output — and
review the new `.out` diff line by line.

For environment setup and the build/reload cycle, see
[Development](/contributing/development/). For a runtime overview of the
components these suites exercise, see [Architecture](/concepts/architecture/).
