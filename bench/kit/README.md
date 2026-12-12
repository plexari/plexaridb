# Benchmark kit

A pinned, portable engine environment for the enterprise benchmark program:
the same image, config surface, and entrypoints on a laptop, an office VM,
or a cloud instance. The bench harness itself (`bench/*.sh`,
`bench/comparisons/`) is unchanged — this kit only replaces the *dev
container* as the thing it points at.

Two runs are comparable only if their environments are stated. Everything
that affects results is either baked into the image (code, `MARCH=x86-64-v3`)
or passed as `postgres -c` flags visible in `docker inspect` — record the
image digest and the flag values in the results JSON `conditions` field.

## Quick start (sf1 shakedown)

```bash
cd bench/kit
./run.sh build            # ~10 min: full engine build at x86-64-v3
./run.sh up               # engine + Bolt sidecar (add --neo4j for head-to-heads)
./run.sh probe            # fio: is the disk behind PGDATA fast enough?
./run.sh bench sf1 1 plexaridb    # synthetic sf1, one hot run, PG only
```

Real-data scales (downloads from the official LDBC mirror, see
`bench/load_ldbc.sh`):

```bash
wget -c https://datasets.ldbcouncil.org/snb-interactive-v1/social_network-sf30-CsvBasic-LongDateFormatter.tar.zst \
     -O ../../data/ldbc/sf30.tar.zst
./run.sh load-fast sf30 6      # parallel COPY + relaxed-durability profile
./run.sh up                    # back to the durable profile before measuring
./run.sh bench real_sf30 1 plexaridb
```

`load-fast` restarts the engine with `wal_level=minimal` /
`synchronous_commit=off` / sparse checkpoints and runs N concurrent COPY
streams (`LDBC_PARALLEL`, id assignment stays serial in the parent so edge
ids match a serial load exactly). A crash mid-load costs a rerun of
reloadable data, nothing more — but never benchmark in this profile; the
`./run.sh up` afterward is part of the procedure. Plain `load` remains the
original single-stream durable path. Size `jobs` to the disk, not the CPU
count — beyond ~6–8 streams the COPY backends just queue on IO.

## The two SF100 configurations

Hot (headline numbers — dataset cache-resident, 256 GB host):

```bash
PDB_SHARED_BUFFERS=64GB PDB_EFFECTIVE_CACHE=160GB PDB_MAINT_MEM=8GB \
PDB_SHM_SIZE=8gb ./run.sh up --neo4j
```

Memory-constrained (degradation curve — same loaded data, no reload):

```bash
./run.sh constrain 64g && docker restart plexaridb-bench
# ... run the suite, then:
./run.sh unconstrain && docker restart plexaridb-bench
```

`constrain` uses the container cgroup, so the clamp is exact, documented,
and reversible — no VM resize, no reboot. Restart after clamping so the
run starts from a cold cache; label these results as a separate
configuration, never blended with hot numbers.

## What is pinned, what is not

| Layer | Pinned by |
|---|---|
| Engine code | image build from the repo at a known commit — record `git rev-parse HEAD` and the image digest |
| Base image | `postgres:16@sha256:468e1f…` (digest, in `docker/Dockerfile`) |
| CPU target | `MARCH=x86-64-v3` build arg — runs on any AVX2 host; never `native` for an image that leaves the build machine |
| Engine config | `postgres -c` flags in `docker-compose.yml`, all env-overridable |
| Neo4j | `neo4j:${NEO4J_IMAGE:-5.26-community}` (the release measured is recorded in each result file's `metadata.engine`; heap/pagecache via `NEO4J_HEAP` / `NEO4J_PAGECACHE` — size both engines deliberately and record both) |
| Datasets | official LDBC archives, checksummable, loaded by `bench/load_ldbc.sh` |

Not pinned: the harness Python environment (runs from the repo checkout on
the host) and the host kernel/storage — which is what `./run.sh probe`
measures and the results `conditions` field records.

## Storage

The data lives in named Docker volumes (`pgdata`, `neo4jdata`) under
Docker's data-root. On a benchmark host, put data-root on the fast disk
(`/etc/docker/daemon.json`: `{"data-root": "/nvme/docker"}`) before
loading. Probe thresholds (from the infrastructure request doc): mean
latency **< 1 ms** on p1, **> 10k IOPS** on p2, **> 500 MB/s** on p3 —
below that, the disk-resident phases measure the disk, not the engine.

## Arm hosts / two-box topology (DGX Spark, Graviton, Ampere)

The kit runs natively on aarch64: the pinned base image digest is a
multi-arch index, the Makefile gates SIMD per arch (NEON on aarch64),
and `run.sh` defaults the build to `MARCH=armv8-a` on Arm hosts
automatically. Arm numbers are a separate baseline — never mix them
into x86 comparison tables; state the ISA in the results `conditions`.

With two machines, split the engines instead of co-locating:

```bash
# Box A — PlexariDB:
./run.sh build && PDB_SHARED_BUFFERS=48GB PDB_EFFECTIVE_CACHE=96GB ./run.sh up
# Box B — Neo4j only:
NEO4J_HEAP=24G NEO4J_PAGECACHE=48G docker compose -f docker-compose.yml --profile neo4j up -d neo4j
# Harness host (either box): point BOTH scripts across the wire.
#   NEO4J_URI covers the benchmark runner and the accuracy validator.
export NEO4J_URI=bolt://<box-b>:27687 NEO4J_PASSWORD=benchmark
#   ...and, when the harness is NOT on Box A, the engine side too:
export PLEXARIDB_HOST=<box-a> PLEXARIDB_PORT=5434
```

Each engine then owns its box's full memory, nothing competes for
cache between runs, and the topology matches real deployments. Record
both machines' specs and the link in `conditions`.

### Which variables are read, and by what

`NEO4J_URI` is resolved in one place (`runners/base.py`), so the runner
and `validate_ldbc.py` cannot disagree about where Neo4j is. Before
that they read *different* names and the runbook documented a third:
following it exactly connected to `localhost` and failed after the whole
engine-side setup had already run.

| variable | default | used by |
|---|---|---|
| `NEO4J_URI` | — | both; `bolt://host:port`, wins over the pair below |
| `NEO4J_HOST` | `localhost` | both |
| `NEO4J_BOLT_PORT` | docker-detected, else `7687` | both |
| `NEO4J_PORT` | — | **deprecated** alias for `NEO4J_BOLT_PORT`; warns |
| `NEO4J_PASSWORD` | `benchmark` | both |
| `PLEXARIDB_HOST` | `localhost` | validator |
| `PLEXARIDB_PORT` | docker-detected, else `5434` | validator |

On one box every default is correct and none of this matters, which is
exactly why the divergence survived until the two-box topology was used.

## Before publishing numbers: check the engine

A loaded benchmark database can be running an **older extension than the tree
builds**, and `pg_extension.extversion` cannot tell you — this project ships
one version and updates it in place, so it reads `1.0` either way. The SF30
database was found four schema changes behind while reporting `1.0`.

```bash
bash scripts/check-bench-schema-drift.sh            # defaults to plexaridb-bench
bash scripts/check-bench-schema-drift.sh <container> <database>
```

Advisory, never gate-blocking: a stale benchmark database is not a reason to
fail a commit, it is a reason to refuse to *publish* from it.

Closing the drift needs **both** sources: the extension's own SQL, and the
module SQL reloaded over the database (a fresh `CREATE EXTENSION plexaridb`
installs the modules, but an existing benchmark database is refreshed in
place):

```bash
docker exec <c> psql -U postgres -d <db> -f /path/sql/extension/versions/plexaridb--0.1.0.sql
PDB_RELOAD_DEFAULT_MODULES=1 scripts/load_runtime_modules.sh <c> <db>
```

**Never `DROP EXTENSION CASCADE`.** Every core table is an extension member —
350 GB at SF30, `pdb_edges` alone is 252 GB — and CASCADE takes them all.

## The sidecar's statement timeout

`plexaridb-bolt` runs its pooled backends under `statement_timeout`; the
engine default is 30 s, an interactive-endpoint guard. The kit passes
`PDB_BOLT_STATEMENT_TIMEOUT` (seconds, default **1800**, `0` = none) as
`--statement-timeout`, so a Cypher query the engine can finish is not
cancelled by a limit chosen for interactive traffic. The SF100 Bolt pass
of 2026-09-03 lost ic3 and community detection to the 30 s default; a
table with `-1.00ms` in it says the instrument stopped, not how slow the
query was. The default is prewarm-sized: the Bolt pass's setup is
`CALL pdb.prewarm()`, which took over ten minutes at SF100 on a freshly
started engine. Record the value in the results `conditions`, and never
compare a run at one timeout with a run at another.

The sidecar's client-idle reaper (`--client-idle-timeout`, engine default
300 s) counts a connection with a query in flight as idle, so it closed
the harness's connection under a five-minute `pdb.prewarm()` on every
SF100 Bolt run before the statement timeout could matter. The kit passes
`PDB_BOLT_CLIENT_IDLE_TIMEOUT` (default **0**, off). Whether an in-flight
RUN should reset that timer is an open engine question; the kit only turns
the reaper off for benchmark runs.

The sidecar's connection string carries the session GUCs the native
runner sets per session (`plexaridb.leiden_parallel_workers=4`,
`plexaridb.cypher_supernode_degree_cap=0`) as libpq startup `options`:
Bolt refuses `SET`, and an `ALTER DATABASE` reaches only backends created
after it, which the pool's never are. Without this the Bolt table's
community detection measured a serial Leiden against a 4-worker one
(42 s vs 14 s at SF100).

## Sizing both engines

Only one engine is measured at a time, but with `--neo4j` both are *up*.
Either budget host RAM for both (e.g. 64 GB shared_buffers + 32 GB Neo4j
on a 256 GB host works), or `docker stop plexaridb-bench-neo4j` during
PlexariDB measurement runs and vice versa — and say which you did in the
results.

## Enterprise-tier variant (Phase 3)

Built from a tree that carries the enterprise extension (it is not in the
public repository), the image contains both, and the RBAC/RLS + audit
overhead is measured with it preloaded (`PDB_PRELOAD=plexaridb,plexaridb_enterprise`).

## Relationship to the dev workflow

The dev container (`plexaridb-dev`, bind-mounted source, `make install` +
restart loop) is unaffected. Kit containers use distinct names
(`plexaridb-bench*`), a distinct compose project, and the harness's
existing env overrides (`PDB_CONTAINER`, `PLEXARIDB_PORT`) — both can run
on the same machine, though obviously not during measurement.

First init of a fresh `pgdata` volume creates the extension, which is the
whole default install (`pdb_hybrid_search` and the other module functions
are part of it), and the audit log. The optional modules are baked into the
image and load when `PDB_OPTIONAL_MODULES` names them.
