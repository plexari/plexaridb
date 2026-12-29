<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="./docs/src/assets/plexaridb-lockup-dark.svg">
  <img alt="PlexariDB" src="./docs/src/assets/plexaridb-lockup-light.svg" height="56">
</picture>

**A full graph database, inside Postgres.**

[![CI](https://github.com/plexari/plexaridb/actions/workflows/ci.yml/badge.svg?branch=main&event=push)](https://github.com/plexari/plexaridb/actions/workflows/ci.yml?query=branch%3Amain+event%3Apush)
[![License: Apache 2.0](https://img.shields.io/badge/license-Apache%202.0-blue.svg)](./LICENSE)
[![PostgreSQL 15–18](https://img.shields.io/badge/PostgreSQL-15–18-336791.svg)](#install)

[Documentation](https://docs.plexari.com/plexaridb/) ·
[Quickstart](https://docs.plexari.com/plexaridb/getting-started/quickstart/) ·
[Moving from Neo4j](https://docs.plexari.com/plexaridb/getting-started/neo4j-migration/) ·
[Benchmarks](#benchmarks) ·
[Known issues](https://docs.plexari.com/plexaridb/reference/known-issues/) ·
[Blog](https://plexari.com/blog/)

</div>

PlexariDB is a PostgreSQL extension that adds Cypher, Neo4j drivers over Bolt,
and 100+ graph algorithms, on a store built for traversal. Your existing tables
can be the graph, and graph queries read the same snapshot as your SQL.

> [!IMPORTANT]
> **PlexariDB is in preview, and it needs a Postgres you manage yourself**, on
> Linux (amd64 with AVX2, or arm64). Amazon RDS, Aurora, Google Cloud SQL, Azure,
> DigitalOcean and other managed services run only the extensions on their own
> lists, so they cannot run it today.

## Try it

You need Docker:

```bash
docker run -d --name plexaridb --shm-size 1g \
  -e POSTGRES_PASSWORD=postgres -e POSTGRES_DB=plexaridb -e PLEXARIDB_BOLT=open \
  -p 127.0.0.1:5434:5432 -p 127.0.0.1:7687:7687 \
  ghcr.io/plexari/plexaridb
# PostgreSQL 16 on localhost:5434, Bolt on localhost:7687.  The first start
# creates the database; until it is done, psql is refused.
docker exec -it plexaridb psql -h 127.0.0.1 -U postgres plexaridb
```

It is for trying out, not for real data: the Postgres superuser's password is
`postgres`, and `PLEXARIDB_BOLT=open` starts a Bolt server that accepts any
credentials. Both ports are published on this machine only. Other containers on
Docker's default network can reach them too. With Docker Engine
older than 28.0.0, other machines on the same local network can still reach
them, so run it only on a network you trust. `docker rm -fv plexaridb` removes
the container and its data.

To build it from source instead, clone this repository and run
`docker compose up -d --build`
([Installation](https://docs.plexari.com/plexaridb/getting-started/installation/)).

### Three ways to hold a graph

Choose by where your data should live:

- **Topology mode:** your tables keep the data. PlexariDB stores only the
  connections and each row's key, and reads each value from your table. The example below uses it.
- **A mapped copy:** PlexariDB keeps a copy of your tables or views, refreshed
  when you ask or on a schedule.
- **A native graph:** the data is written into PlexariDB, with Cypher
  `CREATE`, a bulk load or an import from Neo4j. The
  [quickstart](https://docs.plexari.com/plexaridb/getting-started/quickstart/)
  builds one.

[Which graph to use](https://docs.plexari.com/plexaridb/concepts/graph-model/#which-graph-to-use)
compares them.

### Turn your tables into a graph

Start with ordinary tables. Register `people` as nodes and each `follows`
row as one relationship. PlexariDB keeps the connections and each
row's key; `p.name` is read from `app.people` when the query runs.

```sql
SET search_path = plexaridb, public;

CREATE SCHEMA app;
CREATE TABLE app.people  (person_id bigint PRIMARY KEY, name text NOT NULL);
CREATE TABLE app.follows (follower_id bigint REFERENCES app.people,
                          followed_id bigint REFERENCES app.people);
CREATE TABLE app.orders  (order_id bigint PRIMARY KEY,
                          person_id bigint REFERENCES app.people,
                          total numeric);

INSERT INTO app.people  VALUES (1, 'Ada'), (2, 'Grace'), (3, 'Jean');
INSERT INTO app.follows VALUES (1, 2), (2, 3);
INSERT INTO app.orders  VALUES (10, 2, 40), (11, 3, 25), (12, 3, 30);

-- graph, table, key, label, properties Cypher can read
SELECT * FROM pdb_mapped_graph_create_topology(
  'default', 'app.people', ARRAY['person_id'], 'Person', ARRAY['person_id', 'name']);
-- graph, table, from columns, from table, to columns, to table, type
SELECT pdb_mapped_graph_add_join_table(
  'default', 'app.follows', ARRAY['follower_id'], 'app.people',
  ARRAY['followed_id'], 'app.people', 'FOLLOWS');
-- build the graph store once the registration has committed
SELECT pdb_graph_store_build();
```

### Join Cypher to SQL

`pdb_cypher` returns one `jsonb` row per result, so its output joins like
any other set. Here Cypher finds everyone Ada reaches in two hops, and SQL
totals their orders from a table the graph knows nothing about:

```sql
SELECT c->>'name' AS name, sum(o.total) AS spent
FROM pdb_cypher($$
  MATCH (:Person {person_id: 1})-[:FOLLOWS*1..2]->(p:Person)
  RETURN DISTINCT p.person_id AS id, p.name AS name
$$) AS c
JOIN app.orders o ON o.person_id = (c->>'id')::bigint
GROUP BY 1 ORDER BY 1;
-- Grace | 40
-- Jean  | 55
```

### Same transaction, same snapshot

Cypher reads your tables' values under the same snapshot as your SQL, so it
sees an uncommitted change to a value in its own transaction, and a rollback
takes it back. No refresh is needed:

```sql
BEGIN;
UPDATE app.people SET name = 'Grace Hopper' WHERE person_id = 2;
SELECT * FROM pdb_cypher($$
  MATCH (p:Person {person_id: 2}) RETURN p.name AS name
$$);
-- {"name": "Grace Hopper"}
ROLLBACK;
-- the same query now returns {"name": "Grace"}
```

New rows and changed connections written in SQL are different. They reach the graph at the
next `SELECT pdb_mapped_graph_refresh('default');`, or by an incremental or
automatic refresh fed by change triggers
([freshness options](https://docs.plexari.com/plexaridb/concepts/mapped-graph/#freshness)).

### Rank it with a graph algorithm

Algorithms are SQL functions, so their results join like tables. PageRank over
who follows whom:

```sql
SELECT n.properties->>'name' AS name, round(p.pagerank_score::numeric, 2) AS score
FROM pdb_pagerank() p
JOIN pdb_nodes n USING (node_id)
ORDER BY p.pagerank_score DESC;
-- Jean  | 0.39
-- Grace | 0.28
-- Ada   | 0.15
```

### Use a Neo4j driver

The same graph over Bolt, with Python 3 and the official Neo4j driver
(`pip install neo4j`). This container accepts any Bolt credentials:

```python
from neo4j import GraphDatabase

driver = GraphDatabase.driver("bolt://localhost:7687", auth=("neo4j", "password"))
with driver.session() as session:
    result = session.run(
        "MATCH (:Person {person_id: $id})-[:FOLLOWS*1..2]->(p:Person) "
        "RETURN p.name AS name ORDER BY name",
        {"id": 1},
    )
    print([r["name"] for r in result])   # ['Grace', 'Jean']
driver.close()
```

On a graph built this way, Cypher `SET`, `CREATE` and `DELETE` write the
rows in your tables; `MERGE` and relationship writes are refused, so write
those to the tables instead.

The SQL and Python examples are tested: `test/readme/check_readme.py` runs them
in order against a fresh database and compares the results shown.

## What you get

- **Cypher and Neo4j drivers.** Call Cypher from SQL with `pdb_cypher()`, or
  connect a Neo4j driver to the [Bolt server](https://docs.plexari.com/plexaridb/protocols/bolt/). The official
  Python driver is tested; the others speak the same protocol but are not
  tested yet. The engine passes 3897 / 3897 openCypher TCK scenarios, measured
  2026-11-21 ([report](./tck/reports/plexaridb_2026-11-21.json); 481 of them
  match the error's category, not its subcode).
- **A graph over the tables you have.** [Topology mode](https://docs.plexari.com/plexaridb/concepts/topology-mode/),
  used above, stores the connections and each row's key, and reads
  every value from your tables.
  Cypher can `SET`, `CREATE` and `DELETE` your rows. You can also copy tables
  into the graph, which then answers as of its last refresh, or create a graph
  directly in Cypher.
- **100+ graph algorithms.** PageRank, shortest paths, Leiden, betweenness,
  similarity, max-flow and more, as
  [SQL functions](https://docs.plexari.com/plexaridb/tutorials/network-analysis/).
- **Graph, vector and text in one query.**
  [`pdb_hybrid_search`](https://docs.plexari.com/plexaridb/hybrid/hybrid-search/) ranks by all three, and
  `id(n) IN pdb_sql(...)` filters a Cypher match by a SQL query, each under
  [one MVCC snapshot](https://docs.plexari.com/plexaridb/concepts/snapshot-consistency/).
- **Row security on the graph.** In topology mode, policies on a node's source
  table also decide which nodes a role sees; Cypher cannot write to a table that
  has row security on. A copied table's own policies do not carry over to the
  copy. For a native graph or a copy, `pdb_enable_rls()` writes
  policies that filter by the labels, relationship types and tenant set for the
  session. A copy's nodes take their tenant from a `tenant_id` column copied as
  a string property: not a number, and not a key column unless the property
  list names it. By default, a session with none set sees everything: the
  [multi-tenant guide](./docs/security/multi-tenant.md) shows how to lock that
  down.
- **Postgres operations.** [Physical backups, point-in-time recovery and
  streaming replication](https://docs.plexari.com/plexaridb/operations/backups/) cover the graph too.
  `pg_dump` does not yet carry everything; the same page lists what it leaves
  out.

## How it works

PlexariDB runs inside the Postgres server process. It keeps each node's
connections together in its own store under the data directory, so a hop reads
a node's neighbors directly instead of joining through an index. Writes go
through Postgres's WAL. When the store cannot answer a query, the engine runs it
as SQL instead, which is usually slower. Creating a named graph
beside the default one sends Cypher queries on every graph in that database
through SQL.

The Bolt server is a separate process, written in Rust, that connects to
Postgres like any other client. More in
[Architecture](https://docs.plexari.com/plexaridb/concepts/architecture/).

## Is it a fit?

**Good fit:** your data is already in Postgres and the questions are about how
it connects: recommendations, fraud rings, access paths, GraphRAG. Or you run
Neo4j beside Postgres and want one database to operate.

**Not yet:**

- **You are on managed Postgres.** See the note at the top.
- **You need Cypher to write relationships into your own tables.** Topology mode
  refuses `MERGE` and relationship writes; write those rows in SQL. A graph
  created in Cypher takes both.
- **You call Neo4j's `gds.*` procedures or depend on all of APOC.** Algorithms
  are SQL functions here, and APOC is a subset. Check the
  [migration guide](https://docs.plexari.com/plexaridb/getting-started/neo4j-migration/) first.
- **You need one graph spread over several servers.** PlexariDB runs on a single
  Postgres primary.

[Known issues](https://docs.plexari.com/plexaridb/reference/known-issues/) lists the slower paths, refusals and gaps, with a
workaround where one exists.

## Install

For a first look, use Docker as in [Try it](#try-it).

### Pre-built packages

On your own Postgres, on Linux (amd64 with AVX2, or arm64, with glibc 2.34 or later):

```bash
curl -fsSL https://plexari.com/plexaridb/install.sh | sudo bash -s -- --configure-preload
```

This installs the latest release's extension and Bolt server for the PostgreSQL that is
running, 15 to 18, after checking the download's checksum, and adds `plexaridb` to
`shared_preload_libraries`, or prints what to add where it cannot. It needs a current minor release of PostgreSQL and the OpenMP
runtime (`libgomp1` on Debian and Ubuntu, `libgomp` on RHEL), and stops before it changes
anything if either is missing. On an amd64 CPU without AVX2 do not install it: release
0.1.0's script only warns. Then restart Postgres, and in each database where you want a
graph:

```sql
CREATE EXTENSION plexaridb;
SET search_path = plexaridb, public;
```

### From source

You need PostgreSQL 15–18 with its server headers, and a C toolchain. Indexed vector
search also needs pgvector, and the Bolt server needs Rust. On Debian or Ubuntu, with
your server's version in place of 16 (add [PostgreSQL's apt repository](https://wiki.postgresql.org/wiki/Apt)
if your release does not carry that version):

```bash
sudo apt install postgresql-server-dev-16 postgresql-16-pgvector build-essential
```

The [installation guide](https://docs.plexari.com/plexaridb/getting-started/installation/) has the full list.

1. Build and install, from a clone of this repository:

   ```bash
   make && sudo make install
   ```

2. Add the library to `shared_preload_libraries` in `postgresql.conf` (append it
   if others are listed) and restart Postgres:

   ```
   shared_preload_libraries = 'plexaridb'
   ```

3. In each database where you want a graph:

   ```sql
   CREATE EXTENSION plexaridb;
   SET search_path = plexaridb, public;
   ```

Neo4j drivers also need the
[Bolt server](https://docs.plexari.com/plexaridb/getting-started/installation/#the-bolt-server): the packages
install it, and `make bolt` builds it from source. Kubernetes manifests and a Helm chart are in `deploy/`, and a
PostgreSQL operator that runs a custom image and lets you set
`shared_preload_libraries` should be able to run PlexariDB too; neither the
manifests nor any operator is tested.

## Benchmarks

Against Neo4j **5.26 Community** on the same machine, with a workload derived
from LDBC SNB on SF100 (282.6M nodes, 1.76B edges), recorded **2026-12-19**:

| Path | Geomean vs Neo4j | Detail |
| --- | --- | --- |
| SQL (`pdb_cypher`) | 4.03× | Faster on 23 / 23 queries Neo4j answered by median, 22 / 23 at p95 |
| Bolt | 3.30× | Faster on 23 / 23 queries Neo4j answered by median, 22 / 23 at p95 |
| On-disk store | 121.4 GB vs 146.9 GB | PlexariDB's store file against Neo4j's whole database directory |

- **These are not official LDBC Benchmark Results**
  ([fair-use policy](https://ldbcouncil.org/benchmarks/fair-use-policies/)).
  We ran them ourselves, and they are unaudited.
- The record runs 24 queries: 21 LDBC Interactive reads and three graph
  algorithms. Neo4j passed the 300 s per-call cap on IC14, so the ratios cover
  the other 23.
- The host is an AMD EPYC 7302 (16 cores / 32 threads) with 251 GB of RAM and
  NVMe storage. One engine was measured at a time, Neo4j the day before.
- Reads ran as a superuser, on a native graph (the data stored in PlexariDB),
  not a mapped copy or topology mode. For a role that row security restricts, single hops, variable-length paths,
  PageRank and the other reads
  [known issues](https://docs.plexari.com/plexaridb/reference/known-issues/) lists can still use the graph
  store. Everything else goes through SQL and can be far slower, including, in
  topology mode, every read by a role that a source table's policy restricts.
- To repeat it, follow
  [the steps on the benchmarks page](https://docs.plexari.com/plexaridb/performance/benchmarks/#repeat-the-sf100-comparison),
  which set both engines' memory as it was for the record. The record is
  [`bench/comparisons/ldbc_real_sf100_comparison.json`](./bench/comparisons/ldbc_real_sf100_comparison.json).

The [benchmarks page](https://docs.plexari.com/plexaridb/performance/benchmarks/) has every query, the
conditions, and the same kinds of reads timed under row security.

## Get involved

Expect sharp edges, and please
[open an issue](https://github.com/plexari/plexaridb/issues) with a reproducer
when you hit one. [CONTRIBUTING.md](./CONTRIBUTING.md) covers building, testing
and what to discuss before a pull request. Report vulnerabilities privately, as
[SECURITY.md](./SECURITY.md) describes.

If you run Neo4j next to Postgres, or GraphRAG on data that lives in Postgres,
tell us what you are running and what it would take to move it:
[partners@plexari.com](mailto:partners@plexari.com).

## License

This repository is the whole core engine, under the
[Apache License 2.0](./LICENSE). A separate enterprise extension adds a
tamper-evident audit chain, SIEM export, field encryption and graph-aware
role-based access control. It has a commercial license and is available on
request.

To ask about it, email [partners@plexari.com](mailto:partners@plexari.com). It
helps to say what you are building, roughly how many nodes, edges and tenants
your graph holds, where PostgreSQL runs, and which of these features you need.
Please leave out confidential data.

Copyright (c) 2026 Matthew Alford

PostgreSQL and Neo4j are trademarks of their owners. PlexariDB is an independent
project, not affiliated with or endorsed by either.
