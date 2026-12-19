# PlexariDB

**Graph database for the Postgres you already run.**

Neo4j's Cypher and drivers over your existing tables, under the same snapshot
as your SQL.

[![License: Apache 2.0](https://img.shields.io/badge/license-Apache%202.0-blue.svg)](./LICENSE)
[![PostgreSQL 15–18](https://img.shields.io/badge/PostgreSQL-15–18-336791.svg)](#install)

> **Preview.** PostgreSQL 15–18 on Linux (amd64 / arm64). PlexariDB is a C extension
> loaded through `shared_preload_libraries`, like TimescaleDB and Citus. **Managed Postgres
> services (Amazon RDS, Aurora, Google Cloud SQL, Azure, DigitalOcean, and others) only
> run extensions on their own approved lists, so they cannot run it today.** It runs on
> self-managed Postgres. Kubernetes manifests and a Helm chart are in `deploy/`, and a
> PostgreSQL operator that runs a custom image (CloudNativePG, for one) can run it too;
> neither the manifests nor any operator is tested.
> Gaps and workarounds:
> [Known issues](./docs/src/content/docs/reference/known-issues.md).

## Try it

```bash
docker compose up -d --build
# Builds the image (a few minutes the first time), starts Postgres and the
# Bolt server, and creates the plexaridb database with the extension.
# Postgres on localhost:5434, Bolt on localhost:7687.
psql "postgresql://postgres:postgres@localhost:5434/plexaridb"
```

Start with ordinary tables. Register `people` as nodes and each `follows`
row as one relationship. The graph store keeps only the connections;
`p.name` is read from `app.people` when the query runs.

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
-- build the in-memory adjacency once the registration has committed
SELECT pdb_graph_store_build();
```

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

Cypher reads under the same snapshot as your SQL, so it sees an
uncommitted write in its own transaction, and a rollback takes it back.
Changed values need no refresh:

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

New rows in `app.people` or `app.follows` are different: they reach the
graph after `SELECT pdb_mapped_graph_refresh('default');` or through
change triggers ([freshness options](./docs/src/content/docs/concepts/mapped-graph.md#freshness)).

The same graph over Bolt, with the official Neo4j Python driver
(`pip install neo4j`). The container runs Bolt with no authentication,
so any credentials are accepted; keep it local.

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
those to the tables instead. More in the
[Bolt protocol notes](./docs/src/content/docs/protocols/bolt.md).

The examples above run on every gate: `test/readme/check_readme.py` executes
each block in order against a fresh database and compares the commented results.

## What you get

- Cypher and Bolt inside Postgres, under the same MVCC snapshot as your
  SQL, vectors, and full-text search.
- Topology mode: graph over existing tables without copying row values.
  Cypher `SET`, `CREATE` and `DELETE` write your rows, and your tables'
  row security applies to the graph. Full limits:
  [mapped graph / topology](./docs/src/content/docs/concepts/mapped-graph.md#topology-mode-limits).
- Hybrid search with `pdb_hybrid_search` (graph + vector + text).
  Call SQL from Cypher with `pdb_sql(...)`.
- openCypher TCK: 3897 / 3897 scenarios, measured 2026-11-21
  ([report](./tck/reports/plexaridb_2026-11-21.json); 481 of them match the error's
  category, not its subcode). See [`tck/`](./tck/).

## Install

### Docker (recommended for a first look)

```bash
docker compose up -d --build
```

The compose file preloads `plexaridb`, runs the Bolt server, and creates the
`plexaridb` database with the extension on a fresh volume.
`./docker-dev.sh start` does the same and adds the development commands
(`./docker-dev.sh help`).

### Self-hosted Postgres

1. Build and install for PostgreSQL **15–18**
   ([installation guide](./docs/src/content/docs/getting-started/installation.md)):

   ```bash
   make && sudo make install
   ```

2. Add to `postgresql.conf` and restart:

   ```
   shared_preload_libraries = 'plexaridb'
   ```

3. In each database:

   ```sql
   CREATE EXTENSION plexaridb;
   ```

   That is the whole install: the statement creates every function and
   table of a default install. The optional modules (change capture) are
   loaded on request, from the repository checkout:

   ```bash
   PDB_OPTIONAL_MODULES=cdc scripts/load_runtime_modules.sh local <database>
   ```

## Benchmarks

Self-run LDBC SNB–**derived** workload on SF100 (282.6M nodes, 1.76B edges),
recorded **2026-12-19**, against Neo4j **5.26 Community** on the same host
(Neo4j's runs were taken the day before):

> **Host:** AMD EPYC 7302 (16 cores / 32 threads), 251 GB RAM, NVMe storage.
> Both engines on that machine, one driven at a time.

| Path | Geomean vs Neo4j | Detail |
| --- | --- | --- |
| SQL (`pdb_cypher`) | 4.03× | Faster on 23 / 23 queries Neo4j answered by median, 22 / 23 at p95 |
| Bolt | 3.30× | Faster on 23 / 23 queries Neo4j answered by median, 22 / 23 at p95 |
| On-disk store | 121.4 GB vs 146.9 GB | PlexariDB's store file against Neo4j's whole database directory |

The record runs 24 queries; Neo4j passed the run's 300 s per-call cap on
IC14, so the ratios cover the other 23.

- Artifact: [`bench/comparisons/ldbc_real_sf100_comparison.json`](./bench/comparisons/ldbc_real_sf100_comparison.json)
- Reproduce: `bench/run_ldbc.sh real_sf100 3 all` against a loaded SF100
- **These are not official LDBC Benchmark Results**
  ([fair-use policy](https://ldbcouncil.org/benchmarks/fair-use-policies/)). Unaudited; name the differences if you publish.
- Numbers are **superuser** reads. Under row security, hops and walks
  still answer from the graph store, over Bolt too, where a tenant's session
  also takes its role's setting defaults when it logs on. PageRank does
  too, and so do label counts under the label and tenant policies
  `pdb_enable_rls` writes and, for a label whose nodes carry no other, under
  the enterprise grant policies. The other graph algorithms, reads on a standby
  and statements that write fall back to SQL and run far slower
  ([known issues](./docs/src/content/docs/reference/known-issues.md)). The SF100 record under row security times
  hops, label counts and PageRank as a role against the same reads as a
  superuser:
  [`bench/comparisons/rls_sf100_2026-12-04.json`](./bench/comparisons/rls_sf100_2026-12-04.json).
  Two records on a generated 30-million-node graph time a tenant split
  and the enterprise role-grant policies; under both, every hop, walk and
  label count stays within 2x of a superuser's in a session that has run
  the read before:
  [`rls_scale_tenant_warm_2026-12-05.json`](./bench/comparisons/rls_scale_tenant_warm_2026-12-05.json),
  [`rls_scale_grant_warm_2026-12-05.json`](./bench/comparisons/rls_scale_grant_warm_2026-12-05.json).
  All three are tabled on the benchmarks page.
- Per-query tables, the losses and the conditions:
  [benchmarks page](./docs/src/content/docs/performance/benchmarks.md).

## Extension and license

| Extension | License | Role |
| --- | --- | --- |
| `plexaridb` | Apache 2.0 | Core engine, Cypher, algorithms, Bolt |

The core engine is Apache 2.0, and this repository is the core. Enterprise
features (audit, SIEM export, field encryption, graph-aware access control)
are a separate, commercially licensed extension, available on request.

## Status

Preview software. Expect sharp edges; file them with a reproducer.

Backups, HA, and PITR stay with Postgres (pgBackRest, CloudNativePG,
Crunchy PGO, and the rest). PlexariDB does not replace them.

Building, testing and contributing: [`CONTRIBUTING.md`](./CONTRIBUTING.md).

## Early users

PlexariDB is in preview, and the next work goes where real workloads
point. If you run Neo4j next to Postgres, or GraphRAG on data that lives
in Postgres, tell us what you are running and what it would take to move
it: [partners@plexari.com](mailto:partners@plexari.com).

## License

- Community: [Apache License 2.0](./LICENSE)
- Enterprise: commercial license, available on request

Copyright (c) 2026 Matthew Alford
