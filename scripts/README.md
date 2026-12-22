# scripts/

Developer and CI tooling for PlexariDB. Two groups: top-level **setup/utility**
scripts run by humans or contributors, and **`ci/`** check scripts run by the CI
pipeline (and reproducible locally).

## Setup & utility scripts

| Script | Purpose |
|--------|---------|
| [`setup_db.sh`](setup_db.sh) | Set up a PlexariDB database in the dev container: the extension, its optional companions, the search path and the audit log. Usage: `./scripts/setup_db.sh [database_name]`. |
| [`load_runtime_modules.sh`](load_runtime_modules.sh) | Load SQL modules that `CREATE EXTENSION plexaridb` does not: the optional modules (`PDB_OPTIONAL_MODULES=cdc scripts/load_runtime_modules.sh <container> <db>`), or a reload of edited default modules into a development database (`PDB_RELOAD_DEFAULT_MODULES=1 scripts/load_runtime_modules.sh <container> <db>`). With neither variable set it loads nothing. |
| [`install-hooks.sh`](install-hooks.sh) | One-time git hook installer for contributors. |
| [`check-license-boundary.sh`](check-license-boundary.sh) | Search for the usual ways the core could come to depend on the enterprise extension; LICENSE-BOUNDARY.md lists the forms it fails on and the ones it only warns about. The gate runs it, and so does CI on every push to `main` and pull request into it. |

## CI checks (`ci/`)

[`ci/run.sh`](ci/run.sh) is the entry point — it runs the core gate in order:
**build → lint → typecheck → test → tap → smoke**. The remaining scripts are
standalone (run individually or by specific CI jobs).

[`ci/lib.sh`](ci/lib.sh) is a shared helper (Docker-aware command execution),
sourced by the others — not run directly.

### Core gate (run by `run.sh`)

| Script | Purpose |
|--------|---------|
| [`ci/build.sh`](ci/build.sh) | Cold build from a clean tree — catches regressions that only surface on a fresh build. |
| [`ci/lint.sh`](ci/lint.sh) | C code quality checks (header guards, style). |
| [`ci/typecheck.sh`](ci/typecheck.sh) | Static analysis: compile key files with `-Werror` to catch new warnings. |
| [`ci/test.sh`](ci/test.sh) | pg_regress tests via the standard runner (main schedule: core + cypher). |
| [`ci/tap.sh`](ci/tap.sh) | PostgreSQL TAP suite (lifecycle, crash recovery, restart, backup/restore, multi-db, single-snapshot, mapped graph). |
| [`ci/smoke.sh`](ci/smoke.sh) | Quick sanity check that the project compiles and source files exist. |

### Standalone checks

| Script | Purpose |
|--------|---------|
| [`ci/build-matrix.sh`](ci/build-matrix.sh) | Build matrix over PG 15, 16, 17, 18 and a PG 16 assertion build: cold build, the main pg_regress schedule and the pgvector tests per entry; isolation and TAP as well on the assertion build. Same instrument the CI matrix runs. |
| [`ci/sign-offs.sh`](ci/sign-offs.sh) | Does every commit in a range carry its author's sign-off? The sign-off workflow runs it on pull requests from forks; `check-sign-offs.sh` tests it in the gate. Usage: `bash scripts/ci/sign-offs.sh <base> <head>`. |
| [`ci/isolation.sh`](ci/isolation.sh) | PostgreSQL isolation (concurrency) tests — discovers all spec files. |
| [`ci/sanitizer.sh`](ci/sanitizer.sh) | ASan + UBSan sanitizer build and test. |
| [`ci/memleak_check.sh`](ci/memleak_check.sh) | Memory leak detection (two strategies). |
| [`ci/crash_safety.sh`](ci/crash_safety.sh) | Crash safety test suite. |
| [`ci/crash_safety_full.sh`](ci/crash_safety_full.sh) | Full crash safety — all `pdb_*` functions + Cypher patterns. |
| [`ci/fuzz_cypher.sh`](ci/fuzz_cypher.sh) | Cypher fuzz testing engine. |
| [`ci/differential.sh`](ci/differential.sh) | Neo4j-parity check: run the same statements against PlexariDB (Bolt) and real Neo4j+APOC and diff. |
| [`ci/benchmark.sh`](ci/benchmark.sh) | Run performance benchmark and check thresholds. |
| [`ci/audit.sh`](ci/audit.sh) | Project-internal security audit (pure grep/awk, no external tools). |
| [`ci/pre-commit-audit.sh`](ci/pre-commit-audit.sh) | Print relevant security-playbook checks for staged changes. |
| [`ci/docs.sh`](ci/docs.sh) | Regenerate the API reference from extension SQL and build the Astro Starlight docs site. |

### Fixtures (not executable)

| File | Used by |
|------|---------|
| [`ci/memleak_test.sql`](ci/memleak_test.sql) | `memleak_check.sh` |
| [`ci/valgrind.supp`](ci/valgrind.supp) | Valgrind suppression file for leak checks |
