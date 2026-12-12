# tools/

Developer and CI utilities for the PlexariDB extension. These are **not**
shipped to users and are **not** loaded by the extension — they build the SQL
bundles, fuzz the parsers, audit `.sql` files, and profile the running backend.

Each script carries a full header docstring explaining *why* it exists and how
to run it; this README is just the index. Open the file for the details.

Most scripts assume the dev container -- the one `PDB_CONTAINER` names, as for
every test runner and `./docker-dev.sh check` -- and a running PG with the
`plexaridb` database. See `CLAUDE.md` → "Dev workflow (Docker)" for the
container/build conventions.

---

## Build — assemble `CREATE EXTENSION` bundles from `sql/`

Each extension's bundle is built by its own script so the licence boundary is
enforced at build time (no shared codepath). `--check` verifies that the
committed bundle matches its source.

| Script | Builds | From |
|---|---|---|
| [build_extension_sql.sh](build_extension_sql.sh) | `plexaridb--0.1.0.sql` (Apache community) | `sql/extension/` |

```bash
./tools/build_extension_sql.sh           # build
./tools/build_extension_sql.sh --check   # verify bundle matches source
```

## SQL maintenance — lexer-aware edits and audits on `.sql` files

These use a real SQL lexer (not line-anchored regex), so they don't corrupt
multi-line dollar-quoted strings.

| Script | Purpose |
|---|---|
| [check_sql_duplicates.py](check_sql_duplicates.py) | Find duplicate `CREATE FUNCTION`/`TABLE` defs (overloads resolve by param *type*, not name) |
| [sql_aware_delete.py](sql_aware_delete.py) | Delete `CREATE FUNCTION`/`TABLE`/`INSERT`/`COMMENT` statements safely |
| [add_search_path.py](add_search_path.py) | Add an explicit `SET search_path` to every `CREATE FUNCTION` (CWE-426 hardening) |
| [add_license_headers.py](add_license_headers.py) | Insert the per-file SPDX license header (tier keyed to the Apache/BSL boundary) into every tracked source file. `--check` mode runs in CI lint. |

## Fuzzing & differential testing — find crashes, divergence, DoS

The Cypher engine's sanitizer-driven (ASan/UBSan) harnesses live in `fuzz/`
and run with `make cypher-fuzz`. The Python tools below exercise the executor
at runtime.

| Harness | Targets | Run with |
|---|---|---|
| [cypher_smith.py](cypher_smith.py) | Random Cypher → executor (crash/DoS/leak outliers) | `python tools/cypher_smith.py` |
| [cypher_differential.py](cypher_differential.py) | Same query vs Neo4j; diffs results (RLS/tenant-bypass detection) | `python tools/cypher_differential.py` |

The Bolt server's decoders (PackStream, the JSON of bearer-token claims, the
engine's results) are fed generated and mutated input by its own Rust tests
(`bolt/src/packstream.rs`, `json.rs`, `values.rs`, `auth.rs`), run by
`make bolt-test`.  `make fuzz-all` runs `cypher-fuzz` and `bolt-test`.

## Profiling & safety — catch leaks and undefined behaviour

| Script | Purpose |
|---|---|
| [memory_profile.py](memory_profile.py) | Track backend RSS across a Cypher workload to catch per-query memory-context leaks |
| [sanitizer_smoke.sh](sanitizer_smoke.sh) | Run a basic Cypher workload under libasan+libubsan inside the sanitizer container; fail on any report |

## Static analysis

| File | What |
|---|---|
| [cppcheck/postgres.cfg](cppcheck/postgres.cfg) | PostgreSQL's macros for cppcheck (format strings, `foreach`, message levels, `ereport(ERROR)` not returning); `scripts/ci/lint.sh` loads it |

## Test fixtures

| Script | Purpose |
|---|---|
| [gen_license_for_tests.py](gen_license_for_tests.py) | Regenerate the RS256 JWT fixtures for `plexaridb_license_check.sql`. Each run mints a throwaway keypair; the production signing key is never used. |
