---
title: Development Guide
description: Set up the Docker development environment, understand the build cycle for a preloaded PostgreSQL C extension, and follow the repository layout and code style.
---

PlexariDB is a PostgreSQL C extension (%%code.cSourceFiles%% C source files, %%code.headerFiles%% headers) developed
inside a Docker container. This page covers the dev environment, the build/reload
cycle, the repository layout, and code style. For running and writing tests, see
[Testing](/contributing/testing/). For installing a released build, see
[Installation](/getting-started/installation/).

## Prerequisites

- **Docker** with Compose — the recommended (and tested) dev setup
- For native builds only: PostgreSQL development headers (PG %%tests.pgRange%%), `make`,
  GCC or Clang, `clang-format`

## Starting the dev environment

```bash
git clone https://github.com/plexari/plexaridb.git
cd plexaridb
./docker-dev.sh start
```

This brings up a container named `plexaridb-dev` running PostgreSQL with the
extension preloaded, plus the standalone Bolt server:

| Service | Container port | Host port |
|---------|----------------|-----------|
| PostgreSQL | 5432 | 5434 |
| Bolt | 7687 | 7687 |

Connect with `./docker-dev.sh connect`, or directly:

```bash
docker exec -it plexaridb-dev psql -U postgres -d plexaridb
# or from the host:
psql -h localhost -p 5434 -U postgres -d plexaridb
```

## How source and build trees relate

`docker-compose.yml` bind-mounts the host repository at **`/plexaridb`** inside
the container (`.:/plexaridb`). Edits you make on the host are immediately
visible in the container — there is no copy step. <!-- pdb-claims-ok: Docker bind mount, unrelated to Mapped Graph --> The Docker image deletes its
own baked-in source tree at build time precisely so that nothing can
accidentally build against a stale copy; `/plexaridb` inside a running dev
container is always your live working tree.

All builds happen inside the container, where the PostgreSQL headers and
toolchain live:

```bash
docker exec plexaridb-dev bash -c "cd /plexaridb && make && make install"
```

## The build/reload cycle (read this before your first edit)

`plexaridb` is in `shared_preload_libraries`. The
shared library is loaded **once, at postmaster startup** — a running server
never picks up a new `.so`. That dictates a strict ordering:

1. `make` — compile
2. `make install` — copy the new `.so` into the PostgreSQL lib directory
3. **Then** restart PostgreSQL (or the container)

If you restart before `make install`, the server reloads the *old* library and
your change silently isn't there. Always install first, restart second.

`docker-dev.sh` wraps the cycle for you:

| Command | What it does |
|---------|--------------|
| `./docker-dev.sh build` | `make && make install` inside the container, then `pg_ctl restart` and extension reload |
| `./docker-dev.sh build-restart` | Build + install, then restart the whole container |
| `./docker-dev.sh watch` | Auto-rebuild whenever a file under `src/` changes |
| `./docker-dev.sh logs` / `logs-postgres` | Container / PostgreSQL logs (first stop for crash diagnosis) |
| `./docker-dev.sh shell` | Shell inside the container |

After a rebuild, verify with the fast smoke suite (the main schedule, ~7s):

```bash
make test-main
```

## Repository layout

```
plexaridb/
├── src/                  C source for the core extension
│   ├── engine/           graph engine: algorithms/ (one .c file per algorithm, 10
│   │                     families), csr/, storage/, transforms/, generators/,
│   │                     sampling/, wal/
│   ├── query/            Cypher lexer, parser, planner, executor
│   ├── services/         co-engine subsystems (consistency, memory)
│   ├── runtime/          _PG_init, GUC registration
│   └── include/          public C headers (plexaridb.h, plexaridb_abi.h, …)
├── bolt/                 the Bolt server plexaridb-bolt (Rust): wire protocol,
│                         PackStream, sessions, API-key and JWT auth, the pool,
│                         TLS, and the /health and /metrics port
├── sql/
│   ├── extension/        SQL bundled into CREATE EXTENSION plexaridb,
│   │                     loaded in numeric order (001_schema.sql first)
│   └── modules/          SQL modules: the default ones join the install
│                         script, optional/ is loaded on request
├── test/                 pg_regress, isolation, TAP, health/metrics tests
├── drivers/              python (the Bolt driver tests), mcp
├── bench/                LDBC harness + comparison results
├── scripts/ci/           CI checks (build, lint, fuzz, crash safety)
├── tck/                  openCypher TCK harness
├── docs/                 documentation
└── Makefile              build, install and test targets
```

The concatenated SQL ships as `plexaridb--0.4.1.sql`, registering %%code.publicFunctions%% public
`pdb_*` functions. See [Architecture](/concepts/architecture/) for how the
pieces fit together at runtime.

### License boundary

This repository is Apache 2.0. The enterprise extension
is built from a separate tree under its own license, and Apache code never
depends on it: `scripts/check-license-boundary.sh` searches, among other things, the C
source for an include of an enterprise header and the SQL for the enterprise
extension's function-name prefixes. It is a search, not a proof; a dependency written
another way is for review (`LICENSE-BOUNDARY.md` in the repository root says
exactly what it fails on).

## Adding a new SQL-callable function

1. **C implementation** — add the function under the appropriate `src/engine/`,
   `src/query/`, or `src/protocol/` subdirectory.
2. **SQL definition** — add the `CREATE FUNCTION` statement under
   `sql/extension/` or a default directory of `sql/modules/` (both are
   built into the script `CREATE EXTENSION` runs). Prefix it `pdb_`, and annotate `STRICT` and
   `VOLATILE`/`STABLE`/`IMMUTABLE` as appropriate. Put the same definition in
   the upgrade script, `sql/extension/versions/plexaridb--<last release>--unreleased.sql`
   (after a pre-release, the one that ends at it), as with any change to those files
   (`RELEASING.md`).
3. **Regression test** — add SQL to a file in `test/sql/` and generate the
   expected output. Commit the test and its expected output together — see
   [Testing](/contributing/testing/) for the exact workflow.
4. **Docs** — update the relevant page under `docs/` if the function is
   user-facing.

## Code style

### C

- Follow the `.clang-format` config in the repo root; `make format` runs
  clang-format over all of `src/`.
- `snake_case` for all identifiers; prefix internal functions with the module
  name (`cypher_parse_`, `gs_store_`).
- PostgreSQL memory conventions: `palloc`/`pfree` and memory contexts, never
  bare `malloc`/`free`. Use `elog()`/`ereport()` for logging, not `printf`.
- Validate all inputs arriving from SQL (NULL checks, range checks).
- Keep lines under 100 characters where practical.

### Comments

The full bar is `docs/COMMENT_STYLE.md` in the repo; the short version:

- Explain **what the code does and why**, in present tense, third person.
  Good comments cover non-obvious invariants, hidden assumptions ("caller
  holds the lock"), external constraints (wire formats, upstream API quirks),
  and public API contracts.
- No development history: no session narrative ("today's commit moves…"), no
  bug archaeology ("previously this was broken…"), no failed-attempt
  postmortems, no benchmark numbers from a specific run.
- Every `TODO` must link a tracked issue (`TODO(#123)`) or state the concrete
  precondition that makes it actionable. `HACK` and `XXX` markers are not
  allowed in `src/`.
- Write for a reader who knows PostgreSQL and Cypher but not this project:
  whole sentences, abbreviations spelled out, and the project's own words only
  as the [glossary](/contributing/glossary/) defines them.
- Don't restate obvious code. When in doubt, delete the comment.

A pre-commit hook flags comment smells in staged `src/` files — install it
once with `bash scripts/install-hooks.sh`.

## Commit messages and pull request titles

Both name the area of the code, then say what changes, starting in lowercase:
`cypher: …`, `leiden: …`, `bolt: …`, `docs: …`.
Branch names follow `feat/description`, `fix/description`, `test/description`,
`docs/description`.

## Before opening a PR

Run the local pre-PR gate — build, full regression suite, all isolation specs,
TAP, and an advisory security audit:

```bash
./docker-dev.sh check     # or: make check-local
```

Details on every tier of the test pyramid, including the targeted suites for
parser, protocol, and portability changes, are in
[Testing](/contributing/testing/).
