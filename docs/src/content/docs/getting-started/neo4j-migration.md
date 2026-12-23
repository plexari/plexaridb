---
title: Migrating from Neo4j
description: Connect existing Neo4j drivers to PlexariDB's Bolt server unchanged, and move your data with the built-in import tools.
---

PlexariDB speaks the Bolt wire protocol on port 7687 — the same port and protocol as Neo4j. For most applications, migration is two steps: point your existing driver at PlexariDB, and import your data. Driver code is unchanged and most Cypher carries over as-is, but check your queries against the gaps below first.

## First: check Cypher compatibility

Moving data is the easy part. What decides a migration is whether your **queries** run. Check that first:

1. **Read the [Cypher support matrix](/cypher/overview/#support-matrix).** It lists which clauses, expressions, patterns, and functions are supported. The engine passes %%tck.pass%% of the %%tck.total%% openCypher TCK scenarios as of the %%tck.date%% run (`tck/reports/` in the repository has the report).
2. **Compare it to your own queries.** Grep your code and saved query logs for the constructs and `apoc.*` / `gds.*` calls you actually use, and confirm each is supported.

The gaps a Neo4j codebase is most likely to hit:

- **GDS algorithms** — `gds.pageRank.stream` and friends are not Cypher procedures here. They are [SQL functions](#what-maps-to-what) (`pdb_pagerank(...)`), so those calls need rewriting.
- **Some APOC procedures**: PlexariDB implements a subset. [APOC procedures](/tutorials/apoc-procedures/) lists what is there.
- **Property indexes** — `CREATE INDEX` on a node property works; `POINT`, composite and relationship indexes are refused. Like a Neo4j index, it is not ready at once. It takes effect at the next graph store build, which the janitor runs shortly after the statement commits. Until then `SHOW INDEXES` reports `POPULATING` and a lookup scans the label.
- **Constraints** — node uniqueness constraints work and raise `ConstraintError` as Neo4j does; relationship uniqueness constraints are refused.
- **Values a parameter cannot carry** — bytes, `NaN`, infinities and a datetime in a named time zone are refused as Bolt parameters, with a client error. Send a datetime with its offset. See [known issues](/reference/known-issues/#what-a-bolt-parameter-cannot-carry).

An unsupported construct usually fails with an error when the query runs (a missing `gds.*` procedure reports `ProcedureNotFound`), so run your test suite against PlexariDB before cutover, not after.

## The Bolt server

`plexaridb-bolt` is a standalone daemon that accepts Bolt connections and executes Cypher against PostgreSQL. It negotiates Bolt 4.1, 4.3, 4.4 and 5.0 to 5.6, so current Neo4j drivers connect with the protocol they prefer.

In the Docker environment it is already running on `localhost:7687`. To run it yourself:

```bash
make bolt        # needs the Rust toolchain: scripts/install-rust.sh installs it
./plexaridb-bolt --port 7687 \
  --pg-connstr "host=localhost dbname=plexaridb user=postgres" \
  --log-level info
```

The PostgreSQL credentials live in `--pg-connstr` on the server side, not in the Bolt client.

- **With no authentication configured**, the server accepts any client credentials and runs every client as the `--pg-connstr` login. So it listens on loopback only. The Docker environment opts out with `--insecure-open-access`, for development.
- **For anything else, configure API keys or JWTs.** Each credential maps to a PostgreSQL role, and the `--pg-connstr` login must then be an unprivileged authenticator, not `postgres`. [Bolt authentication](/protocols/bolt/#authentication) has the setup.
- **TLS** is `--require-tls` with `--tls-cert`/`--tls-key`.
- **Kerberos is not supported.** A Neo4j deployment that authenticates drivers with Kerberos (an add-on to Neo4j Enterprise) moves to API keys or JWTs.

## Step 1: Change the connection URI

This is the only application code change. With the official Neo4j Python driver (the test suite runs version 5.28):

```python
from neo4j import GraphDatabase

# Before: GraphDatabase.driver("bolt://neo4j-host:7687", auth=("neo4j", "password"))
# With no server auth configured (the Docker environment), any credentials are accepted.
driver = GraphDatabase.driver("bolt://localhost:7687", auth=("postgres", "postgres"))

with driver.session() as session:
    result = session.run(
        "MATCH (p:Person {name: $name})-[:KNOWS]->(friend) "
        "RETURN friend.name AS friend ORDER BY friend",
        name="Alice")
    for record in result:
        print(record["friend"])
```

Sessions, transactions, and parameters behave as the driver expects. The JavaScript, Go, Java and .NET drivers speak the same protocol, so the same change should be all they need, but only the Python driver is tested. The `database` a session names is ignored; the server always uses the database in its `--pg-connstr`.

## Step 2: Choose an import path

There are three ways to move the data; pick by graph size and whether you can reach a live source. They differ only in how the data gets in — the resulting graph is identical.

| Your situation | Use |
|---|---|
| **Small graph** (up to a few hundred thousand records: the whole export is one value in memory) | JSON export → `pdb_neo4j_import` |
| **Medium/large graph, offline cutover** (most common) | CSV export → `tools/neo4j_csv_import.py` |
| **Large graph, live source, minimal downtime** | `tools/neo4j_stream_import.py` (streams over Bolt) |

The two scripts (CSV and streaming) need two Python packages:

```bash
pip install 'neo4j>=5.0' psycopg2-binary
```

The sections below cover each path. The JSON walkthrough also doubles as the clearest illustration of the record format and identity handling, so read it first even if you will use CSV or streaming.

### Small graphs: JSON import

**On the source Neo4j**, dump the graph with APOC's JSON export (this is a Neo4j/APOC procedure, not a PlexariDB one — run it against Neo4j):

<!-- example: not-runnable runs on the source Neo4j -->
```cypher
CALL apoc.export.json.all("export.json", {useTypes: true})
```

This writes `export.json` to the Neo4j server's `import/` directory (APOC needs `apoc.export.file.enabled=true`); copy it to the machine you run `psql` on. Each line is one node or relationship record:

```json
{"type":"node","id":"0","labels":["Person"],"properties":{"name":"Alice","born":1985}}
{"type":"relationship","id":"10","label":"ACTED_IN","start":{"id":"0"},"end":{"id":"1"},"properties":{"role":"Trinity"}}
```

`pdb_neo4j_import(data jsonb, options jsonb)` takes a JSON array of those records. Both the object-valued `start`/`end` form shown above and the flat `"startNode": "0"` / `"endNode": "1"` form are accepted. To load the file, read it into a `psql` variable and turn its lines into an array:

<!-- example: not-runnable reads a file on the client with psql's \set -->
```sql
\set export `cat export.json`
SELECT result->>'nodes_imported' AS nodes, result->>'edges_imported' AS edges
FROM pdb_neo4j_import(
       (SELECT jsonb_agg(line::jsonb)
          FROM regexp_split_to_table(:'export', E'\n') AS line)) AS result;
```

If `cat` cannot read the file, the variable is empty and the import fails with `invalid input syntax for type json`, so nothing is half-loaded.

The whole export is loaded as one value in one transaction, which is why this path suits small graphs; for millions of records, use the CSV or streaming path below. The same call with the records written inline:

```sql
SELECT result->>'nodes_imported' AS nodes,
       result->>'edges_imported' AS edges,
       result->'labels_found'    AS labels
FROM pdb_neo4j_import('[
  {"type":"node","id":"0","labels":["Person"],"properties":{"name":"Alice","born":1985}},
  {"type":"node","id":"1","labels":["Movie"],"properties":{"title":"The Matrix","released":1999}},
  {"type":"relationship","id":"10","label":"ACTED_IN","start":{"id":"0"},"end":{"id":"1"},"properties":{"role":"Trinity"}}
]'::jsonb) AS result;
```

```
 nodes | edges |       labels
-------+-------+---------------------
 2     | 1     | ["Person", "Movie"]
```

The importer populates both `node_type` (the first label) and the `node_labels` array that Cypher label matching reads, so the imported graph is immediately queryable:

```sql
SELECT * FROM pdb_cypher('
  MATCH (p:Person)-[r:ACTED_IN]->(m:Movie)
  RETURN p.name AS actor, r.role AS role, m.title AS movie
');
```

```
                          pdb_cypher
--------------------------------------------------------------
 {"role": "Trinity", "actor": "Alice", "movie": "The Matrix"}
```

Notes on identity:

- PlexariDB assigns its own `node_id` values; each imported entity keeps its original Neo4j id in a `_neo4j_id` property.
- Pass `'{"preserve_ids": true}'::jsonb` as the second argument to reuse the numeric Neo4j ids as PlexariDB node ids instead.
- `id(n)` in Cypher returns the PlexariDB internal node id, not the old Neo4j id. If your queries depend on stored ids, match on `n._neo4j_id` or your own key property.

### Medium/large graphs: CSV import

CSV is what most graph migrations use. **On the source Neo4j**, export with APOC (again, a Neo4j-side procedure):

<!-- example: not-runnable runs on the source Neo4j -->
```cypher
CALL apoc.export.csv.all("export.csv", {})
```

Like the JSON export, this writes to Neo4j's `import/` directory; copy `export.csv` to wherever you will run the importer. Then **on the PlexariDB side**, load it:

```bash
python tools/neo4j_csv_import.py export.csv \
  --pg-host localhost --pg-port 5434 --pg-db plexaridb \
  --batch-size 10000
```

(Port 5434 is the Docker environment's; a server you installed yourself is usually on 5432.)

The importer reads APOC's `_id,_labels,_start,_end,_type,…` format, keeps every label of a node (so `:Person:Actor` matches either label), and loads the nodes and relationships in one transaction with [`pdb_graph_bulk_load`](#roll-your-own-bulk-load), which builds the graph store once at the end. `--dry-run` parses and counts without writing; `--skip-build` leaves the build to you.

### Live source: streaming import

When you can connect to a running Neo4j and want to avoid an intermediate file, `tools/neo4j_stream_import.py` pages the live graph over Bolt (nodes first, then relationships) and streams it in bounded chunks, so nothing has to fit in one buffer:

```bash
python tools/neo4j_stream_import.py \
  --neo4j-uri bolt://neo4j-host:7687 --neo4j-user neo4j --neo4j-password secret \
  --pg-host localhost --pg-port 5434 --pg-db plexaridb \
  --batch-size 10000 --jobs 4
```

It keeps every label of a node, and builds the graph store once at the end (`--skip-build` leaves the build to you). `--jobs` reads the source with that many threads.

On a re-run, nodes are matched by id, but relationships would be loaded twice. `--truncate-graph` empties the default graph first.

### Roll your own bulk load

The CSV importer is a wrapper over `pdb_graph_bulk_load(edges_query, nodes_query, ...)`. If your data is already in PostgreSQL tables (or you stage it there with `COPY`), call it directly: the `edges_query` returns `from_node, to_node, edge_type, properties` and the `nodes_query` returns `node_id, node_labels, node_type, properties`. It builds the graph store itself; with `rebuild_csr => false`, run `SELECT pdb_graph_store_build();` afterwards.

### Exporting back out

Export works in the other direction too: `pdb_export_cypher()` emits your PlexariDB graph as plain `CREATE` statements, and `pdb_export_json('{"format":"neo4j"}')` produces APOC-style JSON, so the data can leave the same way it came in.

## What maps to what

| Neo4j | PlexariDB |
|---|---|
| Bolt endpoint `:7687` | `plexaridb-bolt`, same port, Bolt 4.1/4.3/4.4 and 5.0-5.6 |
| Cypher | `pdb_cypher()` via SQL, or Cypher over Bolt; openCypher, plus GQL's `ANY SHORTEST` (not quantified path patterns) |
| APOC procedures | APOC-compatible subset (`apoc.coll.*`, `apoc.map.*`, `apoc.text.*`, …) |
| Graph Data Science library | %%code.algorithmsApprox%% algorithms as SQL functions in the core extension |
| `neo4j-admin` backup | Standard Postgres tooling: physical backups (pgBackRest, WAL-G, `pg_basebackup`), PITR, streaming replication |
| Auth and access control | PostgreSQL roles and grants; Bolt logins by API key or JWT (no Kerberos) |

One backup difference: `pg_dump` carries the graph's nodes, relationships and named graphs,
not yet every table the graph uses ([Backups](/operations/backups/#logical-backups-pg_dump)).

GDS calls translate to set-returning SQL functions you can join and filter like any other relation:

| Neo4j GDS | PlexariDB |
|---|---|
| `gds.pageRank.stream` | `pdb_pagerank(damping_factor, max_iterations, top_k)` |
| `gds.shortestPath.dijkstra.stream` | `pdb_dijkstra(source_id, ...)`, `pdb_find_shortest_path(a, b)` |
| `gds.louvain.stream` / `gds.leiden.stream` | `pdb_louvain_communities(...)` / `pdb_leiden_communities(...)` |
| `gds.labelPropagation.stream` | `pdb_label_propagation_communities(...)` |
| `gds.betweenness.stream` | `pdb_betweenness_centrality(...)` |
| `gds.triangleCount.stream` / `.stats` | `pdb_node_triangle_count(...)` (per node) / `pdb_triangle_count()` (the total) |
| `gds.wcc.stream` | `pdb_connected_components()` |

See the [function reference](/reference/core/) for the full list with signatures.

## What you gain

The reason to migrate is not just operational consolidation. Graph data in PlexariDB lives under the same MVCC snapshot as your relational tables, pgvector embeddings, and full-text indexes — a single statement can traverse the graph and filter on any of them with one consistent view of the data. That architecture is the core of the product; see [Snapshot consistency](/concepts/snapshot-consistency/) and [Architecture](/concepts/architecture/).

Performance holds up against the system you are leaving. On real LDBC SNB SF100 data (282.6M nodes, 1.76B edges) against Neo4j 5.26 Community on the same host, recorded %%bench.real_sf100.sql_date%%: %%bench.real_sf100.sql_geomean%% geometric-mean speedup over SQL and %%bench.real_sf100.bolt_geomean%% over Bolt, faster on %%bench.real_sf100.sql_wins%% and %%bench.real_sf100.bolt_wins%% queries respectively. The reads ran as a superuser, with no row security; these are self-run and unaudited, not official LDBC results. Reproducible with `bench/run_ldbc.sh` in the repository; details, losses and methodology in [Benchmarks](/performance/benchmarks/).

## Migration checklist

1. Stand up PlexariDB ([Installation](/getting-started/installation/)) with `shared_preload_libraries = 'plexaridb'`.
2. Export from Neo4j: `apoc.export.json.all` for a small graph, `apoc.export.csv.all` for a large one, or nothing if you stream from the live source (see [Choose an import path](#step-2-choose-an-import-path)).
3. Import: `pdb_neo4j_import` for JSON, `tools/neo4j_csv_import.py` for CSV, or `tools/neo4j_stream_import.py` from the live source. `pdb_neo4j_import` leaves the graph store to the janitor; run `SELECT pdb_graph_store_build();` to have it at once.
4. Point your drivers at `bolt://your-host:7687`.
5. Run your application's test suite. You should have already inventoried your queries against the [support matrix](/cypher/overview/#support-matrix) (see [First: check Cypher compatibility](#first-check-cypher-compatibility)); the test run confirms it on your real workload.
6. Wire up the Postgres operational stack you already have — [backups](/operations/backups/), replication, monitoring.
