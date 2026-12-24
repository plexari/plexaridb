# AGENTS.md

Guidance for AI coding agents working in this repo, whichever tool runs
them (`CLAUDE.md` only points here).  People contributing by hand will find
the same rules in `CONTRIBUTING.md`.  Keep it short and true — when a fact
here drifts from the code, fix the code reference or this file, don't work
around it.

## Task guides

Procedures for specific kinds of work live in `agents/skills/`.  Read the
matching guide before starting:

- [`agents/skills/regress-tests.md`](agents/skills/regress-tests.md) - adding or changing a pg_regress test under `test/sql/` and `test/expected/`
- [`agents/skills/isolation-and-tap.md`](agents/skills/isolation-and-tap.md) - concurrency specs under `test/isolation/` and Perl TAP tests under `test/tap/`
- [`agents/skills/sql-functions.md`](agents/skills/sql-functions.md) - adding, changing or removing a `pdb_*` SQL function, and the generated files it drifts
- [`agents/skills/fast-paths.md`](agents/skills/fast-paths.md) - a fast path that answers instead of the plain SQL path: its switch, the differential, row security
- [`agents/skills/cypher-planner.md`](agents/skills/cypher-planner.md) - the Cypher parser, planner or executor under `src/query/`
- [`agents/skills/store-format.md`](agents/skills/store-format.md) - the graph store under `src/engine/`: its file format, delta, rebuilds and caches
- [`agents/skills/security-review.md`](agents/skills/security-review.md) - reviewing a change to a parser, authentication, SQL composition, row security or a store reader
- [`agents/skills/comment-style.md`](agents/skills/comment-style.md) - writing or auditing any comment

Reference rather than procedure: [`CONTRIBUTING.md`](CONTRIBUTING.md) (layout,
test tiers, "adding a new function"), [`docs/COMMENT_STYLE.md`](docs/COMMENT_STYLE.md),
[`docs/security/playbook.md`](docs/security/playbook.md), and, for *using*
PlexariDB from an agent rather than changing it,
[`docs/src/content/docs/getting-started/for-agents.md`](docs/src/content/docs/getting-started/for-agents.md).

## What this is

**PlexariDB** — a Postgres extension that adds Cypher + the Bolt protocol, and
runs graph queries under the *same MVCC snapshot* as pgvector, full-text
search, and ordinary SQL. That single snapshot, not raw speed, is what sets it
apart from a stack of separate stores
(see `docs/src/content/docs/concepts/snapshot-consistency.md`). It ships as
**two extensions** over a versioned C ABI:

- `plexaridb` (Apache 2.0) — the engine: Cypher, Bolt, 100+ graph algorithms
- `plexaridb_enterprise` (commercially licensed) — tamper-evident audit chain, SIEM export, field encryption,
  graph-aware access control; a separate extension, not in this repository

The core builds and runs without it, and the core never depends on the
enterprise extension: `scripts/check-license-boundary.sh` searches for
the usual forms of such a dependency, in the gate and on every pull
request into `main`.  Don't move code across it.

## Dev workflow (Docker)

The container is **`plexaridb-dev`**. The host repo (your checkout)
is bind-mounted directly at **`/plexaridb`** — host edits are live there, no
copy step.

```bash
# Edit on host, then build + install IN the container:
docker exec plexaridb-dev sh -c 'cd /plexaridb && make && make install'
```

**`plexaridb` is in `shared_preload_libraries`.** A C change is only picked up
after `make install` *then* `docker restart plexaridb-dev`. Restarting before
installing loads the *old* `.so`. (Runtime SQL in `sql/modules/` reloads
without a restart; a `CREATE OR REPLACE` against the live DB is enough:
`PDB_RELOAD_DEFAULT_MODULES=1 scripts/load_runtime_modules.sh <container> <db>`
re-applies every default module. The modules are also part of the install
script `CREATE EXTENSION plexaridb` runs, so a module edit needs `make` as
well, to rebuild that script for fresh installs.)

Files pg_regress writes (`test/results/*.out`) are root-owned — remove them via
`docker exec plexaridb-dev rm /plexaridb/test/...`, not from the host.

## Build & test

```bash
make test-main                       # inner loop: 25 core tests, ~7s
./test/run_regress.sh all            # full pg_regress suite, 4 tests at a time (--jobs N, --serial)
./test/run_regress.sh <name>         # one test (or several)
./scripts/ci/isolation.sh            # 104 concurrency specs (core; the enterprise-only ones run where enterprise/ is)
cd drivers/python && pytest tests/   # 141 Bolt-driver tests (conformance, Neo4j import)
pytest test/test_rest_api.py         # 46 health/metrics tests (the metrics port)
./scripts/ci/tck-diff.sh             # openCypher TCK vs tck/baseline_pass.txt, 4 shards (TCK_JOBS; --serial), ~2 min on a quiet host (the gate runs it when src/query/ changes)
./scripts/ci/fastpath-diff.sh        # generated Cypher, defaults vs every switch's fallback (test/fastpath; in the gate)
bash scripts/ci/compile-matrix.sh    # every C file against PG 15-18 headers, compile only, ~1.5 min (in the gate)
bash scripts/ci/build-matrix.sh      # five cold builds + the main schedule per version (isolation and TAP too on the assertion build), ~30 min
bash scripts/ci/upgrade-matrix.sh    # pg_upgrade 15->16->17->18 of a cluster holding a graph (TAP 046), ~15 min
./docker-dev.sh check                # pre-PR gate: static checks (every scripts/check-*.sh, lint.sh among them), build, regress, isolation, TAP, audit, instruments, fast paths, Bolt and health/metrics suites; the steps after the build side by side (GATE_JOBS; --serial)
```

**`./docker-dev.sh check` is the gate** — run it before you call a change
done.  CI runs on pushes and pull requests to plexari/plexaridb:
`cross-version.yml` runs `scripts/ci/build-matrix.sh`, one job per entry (a
cold build and the main schedule on PostgreSQL 15-18, and the assertion
build, which also runs the isolation specs and TAP); `ci.yml` runs the
sanitizer build, the Bolt server's checks, the runtime images, the
secret scan and the source checks; `license-boundary.yml`
checks the license boundary; and `sign-off.yml` checks that the commits of
a pull request from a fork are signed off.  The local gate covers more (the full regress
suite, the health/metrics and Bolt suites, the fast-path differential), so
CI does not substitute for it.  `release-artifacts.yml` builds the release
tarballs and installs each one; on a version tag it then publishes the release.

Test counts and how to run each tier live in `CONTRIBUTING.md` (Tiers 1–3).
The project layout and "adding a new function" walkthrough are there too —
read it rather than duplicating it here.

## Tests are part of the feature

Every behavior change lands with its test **in the same commit**. Don't write a
feature commit and a separate test commit.

Add tests to the existing pg_regress files, don't create standalone scripts:

| Testing | Where |
|---|---|
| SQL / Cypher behavior | `test/sql/plexaridb_<area>.sql` (+ regen `test/expected/<name>.out`) |
| Error handling | same, with expected `ERROR:` lines |
| Bolt protocol | `drivers/python/tests/test_driver.py` |
| Health / metrics (HTTP) | `test/test_rest_api.py` |
| Concurrency | `test/isolation/specs/<name>.spec` |

Regen expected output after adding a test:

```bash
./test/run_regress.sh <name>                 # writes test/results/<name>.out
# review the .out — is every ERROR line intentional? — then:
docker exec plexaridb-dev cp /plexaridb/test/results/<name>.out \
                              /plexaridb/test/expected/<name>.out
./test/run_regress.sh <name>                 # confirm green
```

The diff *is* the assertion — never blind-copy results to expected; read them.

Where an outside reference exists, assert against it and not only against a
value worked out by hand: the openCypher TCK, Neo4j's answer, NetworkX's for
an algorithm, or the plain PostgreSQL path a fast path replaces. Whoever
writes a change and its test shares one set of mistakes; a reference does not.

## Test-design rules (learned the hard way)

- **Each regress test owns its database.** `test/run_regress.sh` clones
  `contrib_regression_template` for every test, so a test's setup, cleanup,
  sequences and counts reach only itself (`check-test-isolation.sh` holds
  the runner to it). Where state IS shared -- isolation specs, TAP clusters,
  the dev database by hand -- use scoped cleanup
  (`DELETE FROM pdb_nodes WHERE node_type = 'MyLabel'`,
  `MATCH (n:MyLabel) DETACH DELETE n`) and unique labels and ids
  (`V42Person` / node id `928001`); use `CREATE EXTENSION IF NOT EXISTS`.
  Never `DROP EXTENSION` plexaridb, CASCADE or not, outside a TAP test
  against the cluster that test creates itself
  (`PostgreSQL::Test::Cluster->new`): not in regress, isolation, the
  Python suites, SQL a CI script runs, the dev database or the bench
  (`scripts/check-drop-extension.sh`).
- **Never `make install`/`installcheck` from a test** — it overwrites the
  running `.so`.
- **Raw `INSERT INTO pdb_nodes` needs `node_labels = ARRAY['Label']`** or
  Cypher `MATCH` won't find the row.
- **A fast path ships with its off switch classified.** Every
  `plexaridb.*` switch is named in `test/fastpath/switches.txt`
  (`check-fastpath-manifest.sh`); the gate's differential runs generated
  Cypher at the defaults and at the fallbacks, and the rows must agree.
  A difference is fixed, not added to `test/fastpath/known.txt`.
- **A new access-control surface ships in the differential.** A policy or
  scope rule on a new kind of read gets cases in the generator
  (`test/fastpath/gen.py`, which already draws row policies on nodes), so
  the gate compares the fast paths with PostgreSQL's own row security on it.
  Where the generator cannot reach the surface (the enterprise extension's
  views), the test compares a tenant's rows with what a superuser reads
  when the policy is applied by hand in SQL.
- **Regress databases sort by code point.** They are created from
  `template0` with locale `C.UTF-8` (`check-regress-locale.sh`), so
  expected output does not depend on the host's locale.
- **Assert behavior, not format.** Accept optimizer variations
  (`pushdown` *or* `Filter`); check value presence, not exact column aliases or
  array order.

## Gotchas that actually bite

- **The tracked source is `src/engine/`, `src/services/`, `src/query/` and
  `src/runtime/`, with the headers in `src/include/`, plus the Rust Bolt
  server in `bolt/`.** Any other
  directory under `src/` in a working copy holds objects left by an old
  build, not source: check with `git ls-files` before reading or editing
  there.
- **Double `'` to escape an apostrophe** in `COMMENT`/string literals
  (`Node2Vec''s`). `make` won't catch a lone `'`; execute against the live DB.
- **SPI: extension DML must use `tcount = 0`** — a positive tcount skips AFTER
  STATEMENT triggers and leaves the CSR cache stale.
- **`pdb_*` functions live in the `plexaridb` schema, not `public`** — the
  inventory is `sql/generated/extension_functions.txt`, gated by
  `check-extension-inventory.sh`. Schema-qualify when querying `pg_proc`.
- **No personal paths.** Derive repo root from `__file__`/`BASH_SOURCE`, never
  hardcode `/home/...`.

## Comments

Write every comment for someone who knows PostgreSQL and Cypher but has
never seen this repo: whole sentences saying what happens and why, outside
names or glossary terms
(`docs/src/content/docs/contributing/glossary.md`), abbreviations spelled
out. No work-order ids, store-version tags, fixture or benchmark names, or
run figures; those belong in commit messages. Words you picked up from an
issue or an earlier session are not the reader's words. When you
touch a comment, check its claims against the code: a stale comment
misleads more than a missing one. The full rule: `docs/COMMENT_STYLE.md`;
the procedure: `agents/skills/comment-style.md`.

## When to stop and ask

Stop and ask the person you are working for before: schema changes, new
dependencies, API/ABI contract changes, anything crossing the license
boundary, or irreversible ops (data deletion, force push).
"Make tests pass" means fix the code, not delete the test.

An outside contribution may need more than that person's yes: most changes
need an issue a maintainer has agreed to before the pull request, and code in
some areas needs an invitation.  Read "What to Send, and How" in
`CONTRIBUTING.md` before opening one, and tell the person if the change needs
an issue first.  The commit sign-off is that person's certification: never add
it unless they have told you to.

## Pointers

- `docs/src/content/docs/concepts/snapshot-consistency.md` — what one snapshot across graph, vector and SQL covers
- `CONTRIBUTING.md` — build, test tiers, layout, code style, comment style
- `docs/security/playbook.md` — security review for parser/auth/SQL-composition diffs
- `docs/` — architecture, deployment, protocols, benchmarks

## Risk tiers
- T1 — architecture/semantics note BEFORE code, human stop-point, same-change
  tests mandatory: `src/query/**` mutate & scoping paths, `sql/extension/`
  schema layer (001_schema.sql, 012_mapped_graph.sql), the index manifest
  (`sql/indexes.toml`), anything touching membership filtering.
- T2 — same-change tests mandatory: remaining `src/**` C.
- Security paths — a diff touching the paths `docs/security/playbook.md` names
  (parsers, auth, SQL composition, row security, store readers) is reviewed
  against that playbook before it is committed: walk its questions for
  those paths, or have a separate reviewer agent do it from the playbook
  and the diff.
- T3 — claims discipline: README/docs — falsifiable claims cite their
  proving test or are reworded; no numbers typed by hand.

## Class-fix rule (non-negotiable)
A change that fixes a bug CLASS is complete only when it also emits the rule: a
constraint, lint, or permanent test that makes recurrence a failure.

`scratch/` is gitignored working space; agent state never enters git.

