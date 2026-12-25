# Contributing to PlexariDB

Thank you for your interest in contributing to PlexariDB! This guide will help you get started.

## What to Send, and How

Bug reports are among the most useful contributions, and need no patch.  For
a pull request, what comes first depends on the change:

| Change | How to start |
|---|---|
| Documentation, a test, or a small fix for a clear bug | Open a pull request directly |
| Anything else: a feature, a refactoring, a new dependency, a change in behavior | Open an issue first, and wait for a maintainer to agree to the approach there |
| The graph store and its on-disk format, WAL and crash recovery, row security, or the C interface other extensions build against | Open an issue to discuss the design; send a pull request only if a maintainer invites one |

A code change in the last row's areas follows the last row, however small;
documentation and tests for them can still come directly.  Mistakes in that
code can lose data or show one tenant another's rows, and passing tests are
not enough to rule that out.

A pull request that needed an agreed issue and has none may be closed without
review.  That is no judgement of the code; open the issue and the work can
be picked up from there.

Code written with an AI assistant is welcome and held to the same standard as
any other.  You answer for all of it: read it, test it, and be able to explain
it in review.

Maintainers review as time allows, and there is no promised response time
for issues or pull requests.  Agreement on an issue means the approach is
welcome, not that the result will be merged.

Report a security vulnerability privately, as [SECURITY.md](SECURITY.md)
describes, never in an issue or a pull request.

## Prerequisites

- **PostgreSQL development headers** (PG15-18): `postgresql-server-dev-XX` (Debian/Ubuntu) or `postgresql-devel` (RHEL/Fedora)
- **Docker** (for containerized builds and testing)
- **make** and a C compiler (GCC or Clang)
- **clang-format** (for code formatting)
- **Python 3 packages for the gate**: `python3 -m pip install -r requirements-dev.txt`,
  into the environment whose `python3` is first on `PATH`.  `./docker-dev.sh check`
  runs its Bolt, health/metrics, bench-harness and documentation suites on the
  host, and refuses to start while one of these packages is missing

## Building from Source

```bash
# Clone the repository
git clone https://github.com/plexari/plexaridb.git
cd plexaridb

# Build
make

# Install into your PostgreSQL installation
make install

# Load the extension in psql
psql -c "CREATE EXTENSION plexaridb;"
```

### Docker Build

```bash
docker compose up -d --build
```

## Running Tests

Run the test gate locally before opening a PR: GitHub CI builds and runs the
main schedule and the isolation specs, and the local gate covers more. Don't
run everything on every change; the suites are tiered by cost so you run the
cheap ones constantly and the full gate once before a PR. All commands assume
the dev container is up (`./docker-dev.sh start`).

The suites, counted against the filesystem by `scripts/check-doc-counts.sh`
(a gate check), so the counts cannot drift silently:

```
pg_regress    — 260 pg_regress tests: core ops, Cypher, APOC,
                optimizer, vector, geo, full-text, projections  (test/sql/)
isolation     — 104 isolation tests: concurrent reads, writes, algorithm
                execution, snapshot consistency    (test/isolation/specs/)
TAP           — 84 TAP tests: server lifecycle, crash recovery, multi-DB
                                                   (test/tap/t/)
Python HTTP   — 46 Python health/metrics tests: the metrics port
                                                   (test/test_rest_api.py)
Bolt driver   — 141 Bolt driver tests: protocol conformance and the Neo4j
                import tools via the neo4j driver  (drivers/python/tests/)
README        — the README's "Try it" examples, run in order against a fresh
                database                           (test/readme/check_readme.py)
```

```bash
bash test/run_regress.sh main           # quick smoke schedule (25 core tests), ~7s
bash test/run_regress.sh all            # full pg_regress (260 tests), ~90s
bash scripts/ci/isolation.sh            # concurrent-safety specs
python3 test/readme/check_readme.py     # the README's examples (--fresh-volume: on a new compose stack)
```

The main pg_regress schedule is green on PostgreSQL 15-18 (the cold-build
matrix, `bench/comparisons/pg_matrix_2026_10_08.md`); PG 16 carries the full
gate, and the gate compiles the tree and resolves its symbols on every
supported version (`scripts/ci/compile-matrix.sh`).  PostgreSQL 14 is not
supported: the edge view is `security_invoker`, a PostgreSQL 15 feature, and on
14 a view would run as its owner and bypass every edge policy.

### Tier 1 — inner loop (run constantly, ~7s)

```bash
make test-main          # the main schedule's core pg_regress tests
```

Run this after every meaningful change. It's fast enough to never break flow.

### Tier 2 — the pre-PR gate (run before opening a PR)

```bash
./docker-dev.sh check            # or: make check-local
./docker-dev.sh check --serial   # the steps after the build one at a time
./docker-dev.sh check --docs     # a change to prose only: the rules, the README and docs examples, the docs build
```

`--docs` is the documentation gate.  It refuses to start unless every path
that differs from `origin/main` is prose that `scripts/ci/gate-scope.sh`
lists: Markdown in the top directory and under `docs/`, `agents/` and
`.github/`; the documentation site's content; the `README.md` directly in
a top-level directory other than `test/`, `tck/` and `bench/`; and
`drivers/python/README.md`.  Any other change needs the whole gate.
`GATE_BASE` names another commit to compare with, for a branch that will
merge into something other than `origin/main`; only `--docs` reads it.

This is the one command that means "my change is safe to propose."  The
steps up to the build run one after another; the steps after it run side by
side, `GATE_JOBS` at a time (default 6), each in databases of its own, and
each step's output prints whole, in order, with its wall time, and the
whole gate's at the end.  A step still running past its wall limit is
stopped and fails the gate.  The regress suite, the TCK, the fast-path
differential, and the isolation specs with the regress tests that count
planner runs (those two one after the other) each run on a server of their
own: a container from the dev container's image with the build just
installed and a fresh cluster on tmpfs, started after the build and removed
at the end (`plexaridb-dev-regress`, `-tck`, `-fastpath`, `-alone`), so no
step meets another's databases, sessions, delta slots or checkpoints.  A
parallel run and a `--serial` run both start the four servers; on top of the
dev container they can take up to 4 GB of shared buffers each and up to
32 GB each for their clusters, which live in memory (`gate_server_start` in
`docker-dev.sh`).  The TAP suite starts
once the steps that load the host most are done.  Each run writes its
verdicts, every later step's output and its own servers' logs to a
directory of its own, `/tmp/pdb_gate/<container>/<time>-<mode>-<pid>/`
(`PDB_GATE_ROOT` moves the root), so two gates never share a file.  The
gate, the build matrix and the upgrade matrix each load the whole host, so
a second one waits until the first has ended
(`scripts/with-host-lock.sh`, which also holds the host for a command of
your own).  Without the `flock` program (macOS has none), or with a
different `PDB_HOST_LOCK` in each run, they do not wait: start one at a
time there.
`bash scripts/ci/gate-modes.sh` checks that a parallel run and a `--serial`
run reached the same ones, every rule and step once.  The server needs
enough delta slots and connections for the steps side by side
(`PDB_DELTA_MAX_DBS=64` and `PDB_MAX_CONNECTIONS=300` in `.env`); before
the steps start, the gate counts the free slots and names the databases
that hold the rest.  It runs:

| Stage | What | Count |
|-------|------|-------|
| rules | every `scripts/check-*.sh`, `scripts/ci/lint.sh` among them (through `check-lint.sh`: header guards, comment smells, cppcheck, pgspot, SQL duplicate definitions, license headers) | — |
| build | compile + install the extension | — |
| regress | full `pg_regress` suite | the pg_regress count above |
| isolation | all concurrency specs (auto-discovered) | the isolation count above |
| tap | server lifecycle (restart, crash, backup, multi-db) | the TAP count above |
| audit | fast grep/awk security scan (advisory — prints hits to review) | — |
| fast paths | generated Cypher at the default switches against every fallback (`scripts/ci/fastpath-diff.sh`) | 2 seeds |

**Everything in this gate must pass before you submit a PR.** The security audit
is advisory: it never fails the gate, but read its output if you touched
parsers, SQL composition, or auth.  cppcheck's findings are not advisory:
`scripts/ci/lint.sh` fails on any one, with PostgreSQL's macros given to
cppcheck by `tools/cppcheck/postgres.cfg`, and a false positive is
suppressed on the line before it with its reason
(`/* cppcheck-suppress <id> ; why */`).  The gate's summary ends with
lint's notes: the count of cppcheck's findings and any lint check that
could not run because its tool is missing.  Every script in
`scripts/ci/` is run by the gate or named in `GATE_EXEMPT_CI_SCRIPTS` in
`docker-dev.sh` with the reason (`scripts/check-ci-in-gate.sh`).

### Tier 3 — targeted (run only when you touched the relevant area)

These are expensive and area-specific. Run the ones that match your change:

```bash
# Touched the Cypher parser/planner/executor → openCypher conformance (~12 min)
make test-tck                 # full TCK (3897 scenarios)
make test-tck-quick           # fast spot-check (100 MATCH scenarios)
./scripts/ci/tck-diff.sh      # the TCK against tck/baseline_pass.txt, as the gate runs it
```

The gate runs `tck-diff.sh` whenever `src/query/` differs from `origin/main`.
It needs a Python of its own, with the `tzdata` release the TCK's expected
temporal results were recorded with (`tck/requirements.txt`); make it once:

```bash
python3 -m venv .venv-tck
.venv-tck/bin/python -m pip install -r tck/requirements.txt
```

`TCK_PYTHON` names another interpreter.  Without one the gate stops before
it builds and prints these two commands.

```bash

# Touched the build, ABI, or anything portability-sensitive → PG version matrix
make test-pg-all              # PG 15/16/17/18, cold build each

# Added a fast path, or touched one → its switch belongs in test/fastpath/switches.txt
# (scripts/check-fastpath-manifest.sh fails until it is classified), and a long
# differential run over fresh seeds finds what the gate's two seeds miss
bash scripts/ci/fastpath-diff.sh --campaign 3600

# Touched memory management or a parser → sanitizers / fuzzing
bash scripts/ci/sanitizer.sh main  # ASan + UBSan: the smoke statements, then the main schedule (CI runs this)
docker exec plexaridb-dev sh -c 'cd /plexaridb && make cypher-fuzz'  # the fuzz targets as the gate runs them (needs clang, ~1 min)
bash scripts/ci/fuzz_cypher.sh  # random Cypher queries against the running server

# Touched security-sensitive paths → map your diff to the security playbook
bash scripts/ci/pre-commit-audit.sh   # which SEC-NN classes your change touches

# Touched the Bolt server (bolt/) or the metrics port → Python suites (need a running server).
# make bolt builds it (scripts/install-rust.sh installs the pinned toolchain); the gate's
# static checks hold it with scripts/check-bolt-sql-binding.sh, check-bolt-auth.sh and
# check-bolt-deps.sh (a new crate is a new dependency: a maintainer approves it into
# bolt/deps-approved.list first)
make bolt-test                # the server's Rust tests, decoders fed generated input
cd drivers/python && python -m pytest tests/ -v
python -m pytest test/test_rest_api.py -v

# Touched anything near the license boundary
bash scripts/check-license-boundary.sh
```

If you're unsure which Tier 3 suites apply, run Tier 2 (`./docker-dev.sh check`)
— it covers the common cases — and ask in your PR which targeted suites a
reviewer wants for your change.

## Code Style

### C Code

- Follow the `.clang-format` configuration in the repository root
- Run `clang-format -i src/**/*.c src/**/*.h` before committing
- Use `snake_case` for all C identifiers (functions, variables, types)
- Prefix internal functions with the module name (e.g., `cypher_parse_`, `gs_store_`)
- Use PostgreSQL coding conventions for memory management (`palloc`/`pfree`, memory contexts)

### SQL Functions

- Prefix all SQL-facing functions with `pdb_` (e.g., `pdb_shortest_path`, `pdb_create_graph`)
- Use lowercase for SQL keywords in definitions
- Include `STRICT` and `VOLATILE`/`STABLE`/`IMMUTABLE` annotations as appropriate

### General

- Keep lines under 100 characters where practical
- Add comments for non-obvious logic
- Every public function needs a header comment explaining purpose, parameters, and return value

### Comments

Public contributions are read line-by-line by people who weren't in
the room when the code was written.  The bar is described in
[`docs/COMMENT_STYLE.md`](docs/COMMENT_STYLE.md): explain *what the
code does and why* in present tense, without leaking session
narrative, bug archaeology, benchmark numbers from a specific run,
or forward-looking TODOs without a tracking link.  Write for a reader
who knows PostgreSQL and Cypher but not this project: whole sentences,
and the project's own words only as the
[glossary](docs/src/content/docs/contributing/glossary.md) defines them.

## Project Layout

| Directory | Contents |
|-----------|----------|
| `src/engine/` | Core graph engine (algorithms, storage, CSR, WAL) |
| `src/services/` | Co-engine subsystems (consistency, memory) |
| `src/query/` | Cypher parser, planner, executor |
| `src/runtime/` | `_PG_init`, GUC registration, ABI exports |
| `src/include/` | Public C headers (`plexaridb.h`, `plexaridb_abi.h`, …) |
| `bolt/` | The Bolt server `plexaridb-bolt` (Rust), with its HTTP port serving `/health` and `/metrics` |
| `sql/extension/` | SQL bundled into `CREATE EXTENSION plexaridb` (Apache 2.0) |
| `sql/modules/` | SQL modules (Apache 2.0): the default ones are appended to the same install script, the ones under `optional/` are loaded on request |
| `enterprise/` | The commercially licensed enterprise extension (tamper-evident audit chain, SIEM export, field encryption, graph-aware access control); not in this repository |
| `test/sql/` | pg_regress SQL tests |
| `test/expected/` | Expected pg_regress output |
| `test/isolation/` | Concurrent-safety specs (`pg_isolation_regress`) |
| `test/tap/t/` | Perl TAP tests for server lifecycle |
| `test/differential/` | Differential audit corpus (vs Neo4j) |
| `test/fastpath/` | Fast-path differential: generated Cypher against each switch's fallback |
| `scripts/ci/` | CI checks (build, lint, fuzz, crash safety) |
| `drivers/python/` | Python Bolt driver + its tests |
| `bench/` | Performance benchmarks |
| `tools/` | Build/maintenance scripts |
| `docs/` | User + developer documentation |

## Adding a New Function

Follow this checklist when adding a new SQL-callable function:

1. **C implementation** -- Add the function in the appropriate `src/engine/`,
   `src/query/`, `src/runtime/` or `src/services/` subdirectory
2. **SQL definition** -- Add the `CREATE FUNCTION` statement under
   `sql/extension/` or a default directory of `sql/modules/` (both are
   built into the script `CREATE EXTENSION` runs; `make` rebuilds it). To
   try an edited module in a database that already exists, run
   `PDB_RELOAD_DEFAULT_MODULES=1 scripts/load_runtime_modules.sh <container> <db>`.
   Put the same definition in the upgrade script,
   `sql/extension/versions/plexaridb--<last release>--unreleased.sql`, or
   after a pre-release the one that ends at it
   ([RELEASING.md](RELEASING.md#upgrading-an-installed-extension)); any other
   change to those files goes there too
3. **Regression test** -- Add a test in `test/sql/` and generate the
   expected output by running `bash test/run_regress.sh <test_name>`
   once; copy `test/results/<name>.out` to `test/expected/<name>.out`
4. **Verify** -- Re-run the test to confirm it passes against the saved
   expected output
5. **Documentation** -- Update relevant docs in `docs/` if applicable

## Pull Request Process

1. **Check whether the change needs an issue first**: see
   [What to Send, and How](#what-to-send-and-how)
2. **Fork** the repository and create a feature branch from `main`
3. **Branch naming**: `feat/description`, `fix/description`, `test/description`, or `docs/description`
4. **Make your changes** following the code style guidelines above
5. **Add a CHANGELOG entry** under Unreleased for a change a user would
   notice, with its `**Test:**` line, and a `**Breaking:**` line saying what
   a user must change when code or configuration that worked with the last
   release stops working.  The entries decide the next version
   ([RELEASING.md](RELEASING.md)).
6. **Run the full test suite**: `bash test/run_regress.sh all && bash scripts/ci/isolation.sh`
7. **Commit** using conventional commit messages, signed off with
   `git commit -s` (both described below)
8. **Push** your branch and open a Pull Request against `main`
9. **Fill out the PR template** completely
10. **Address review feedback** promptly

### Commit Message Format

We use [Conventional Commits](https://www.conventionalcommits.org/):

```
<type>(<scope>): <description>

[optional body]

[optional footer(s)]
```

**Types:**

| Type | When to use |
|------|-------------|
| `feat` | A new feature or function |
| `fix` | A bug fix |
| `test` | Adding or updating tests |
| `docs` | Documentation changes |
| `refactor` | Code restructuring without behavior change |
| `perf` | Performance improvements |
| `ci` | CI/CD changes |
| `chore` | Build system, dependency updates |

**Examples:**

```
feat(cypher): add TRAIL path semantics for ISO GQL compliance
fix(leiden): prevent crash on sparse graphs with no edges
test(bolt): add connection timeout regression test
docs(readme): update benchmark numbers for LDBC SF1
```

**Subject, body, trailers.**  The subject's scope names the area of the
code, never a ticket.  The body says what changed and why, for a reader
who has only the diff: the defect or the need, what the change does
about it, and how it was verified (the test that pins it, a measurement
with its conditions).  A tracking reference, such as an issue number,
goes in a trailer at the end, where a copy of the
history can drop it without losing the message:

```
perf(cypher): a sort reads each row's keys once

The comparator extracted both rows' JSONB scalars on every comparison.
Each row's keys are now read once into plain values; lists, maps and
temporal values keep the JSONB comparison, so the order is unchanged.
Pinned in plexaridb_cypher_sort_types.

Refs: #123
```

Measurements belong in the body, not in code comments: a number in a
comment goes stale on the next machine, and the commit records the
conditions it was taken under.

### Sign Your Commits Off

Every commit from an outside contributor needs a sign-off, a line at the
end of its message:

```
Signed-off-by: Your Name <you@example.com>
```

By adding it you certify the [Developer Certificate of Origin
1.1](https://developercertificate.org/): in short, that you wrote the change
or otherwise have the right to submit it under this project's license, and
that the contribution and your sign-off are public and kept indefinitely.
Read the full text; it is short, and it is what you are agreeing to.  If your
employer may own what you write, get its permission first.

`git commit -s` adds the line from your Git name and email.  Use an address
you are content to have public.  To add it to commits you have already made,
on your branch:

```bash
git fetch https://github.com/plexari/plexaridb.git main
git rebase --signoff FETCH_HEAD
git push --force-with-lease origin HEAD
```

This also moves your branch onto the current `main`.  Fetch first: against an
out-of-date `main`, the rebase can sign other people's commits in your
name.

You keep the copyright in your contribution: the sign-off assigns nothing,
and there is no contributor license agreement to sign.

## License boundary

This repository is Apache 2.0.  The enterprise extension is separate,
commercially licensed and not in this repository.  The policy is in
[LICENSE-BOUNDARY.md](LICENSE-BOUNDARY.md); the short version:

- Everything here is Apache 2.0, and a contribution to this repository
  is made under it.
- The core does not depend on the enterprise extension.  It builds and
  runs without it; the dependency runs the other way only.

[`scripts/check-license-boundary.sh`](scripts/check-license-boundary.sh)
searches every pull request into `main` for the usual forms of such a
dependency,
through
[`.github/workflows/license-boundary.yml`](.github/workflows/license-boundary.yml);
LICENSE-BOUNDARY.md lists what it fails on.  It is a search, not a
proof, so review covers the rest.

## Security review for sensitive paths

If your change touches any of these directories or files, please run
`make audit-full` locally and read the relevant [security
playbook](docs/security/playbook.md) section(s) before opening the PR:

| Path | Bug class to watch for |
|---|---|
| `src/query/cypher/cypher_parser.c` | [SEC-04](docs/security/playbook.md#sec-04) parser self-recursion |
| `src/query/cypher/cypher_func.c` | [SEC-01](docs/security/playbook.md#sec-01), [SEC-02](docs/security/playbook.md#sec-02), [SEC-11](docs/security/playbook.md#sec-11) SQL composition |
| `src/query/cypher/cypher_exec*.c` | [SEC-01](docs/security/playbook.md#sec-01), [SEC-11](docs/security/playbook.md#sec-11) SQL composition |
| `bolt/src/auth.rs` / `json.rs` | [SEC-06](docs/security/playbook.md#sec-06) JWT validation |
| `bolt/src/session.rs` | [SEC-09](docs/security/playbook.md#sec-09) duplicate keys in HELLO/LOGON, the login gate |
| `bolt/src/config.rs` / `auth.rs` (startup) | [SEC-08](docs/security/playbook.md#sec-08) a secret that fails to load must stop the server |
| `bolt/src/packstream.rs` / `values.rs` | [SEC-04](docs/security/playbook.md#sec-04) nesting depth caps |
| `bolt/src/sql.rs` | [SEC-01](docs/security/playbook.md#sec-01) every statement a constant, values bound |
| `src/runtime/guc/plexaridb_guc.c` | [SEC-03](docs/security/playbook.md#sec-03) GUC registration |
| `src/engine/csr/graph_store.c` / `projection_store.c` | [SEC-07](docs/security/playbook.md#sec-07) mmap bounds |
| `sql/extension/010_sql_functions.sql` | [SEC-03](docs/security/playbook.md#sec-03), [SEC-13](docs/security/playbook.md#sec-13) RLS / tenant |

### Install the security pre-commit hook (one-time)

```bash
bash scripts/install-hooks.sh
```

This installs a non-blocking pre-commit hook that prints the relevant
playbook sections for your staged changes.  It does NOT prevent the
commit; it just reminds you what to review.

### Run the local audit pipeline

For a change touching any path above:

```bash
make audit-full       # ~10-15 min: audit-deep + fuzz + cypher_smith + tests
```

For a faster pre-commit check:

```bash
make audit-precommit  # diff-aware: prints relevant playbook sections
make audit-deep       # grep-based pattern scan
bash test/run_regress.sh main
```

Full guidance is in [`docs/security/README.md`](docs/security/README.md).

## Reporting Issues

- **Bugs**: Use the [bug report template](.github/ISSUE_TEMPLATE/bug_report.md)
- **Feature requests**: Use the [feature request template](.github/ISSUE_TEMPLATE/feature_request.md)
- **Security vulnerabilities**: See [SECURITY.md](SECURITY.md) -- do NOT open a public issue

## Code of Conduct

This project follows the [Contributor Covenant Code of Conduct](CODE_OF_CONDUCT.md). By participating, you agree to uphold its terms.

## Questions?

Open a [discussion](https://github.com/plexari/plexaridb/discussions) or reach out to the maintainers.
