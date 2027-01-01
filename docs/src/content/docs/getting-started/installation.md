---
title: Installation
description: Install PlexariDB with Docker, from pre-built packages, or from source against your PostgreSQL.
---

<!-- examples: bare -->

PlexariDB is a PostgreSQL extension. There is no separate server to operate: the graph engine loads into the Postgres process you already run, and the optional Bolt server is a single binary that connects to it. PostgreSQL %%tests.pgRange%% are supported (the versions `scripts/ci/build-matrix.sh` builds and tests).

## Docker (recommended for evaluation)

The published image has PostgreSQL 16 with the extension preloaded, pgvector, and the Bolt server, for amd64 (with AVX2) and arm64:

```bash
docker run -d --name plexaridb --shm-size 1g \
  -e POSTGRES_PASSWORD=postgres -e POSTGRES_DB=plexaridb -e PLEXARIDB_BOLT=open \
  -p 127.0.0.1:5434:5432 -p 127.0.0.1:7687:7687 \
  ghcr.io/plexari/plexaridb
docker exec -it plexaridb psql -h 127.0.0.1 -U postgres plexaridb
```

The first start creates the `plexaridb` database, ready to use. `PLEXARIDB_BOLT=open` starts a Bolt server that accepts any credentials and runs every client as the superuser, so keep its port on `127.0.0.1`. Other containers on Docker's default network can reach it whatever port is published. Without the variable only PostgreSQL starts. `latest` is the newest release, and each release from 0.3.0 on has a tag of its own. To run the image with real data, see [Deployment](/operations/deployment/#docker).

### From the repository

The repository ships a Docker environment built from source, with the same PostgreSQL and the Bolt server already listening.

You need Git and Docker with Compose. `psql` on the host is optional: the helper script below runs it inside the container. The default memory settings fit a machine with about 8 GB of RAM; [Settings](#settings) has the variables that change them.

```bash
git clone https://github.com/plexari/plexaridb.git
cd plexaridb
docker compose up -d --build
```

This builds the image (a few minutes the first time), starts the container, and creates the `plexaridb` database, ready to use: the `plexaridb` and `vector` extensions and the `search_path` (`scripts/init_database.sh`). Two ports are published, on this machine only (`127.0.0.1`), because the superuser's password is `postgres` and the Bolt server accepts any credentials. With Docker Engine older than 28.0.0, other machines on the same local network [can still reach them](https://docs.docker.com/engine/network/port-publishing/), so run it only on a network you trust:

| Service | Container port | Host port |
|---|---|---|
| PostgreSQL | 5432 | **5434** |
| Bolt protocol | 7687 | 7687 |

Connect with `psql` from the host:

```bash
PGPASSWORD=postgres psql -h localhost -p 5434 -U postgres -d plexaridb
```

or through the helper script, which runs `psql` inside the container:

```bash
./docker-dev.sh connect        # psql into the database
./docker-dev.sh logs           # container logs
./docker-dev.sh stop           # stop the environment
```

Neo4j drivers connect to `bolt://localhost:7687` with no code changes. The container's Bolt server runs without authentication, so any credentials work. See [Migrating from Neo4j](/getting-started/neo4j-migration/).

### Settings

`docker-compose.yml` reads these variables from the environment or from a `.env` file beside it. The memory defaults fit a machine with about 8 GB of RAM; raise them on a bigger one.

| Variable | Default | What it sets |
|---|---|---|
| `PDB_PORT` | `5434` | Host port for PostgreSQL |
| `PDB_BOLT_PORT` | `7687` | Host port for Bolt |
| `PDB_BIND_ADDRESS` | `127.0.0.1` | Host address both ports are published on; another one lets others in with the credentials above |
| `PDB_SHARED_BUFFERS` | `1GB` | `shared_buffers` |
| `PDB_WORK_MEM` | `64MB` | `work_mem` |
| `PDB_MAINTENANCE_WORK_MEM` | `1GB` | `maintenance_work_mem` |
| `PDB_EFFECTIVE_CACHE_SIZE` | `4GB` | `effective_cache_size` |
| `PDB_OPTIONAL_MODULES` | empty | SQL modules to load at start, such as `cdc` (see [Deployment](/operations/deployment/)) |
| `PDB_JANITOR` | `on` | Whether the janitor rebuilds the graph store after writes; leave it on |
| `PDB_DELTA_CAPACITY` | `1000000` | Writes the graph store holds between rebuilds (see below) |
| `PDB_DELTA_MAX_DBS` | `16` | Databases that can hold a graph store's pending writes at once |
| `PDB_MAX_CONNECTIONS` | `100` | `max_connections` |
| `PDB_CONTAINER` | `plexaridb-dev` | Container name, for running a second stack beside the first |

`PDB_DELTA_CAPACITY`: past it, graph reads slow down until the janitor rebuilds. It is
reserved in shared memory for each of `PDB_DELTA_MAX_DBS` databases, about 770 MB in all
at the defaults, so lower it on a small machine.

For example, on a machine with 64 GB of RAM:

```bash
# .env, next to docker-compose.yml
PDB_SHARED_BUFFERS=16GB
PDB_WORK_MEM=256MB
PDB_MAINTENANCE_WORK_MEM=2GB
PDB_EFFECTIVE_CACHE_SIZE=48GB
```

Run `docker compose up -d` again to apply a change. A second stack also needs its own `PDB_PORT`, `PDB_BOLT_PORT` and `COMPOSE_PROJECT_NAME`.

Rebuilding the extension after a change, running the tests and the other development commands are in [Development](/contributing/development/).

## Pre-built packages

For a PostgreSQL %%tests.pgRange%% you run yourself, on Linux (amd64 with AVX2, or arm64):

```bash
curl -fsSL https://plexari.com/plexaridb/install.sh | sudo bash -s -- --configure-preload
```

The script downloads the [latest release](https://github.com/plexari/plexaridb/releases/latest) for the PostgreSQL that is running, checks it against the release's checksum file, and installs the extension and the Bolt server (`/usr/local/bin/plexaridb-bolt`). With `--configure-preload` it also adds `plexaridb` to `shared_preload_libraries`, after the libraries the running server has loaded; where it cannot, it prints what to add. If you changed that setting and have not restarted since, restart before you run the script, or your change is lost. Then:

1. Restart PostgreSQL. The script never does that for you.
2. [Set up a database](#set-up-a-database), by hand: the script named there is in the repository. The `CREATE EXTENSION ... vector` line needs pgvector, which the packages do not include; without pgvector, leave that line out. pgvector is optional: vector and hybrid search work without it, comparing the query with every stored embedding; the `inner_product` metric and an [index for them](/hybrid/vector-search/#pgvector-integration) need it.

It needs these, and stops before it replaces a file if one is missing:

- glibc 2.34 or later, as in Ubuntu 22.04, Debian 12 and RHEL 9;
- the minor release of PostgreSQL the package was compiled against, or a later one;
- `pg_config`, which some distributions put in PostgreSQL's development package;
- the OpenMP runtime: `libgomp1` on Debian and Ubuntu, `libgomp` on RHEL.

On amd64 it also needs AVX2, from source as well. The script of release 0.1.0 only warns where the CPU has none: do not install it there, since PostgreSQL may not start with it. Later ones stop.

To read the script first, download it and run it with `sudo bash install.sh`. `--help` lists its options, `--pg-version` among them, for a machine with several versions of PostgreSQL. [Updating](/operations/updating/) covers a newer release.

## From source

### Prerequisites

- PostgreSQL %%tests.pgRange%% with its development headers, and a C toolchain.
- [pgvector](https://github.com/pgvector/pgvector), for the setup script and for the `inner_product` metric and [indexed vector search](/hybrid/vector-search/#pgvector-integration). The engine itself does not need it, and cosine and euclidean vector search and hybrid search work without it, more slowly on many embeddings. The tests that use it run on pgvector 0.8.6, built from source, which is the oldest release tested, and on the release the PostgreSQL package archive carries when the test images are built.
- On x86_64, a CPU with AVX2 (Intel since Haswell, AMD since Excavator).
- For the Bolt server only, the Rust toolchain that `bolt/rust-toolchain.toml` pins: `scripts/install-rust.sh` installs it (rustup checked against pinned hashes). The server needs neither libpq nor OpenSSL headers.

```bash
# Ubuntu/Debian (replace 16 with your server version; add PostgreSQL's apt
# repository, https://wiki.postgresql.org/wiki/Apt, if your release lacks it)
sudo apt install postgresql-server-dev-16 postgresql-16-pgvector build-essential
```

### Build and install

The build uses PGXS, so it targets whichever Postgres `pg_config` on your `PATH` points at:

```bash
git clone https://github.com/plexari/plexaridb.git
cd plexaridb
make
sudo make install
```

`make` compiles for the CPU of the machine it runs on. To build for other machines, name a baseline instead: `make MARCH=x86-64-v3` (any x86_64 CPU with AVX2) or `make MARCH=armv8-a`.

OpenMP is used when the compiler supports it, and `make` prints whether it found it; without it, the parallel algorithms run on one thread.

### Preload the library

Add the library to `postgresql.conf` (append it if the line already lists others) and restart PostgreSQL:

```ini
shared_preload_libraries = 'plexaridb'
```

`CREATE EXTENSION plexaridb` also works without this line, but these start only when the server starts with the library loaded:

- the in-memory graph store, which the fast traversals and most algorithms read;
- the janitor, the background worker that rebuilds the graph store after writes;
- saved [projections](/concepts/projections/);
- the multi-tenant functions (`pdb_enable_rls()`, `pdb_enable_user_isolation()`), which refuse to run otherwise.

[Deployment](/operations/deployment/#shared_preload_libraries) has the full list.

### Set up a database

One script does this whole step. It creates the database if it is missing, creates the `plexaridb` and `vector` extensions, and sets the database's `search_path`. Run it from the repository checkout on the database server's host. It connects with `psql -U postgres`, so run it as an OS user who can do that (on Debian and Ubuntu, `sudo -u postgres`). It needs pgvector, and stops with an error without it:

```bash
scripts/init_database.sh mydb
```

To do the same by hand, connect to the database you want the graph in and create the extensions. Without pgvector, leave out the `vector` line:

```sql
CREATE EXTENSION IF NOT EXISTS plexaridb;
CREATE EXTENSION IF NOT EXISTS vector;
SET search_path = plexaridb, public;
```

The extension's functions live in the `plexaridb` schema; the `SET` makes them callable by their plain names in this session. To make that the default for every new session in the database:

<!-- example: not-runnable a template: <database> is your database's name -->
```sql
ALTER DATABASE <database> SET search_path = plexaridb, public;
```

`CREATE EXTENSION plexaridb` is the whole install: it creates every function and table of a default install, `pdb_hybrid_search`, `pdb_upsert_node` and the rest included. The audit log is not among them. It is created when auditing is first enabled (`pdb_enable_audit()`), or directly with `pdb_audit_log_create()`.

The optional modules (change capture) are not part of the extension. `scripts/load_runtime_modules.sh` loads the ones `PDB_OPTIONAL_MODULES` names. Its first argument is where to run `psql`: `local` runs it on this host, and a container name runs it inside that container:

```bash
PDB_OPTIONAL_MODULES=cdc scripts/load_runtime_modules.sh local mydb
```

### Verify

```sql
SELECT extname, extversion FROM pg_extension WHERE extname = 'plexaridb';
SELECT pdb_version();
```

```
  extname  | extversion
-----------+------------
 plexaridb | 0.4.1

 pdb_version
-------------
 0.4.1
```

## The enterprise extension

A separately licensed enterprise extension, with compliance and multi-tenant additions, is available on request; it is not in the public repository. Everything this site documents is in the Apache 2.0 core, except where a page says it needs the enterprise extension.

## The Bolt server

The Bolt server is a standalone daemon written in Rust. The pre-built packages install it as `/usr/local/bin/plexaridb-bolt`; from source it is built separately with cargo:

```bash
sudo sh scripts/install-rust.sh   # once; installs to /usr/local/cargo, put its bin on PATH
make bolt                         # cargo build --release --locked
./plexaridb-bolt --port 7687 --pg-connstr "host=localhost dbname=mydb user=postgres"
```

The default listen port is 7687, the same as Neo4j. The Docker environment starts it automatically.

With no authentication configured, as here, every Bolt client runs as the `--pg-connstr` login (here the superuser `postgres`), so the server listens on localhost only. Before other machines connect, set up API keys or JWTs and an unprivileged login: see [Bolt authentication](/protocols/bolt/#authentication). TLS and the other options are on the same page.

## Kubernetes

Manifests and a Helm chart are in `deploy/k8s/` and `deploy/helm/` in the repository. A PostgreSQL operator that runs a custom image and lets you set `shared_preload_libraries` (CloudNativePG, for one) can run PlexariDB too; no operator is tested. See [Deployment](/operations/deployment/).

## Next steps

- [Quickstart](/getting-started/quickstart/): create a graph and run Cypher and algorithms.
- [Migrating from Neo4j](/getting-started/neo4j-migration/): point existing Neo4j drivers at PlexariDB.
- [Architecture](/concepts/architecture/): how the engine fits inside PostgreSQL.
- [Updating PlexariDB](/operations/updating/): move an install to a newer release.
