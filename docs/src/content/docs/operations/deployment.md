---
title: Deployment
description: Running PlexariDB in production — shared_preload_libraries, Docker, Kubernetes, Helm, high availability, managed PostgreSQL, the Bolt server, and a checklist.
sidebar:
  order: 1
---

PlexariDB is a PostgreSQL extension, not a server. Deploying it means deploying
PostgreSQL with three things in place:

1. The extension library (`plexaridb.so`) installed into the PostgreSQL
   library directory of **every** node that will run it.
2. `plexaridb` in `shared_preload_libraries`. Without it, every node and
   relationship write is refused.
3. `CREATE EXTENSION plexaridb;` in each database that uses it (see
   [Installation](/getting-started/installation/)).

Optionally, a fourth piece: the standalone Bolt server (`plexaridb-bolt`),
which is a separate process that connects to PostgreSQL like any other client.
It is not required for SQL access — `pdb_cypher(...)` works from any PostgreSQL
connection. See [Bolt protocol](/protocols/bolt/) and
[Health and metrics](/protocols/http-api/).

For a local first install, start with
[Installation](/getting-started/installation/).

## shared_preload_libraries

```
shared_preload_libraries = 'plexaridb'
```

`CREATE EXTENSION plexaridb` succeeds without it, but the graph
store's shared memory and its WAL records are registered only while the
server starts, so every node and relationship write is refused with an error
that names the setting (`test/tap/t/002_crash_recovery.pl`). The preload also
starts the background workers:

| Worker | What it does |
|---|---|
| CSR janitor | rebuilds a database's graph store after writes ([The graph store](/operations/graph-store/)) |
| Store flusher | makes the store's journal durable behind each commit ([Backups](/operations/backups/#the-graph-stores-journal-and-recovery)) |
| WAL-apply | feeds registered tables to Mapped Graph from logical decoding, when `plexaridb.wal_apply_enabled` is on ([WAL-apply](/operations/wal-apply/)) |

Because the library is preloaded:

- **Install the `.so` before you restart.** PostgreSQL loads preloaded
  libraries at startup. If you restart with a stale or missing
  `plexaridb.so` on disk, the server fails to start (or starts with the old
  binary). Order is always: install new binary, then restart.
- **Every binary upgrade requires a restart**, because the preloaded library
  cannot be swapped in a running postmaster. Plan extension upgrades like
  minor-version PostgreSQL upgrades: install `.so`, restart, then
  `ALTER EXTENSION plexaridb UPDATE;`.
- **A major-version PostgreSQL upgrade** with `pg_upgrade` needs the graph
  store's directory copied as well: see [Major-version upgrades](/operations/upgrades/).

### The lock table and bulk writes

A node or relationship row lock is a lock on one of 256 stripes of its id,
and a `MERGE` locks one of 256 stripes of its pattern. Each stripe a
transaction locks takes one entry in PostgreSQL's shared lock table until
the transaction ends. So a transaction that writes many nodes and
relationships, through SQL or Cypher, holds up to 256 node stripes and 256
relationship stripes and, for a `MERGE`, 256 pattern stripes: at most 768
entries, whatever the number of rows. Writers that never wait
on each other keep their entries side by side: bulk writes in different
databases, or bulk inserts in one.

The lock table holds about `max_locks_per_transaction` × (`max_connections` +
`max_prepared_transactions`) entries. Past that, the next lock any session
asks for fails with `out of shared memory`. At PostgreSQL's defaults
(64 × 100) eight bulk writers fit side by side
(`test/tap/t/056_bulk_write_lock_table.pl`). When the table is smaller than
eight bulk writers need, the server logs a warning at start that names
`max_locks_per_transaction` and the value to raise it to. For more
concurrent bulk writers than eight, raise `max_locks_per_transaction` in
proportion, and restart.

Two unrelated rows share a stripe once in 256. Their writers then wait for
each other although they touch different rows.

## Docker

`docker/Dockerfile` is multi-stage and produces:

- `development` (the default target) — full build with dev tooling; starts
  PostgreSQL, creates the extension, and launches the Bolt server in the same
  container. This is the image `docker-compose.yml` uses.
- `runtime` — `postgres:16` with the built extension, pgvector,
  `plexaridb-bolt` and the optional modules with their loader. This is the image the
  Kubernetes manifests and the Helm chart run as `plexaridb:latest`:

  ```bash
  docker build -f docker/Dockerfile --target runtime -t plexaridb:latest .
  ```

  Each release publishes this image as `ghcr.io/plexari/plexaridb`, for amd64
  (with AVX2) and arm64, tagged with the version and `latest`.

- `alpine-runtime` — the same on `postgres:16-alpine`.

On a fresh volume the runtime images create the extension and the audit log
in the database they create (`POSTGRES_DB`, by default the name in `POSTGRES_USER`, or `postgres`), and load
the optional modules `PDB_OPTIONAL_MODULES` names. Their `postgresql.conf` preloads
`plexaridb`. `scripts/ci/runtime-image-check.sh` builds both and checks a
fresh volume: the preload, a node written and read back, `pdb_hybrid_search`,
and an optional module.

The images expose **5432** (PostgreSQL), **7687** (Bolt), and **8080**
(the metrics port: `/health` and `/metrics`), and ship a `pg_isready`-based `HEALTHCHECK`.

They start PostgreSQL through the standard `postgres` entrypoint, with its
variables and arguments:

```bash
docker run -d --name plexaridb --shm-size 1g \
  -e POSTGRES_PASSWORD="$(openssl rand -base64 32)" \
  -p 127.0.0.1:5432:5432 \
  -v plexaridb_data:/var/lib/postgresql/data \
  plexaridb:latest
```

The Bolt server does not start by itself. Run one that checks credentials in a
container of its own ([The Bolt server as a process](#the-bolt-server-as-a-process)), as the
Kubernetes manifests do. `-e PLEXARIDB_BOLT=open` starts one in the same
container that accepts any credentials and runs every client as the superuser:
use it only to try PlexariDB out, with its port published on `127.0.0.1`. If
that Bolt server dies, the container stops.

The preload is written when the volume is first initialised. A data directory
created elsewhere needs it set (`ALTER SYSTEM SET shared_preload_libraries =
'plexaridb';`, then a restart).

### Change capture is opt-in

The change log that `pdb_cdc_poll()` and `pdb_cdc_feed_read()` read copies every graph
write's rows, so a default install leaves it out. Turn it on
when the database is first initialised with the optional `cdc` module:

| Install | Setting |
|---|---|
| `docker compose up` | `PDB_OPTIONAL_MODULES=cdc docker compose up` |
| `docker run` of a runtime image | `-e PDB_OPTIONAL_MODULES=cdc` on the first start |
| Helm | `--set postgresql.optionalModules=cdc` |
| Raw k8s manifests | `PDB_OPTIONAL_MODULES: "cdc"` in `deploy/k8s/configmap.yaml` |
| An existing database | `PDB_OPTIONAL_MODULES=cdc scripts/load_runtime_modules.sh <container> <database>` |

The compose file and the manifests load optional modules once, on a fresh volume; for a database that
already exists, run the loader. See [Change capture](/protocols/http-api/#change-capture).

## Kubernetes (raw manifests)

`deploy/k8s/` contains plain manifests: `namespace.yaml`, `configmap.yaml`,
`secret.yaml`, `service.yaml`, `pvc.yaml`, and `statefulset.yaml`.

The StatefulSet runs **two containers in one pod**:

- `postgresql` — the `plexaridb:latest` image, data on a
  `volumeClaimTemplates` PVC (10Gi default), `pg_isready` liveness/readiness
  probes.
- `bolt` — the same image, but running `/usr/local/bin/plexaridb-bolt` as a
  sidecar with a read-only root filesystem. It connects to PostgreSQL over
  `host=localhost` (same pod) and serves Bolt on 7687 and the metrics port (`/health`, `/metrics`) on
  8080, with liveness/readiness probes against `GET /health`. The server binds
  the metrics port to loopback unless told otherwise, so the manifest passes
  `--metrics-bind-address 0.0.0.0` for the kubelet and scrapers. The port
  checks no credential: keep it behind a NetworkPolicy, or require a scraper
  certificate with `--metrics-tls-ca`.

Security posture as shipped: the pod runs non-root (uid/gid 999, the
`postgres` user of the official image), `RuntimeDefault` seccomp, all
capabilities dropped, no privilege escalation.

One thing you must do before applying:

1. **Replace the secret.** `secret.yaml` ships with
   `POSTGRES_PASSWORD: "CHANGE_ME_BEFORE_DEPLOY"` and says so loudly in its
   comments. Create the secret out-of-band (`kubectl create secret generic
   plexaridb-secret --from-literal=POSTGRES_PASSWORD=...`) or use Sealed
   Secrets / External Secrets / Vault. The Bolt sidecar deliberately reads
   credentials from `PLEXARIDB_USER` / `PLEXARIDB_PASSWORD` env vars (sourced
   from the secret) rather than command-line args, so the password never
   appears in `/proc/PID/cmdline`.

`shared_preload_libraries` is already set: the `postgresql` container passes
`-c shared_preload_libraries=plexaridb` as args, which the
image entrypoint forwards to the postgres server. Edit that list in
`statefulset.yaml` to add tuning settings (`-c shared_buffers=2GB`, etc.).
Without the preload every graph write is refused (see
[above](#shared_preload_libraries)).

The `Service` exposes 5432/7687/8080 as `ClusterIP`. Put your own
LoadBalancer in front of Bolt as needed; Bolt is a raw TCP protocol, so an
HTTP Ingress will not carry it — use a TCP service or LoadBalancer. Keep the
metrics port off any Ingress.

## Helm

`deploy/helm/plexaridb/` is a chart (version 0.1.0) that templates the same
StatefulSet-plus-sidecar shape:

```bash
helm install plexaridb deploy/helm/plexaridb \
  --set postgresql.password="$(openssl rand -base64 32)" \
  --set persistence.size=100Gi
```

Useful values:

| Value | Default | Notes |
|---|---|---|
| `postgresql.database` / `postgresql.user` | `plexaridb` / `postgres` | |
| `postgresql.password` | `""` | **Required** — the chart will deploy a broken secret if you forget it |
| `postgresql.sharedPreloadLibraries` | `plexaridb` | Rendered as `-c shared_preload_libraries=...`; set `""` to disable (not recommended) |
| `postgresql.extraConfig` | `[]` | List of `key=value` strings, each rendered as a `-c` arg, e.g. `{shared_buffers=2GB}` |
| `bolt.enabled` | `true` | Set `false` to skip the sidecar entirely (SQL-only access) |
| `bolt.port` / `bolt.maxConnections` / `bolt.logLevel` | `7687` / `100` / `info` | |
| `persistence.enabled` / `persistence.size` / `persistence.storageClass` | `true` / `10Gi` / unset | |
| `metrics.enabled` / `metrics.port` / `metrics.bindAddress` | `true` / `8080` / `0.0.0.0` | The metrics port (`/health` for the probes, `/metrics`) on the sidecar, rendered as `--metrics-port` and `--metrics-bind-address` |
| `replicaCount` | `1` | See the HA note below before raising this |

The chart sets `shared_preload_libraries` for you: `postgresql.sharedPreloadLibraries`
(default `plexaridb`) and any `postgresql.extraConfig` entries
are rendered as `-c key=value` args on the postgres server, which the official
image's entrypoint forwards at startup. To add tuning settings:

```bash
helm install plexaridb deploy/helm/plexaridb \
  --set postgresql.password="$(openssl rand -base64 32)" \
  --set 'postgresql.extraConfig={shared_buffers=2GB,work_mem=64MB}'
```

The chart has no replication: `replicaCount > 1` gives N **independent**
PostgreSQL instances, not a replicated cluster. For high availability, run
PlexariDB under a PostgreSQL operator (next section).

## High availability

PlexariDB ships no clustering of its own. Every graph write goes through
PostgreSQL's WAL, the graph store's through a WAL resource manager of its own,
so standard PostgreSQL replication carries it and a standby replays it
([Backups & replication](/operations/backups/#the-graph-stores-journal-and-recovery)). The
benchmark loader's store build is an exception:
[Known Issues](/reference/known-issues/#a-graph-loaded-by-the-benchmark-loader-is-not-on-a-standby-or-in-an-older-backup). Use what you would use for any
PostgreSQL fleet:

- **CloudNativePG** or **Crunchy PGO** on Kubernetes — build the extension
  into your PostgreSQL image, list `plexaridb` under
  `postgresql.shared_preload_libraries` in the `Cluster` spec, and create the
  extension in `bootstrap.initdb`. No operator is tested with PlexariDB, and
  a failover an operator carries out is untested.
- **Patroni** or **pg_auto_failover** for VM/bare-metal failover, with a
  `plexaridb-bolt` on each node pointed at whichever node is primary.

Rules that apply to any PostgreSQL extension also apply here:

- Install the **same extension version on every node** (primary and
  replicas). A replica without `plexaridb.so` cannot replay or be promoted
  cleanly.
- [Projection](/concepts/projections/) files are per-node derived state, not
  replicated: build the ones a promoted node needs as part of failover. See
  [Backups & replication](/operations/backups/#projection-files).

For horizontal write scaling beyond one node, the project's position is to use
Citus or a different stack rather than a PlexariDB-proprietary sharding layer;
cross-shard queries would break the single-snapshot execution model that is
the point of the system.

## Managed PostgreSQL (RDS, Aurora, Cloud SQL, Azure)

**A managed service can run PlexariDB only if the provider makes the
extension available on the instance.** PlexariDB is a C extension;
its `.so` must be installed on the database host, and the major managed
services (RDS, Aurora, Cloud SQL, Azure Database) only allow extensions from
their own curated lists. PlexariDB is not on those lists today, so you cannot
`CREATE EXTENSION plexaridb` on them. Trusted Language Extensions do not help
— this is native C code with shared-memory hooks and background workers.

Managed PostgreSQL can still be a **source**: replicate its tables into a
self-hosted PlexariDB with PostgreSQL's logical replication, and register
them there with [Mapped Graph](/concepts/mapped-graph/).

A provider that offers the extension must also let you preload it, since
without the preload every graph write is refused. The graph store also needs
a data directory on a local filesystem it can map: a service that splits
storage from compute (Aurora, Neon) cannot hold it. Plan on self-hosted
PostgreSQL: on VMs, or under a Kubernetes operator once you have tested
it there yourself.

## The Bolt server as a process

`plexaridb-bolt` is a standalone binary, installed at
`/usr/local/bin/plexaridb-bolt` in the images. Treat it like any stateless
client-tier service:

- It holds no state of its own (`readOnlyRootFilesystem: true` in the
  manifests is accurate — it writes nothing to disk).
- It connects via a normal connection string (`--pg-connstr`), so it can run
  as a pod sidecar (the shipped pattern, `host=localhost`), as a separate
  deployment pointing at the database service, or as a plain systemd service
  next to PostgreSQL (`host=/var/run/postgresql` over the Unix socket, as the
  dev image does).
- Credentials come from `PLEXARIDB_USER` / `PLEXARIDB_PASSWORD` environment
  variables — keep them out of the argument list.
- Flags: `--port` (Bolt, 7687), `--metrics-port` (`/health` and `/metrics`,
  8080 in the shipped manifests), `--metrics-bind-address`,
  `--max-connections`, `--log-level`. `GET /health` on the metrics port is
  the probe endpoint.
- Restarting or scaling it does not affect the database; existing SQL clients
  are untouched.
- Its pool login needs two grants when authentication is configured (next
  section).

### Grants for the pool login

The server registers each session in the extension's session registry
as its pool login, before it switches to the client's role. It forgets the
session after returning from that role. The registry's functions are
withheld from PUBLIC. With authentication configured, the pool login can be
neither a superuser nor an owner of the extension, so it always needs these
grants there:

<!-- example: not-runnable names the reader's pool login -->
```sql
GRANT USAGE ON SCHEMA plexaridb TO <pool login>;
GRANT EXECUTE ON FUNCTION plexaridb._pdb_session_connect(text, text, text),
                          plexaridb._pdb_session_forget(text) TO <pool login>;
```

The server checks them at startup and logs a warning that names these
statements when one is missing. Without them:

- every registration and forget fails with a warning;
- `pdb.session_id` is never set;
- per-session disconnect hooks do not run;
- `pdb_cleanup_temp_graphs` takes live sessions' temporary graphs for
  orphans.

## Production checklist

- [ ] `shared_preload_libraries = 'plexaridb'` set, server restarted, and
      `SHOW shared_preload_libraries;` confirms it
- [ ] `SELECT pdb_version();` returns the expected version on every node
- [ ] No lock-table warning in the server log at start: `max_locks_per_transaction`
      covers your concurrent bulk writers
      ([The lock table and bulk writes](#the-lock-table-and-bulk-writes))
- [ ] The extension's install script is the one built with its modules:
      `SELECT to_regproc('plexaridb.pdb_hybrid_search');` returns the name,
      not NULL
- [ ] The data volume has room for the graph store (`$PGDATA/pdb_csr`) and
      any projections (`$PGDATA/plexaridb_projections`); if
      `plexaridb.store_directory` or `plexaridb.projection_dir` moves them
      elsewhere, your backups include that directory (see
      [Backups](/operations/backups/))
- [ ] Secrets generated, not the shipped placeholders
- [ ] Federated sources (`pdb_federated_connect`) keep their credentials as
      user mappings: plain text in `pg_user_mapping` and in a dump, readable
      by the mapped role and superusers, and only sent over https or to this
      machine ([Federated sources and their credentials in a dump](/operations/backups/#federated-sources-and-their-credentials-in-a-dump))
- [ ] Backups configured and restore-tested
      ([Backups & PITR](/operations/backups/))
- [ ] `idle_in_transaction_session_timeout` set, and an alert on
      `pinned_versions` in `pdb_graph_store_info()` staying above 0. Why:
      - A transaction that read the graph and may run a parallel plan keeps
        its store version, and the CSR journal from that version's
        position, until it ends.
      - At most `plexaridb.csr_pin_journal_max_mb` (1024 MB by default,
        superuser-only) is kept for such transactions past
        `plexaridb.csr_journal_keep_mb`. Past that, the oldest claim is
        dropped, and the server log names the transaction's pid.
      - That transaction's parallel reads after a later build then refuse
        (40001), and its own reads refuse (72000) once the journal they need
        is pruned.
