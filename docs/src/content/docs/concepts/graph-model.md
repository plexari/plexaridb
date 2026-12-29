---
title: Graph Data Model
description: How nodes, edges, labels, and JSONB properties are stored in PostgreSQL tables served by PlexariDB's own access method, how multiple graphs share one instance, and how SQL and Cypher see the same data.
sidebar:
  order: 2
---

PlexariDB stores graphs in two PostgreSQL tables: `pdb_nodes` and `pdb_edges`. You read and write them with plain SQL — JSONB columns, triggers, transactions. Cypher, the graph algorithms, and Bolt are all views onto these same rows, under the same MVCC snapshot.

What is unusual is where the rows live. Both tables are served by PlexariDB's own table access method (`pdb_graph_am`) from the [graph store](/operations/graph-store/), a compact file beside the database, rather than from heap pages. That keeps the footprint small, and it changes four things you can see:

- **No SQL indexes.** The tables take no B-tree or GIN index; `CREATE INDEX` on them is refused. Lookups by id and by label are served by the store and by the `pdb_node_labels` table.
- **No `INSERT ... ON CONFLICT`.** Use `pdb_upsert_node()` or `INSERT ... WHERE NOT EXISTS`.
- **Integrity is enforced by the access method**, not by constraints: a duplicate node id, an edge naming a node that does not exist, and deleting a node that still has edges are all refused.
- **Three fixed bounds**, each refused rather than cut: a `node_type` is at most 63 bytes, a node carries at most 16 labels, and a database holds at most 4,095 distinct node types.

This page covers the storage model, the label system, multi-graph scoping, and the rule that makes the whole system composable: **anything SQL writes, Cypher sees, and vice versa — immediately, in the same transaction.**

## Which graph to use

There are three ways to hold a graph. Choose by where the data should live.

| | Native graph | Mapped copy | Topology mode |
|---|---|---|---|
| **The values live** | in PlexariDB | in your tables, and in a copy PlexariDB keeps | in your tables only |
| **Made by** | Cypher `CREATE` and `MERGE`, a bulk load, an [import](/reference/io/) | `pdb_mapped_graph_create` and the auto-register functions | `pdb_mapped_graph_create_topology` |
| **A source is** | none | a table, a view or a materialized view | a table |
| **A read shows** | every write its snapshot sees, its own transaction's included | the source as of the last refresh | values as of this statement, connections as of the last refresh, or of a Cypher write to the graph |
| **Cypher writes** | not limited by the kind of graph | refused on registered rows: write to the source table | property writes, `CREATE` and `DELETE` go to the source row; `MERGE`, label changes and relationship writes are refused |
| **Lives in** | the default graph or a named one | a named graph only | the default graph or a named one |

- **Your data is in PostgreSQL tables and should stay there:** use [topology mode](/concepts/topology-mode/).
- **The source is a view, or queries should read a point-in-time copy:** use a [mapped copy](/concepts/mapped-graph/).
- **The graph is your data model, or you are moving from Neo4j:** use a native graph, which the rest of this page describes.

Two rules decide what can share a database:

- **The default graph holds one kind.** A topology graph registers into the default graph only while that graph holds no nodes of its own, and a copy cannot register into it at all.
- **A named graph slows every graph in its database.** While one exists, even an empty one, graph queries on every graph answer through SQL rather than the graph store's fast paths. A mapped copy is always a named graph. See [The default graph or a named one](/concepts/topology-mode/#the-default-graph-or-a-named-one).

The regress suites `plexaridb_topology_default` and `plexaridb_mapped_write_guard` test the first rule.

## The two tables

```
pdb_nodes                                    -- a table, stored by pdb_graph_am
  node_id           bigint   NOT NULL        -- unique: the access method refuses a duplicate
  node_type         text     NOT NULL        -- primary label
  node_labels       text[]   NOT NULL        -- all labels
  properties        jsonb    DEFAULT '{}'
  vector_embedding  real[]                   -- always NULL: see Embeddings below
  graph_id          integer  NOT NULL DEFAULT 1   -- legacy: see Multi-graph scoping
  in_default        boolean  NOT NULL DEFAULT true
  created_at / updated_at    timestamp

pdb_edges                                    -- a view over two tables, updatable
  edge_id           bigint                   -- unique: the access method refuses a duplicate
  from_node         bigint
  to_node           bigint
  edge_type         text                     -- relationship type
  properties        jsonb                    -- '{}' when the edge has none
  weight            real                     -- 1.0 when unset
  graph_id, edge_type_id, in_default
```

Edges are **directed** and **typed**. `pdb_edges` is a view over `pdb_edges_topology`
(which node connects to which, by type) and `pdb_edge_payload` (properties and weight,
only for edges that have them); `INSERT`, `UPDATE` and `DELETE` on the view go to both.
Expansion in either direction reads the graph store's adjacency, not an index on the
table. A [projection](/concepts/projections/) is a separate, named snapshot of a
subgraph that algorithms can reuse.

### Labels

Nodes are multi-label. `node_type` holds the primary label; `node_labels` holds the full set and is what Cypher's `(n:Person)` matches against; the store and the `pdb_node_labels` table serve the lookup. A node created as `(:Person:Employee)` has both entries in `node_labels`. Edges have exactly one `edge_type`, matching Neo4j's relationship model.

### Properties

Properties are JSONB documents. Cypher property access (`p.name`, `r.since`) reads the JSONB value, and values keep JSON typing: numbers stay numbers, so `WHERE p.age > 40` behaves as you expect. A lookup by a property reads every node of the label until that property has a Cypher index, `CREATE INDEX FOR (p:Person) ON (p.email)`, which the graph store serves ([Schema commands](/cypher/writing/#schema-commands)); the tables themselves take no SQL index.

### Embeddings

A node's embedding is an optional `real[]` stored beside it, in `pdb_node_embeddings (nid, embedding)`: one row per embedded node, keyed by the node's `node_id` and deleted with the node.

It is an ordinary table in the same database. So `pdb_ann_search()` and the hybrid-retrieval functions join it to `pdb_nodes` in the query itself, under the same MVCC snapshot. That is what lets a similarity search and a graph expansion share one plan.

Two things that look like the embedding are not:

- The `vector_embedding` column on `pdb_nodes` is always NULL; writing a value to it is refused.
- In Cypher, `n.embedding` is the node's property, not this row. `cosineSimilarity(n.embedding, $q)` computes over the property, and a Cypher write never touches `pdb_node_embeddings`.

See [Vector search](/hybrid/vector-search/), including the two planner switches (off by default) that would read the stored row instead.

## SQL and Cypher interoperate, both directions

`pdb_cypher(query text, params jsonb DEFAULT NULL)` returns `SETOF jsonb`, one document per result row, keyed by your `RETURN` aliases. Always alias what you return.

**SQL writes, Cypher reads.** Rows inserted directly are immediately visible to `MATCH` — there is no import step. The one rule for raw inserts: populate `node_labels`, because that is what label matching uses.

```sql
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (953101, 'Person', ARRAY['Person'], '{"name":"Ada","age":36}'),
  (953102, 'Person', ARRAY['Person'], '{"name":"Grace","age":45}');

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, properties) VALUES
  (953101, 953101, 953102, 'KNOWS', '{"since":2019}');

SELECT * FROM pdb_cypher(
  'MATCH (a:Person)-[r:KNOWS]->(b:Person)
   RETURN a.name AS from_name, b.name AS to_name, r.since AS since'
);
--                        pdb_cypher
-- ---------------------------------------------------------
--  {"since": 2019, "to_name": "Grace", "from_name": "Ada"}
```

**Cypher writes, SQL reads.** `CREATE`, `MERGE`, and `SET` produce rows you can select, join and audit:

```sql
SELECT * FROM pdb_cypher(
  'CREATE (c:City {name: "Paris", population: 2100000}) RETURN id(c) AS city_id'
);

SELECT node_id, node_labels, properties->>'name' AS name
  FROM pdb_nodes
 WHERE node_labels @> ARRAY['City'];
```

**Unpacking Cypher results in SQL.** Because results are JSONB, standard operators turn them back into typed columns:

```sql
SELECT r->>'name' AS name, (r->>'age')::int AS age
  FROM pdb_cypher('MATCH (p:Person) RETURN p.name AS name, p.age AS age') AS r
 ORDER BY name;
--  name  | age
-- -------+-----
--  Ada   |  36
--  Grace |  45
```

This composability runs deep: a Cypher result can feed a SQL `JOIN`, and a SQL subquery can feed a Cypher traversal via `pdb_sql()` — all in one plan and one snapshot. See [Snapshot consistency](/concepts/snapshot-consistency/) for the latter direction, and [Writing data](/cypher/writing/) for the full mutation surface.

Declared constraints (`CREATE CONSTRAINT ... IS NOT NULL`, `IS :: <type>`, `IS UNIQUE`, node keys) are checked on the tables themselves, so a raw SQL `INSERT` or `UPDATE` is held to them exactly as a Cypher write is (`test/sql/plexaridb_write_constraints.sql` pins each write form). The bulk loaders, which write with triggers off, check their input before writing.

## Multi-graph scoping

One PostgreSQL database can host many isolated graphs. The catalog is the `pdb_graphs` table (`graph_id`, `graph_name`). Membership is recorded in two ways:

| Graph | Membership |
|---|---|
| The default graph, which every row starts in | A bit on the row: `pdb_nodes.in_default`, `pdb_edges.in_default`. It costs no junction row. |
| A named graph | A row in the junction tables `pdb_node_graphs (node_id, graph_id)` and `pdb_edge_scope (edge_id, graph_id)` |

Triggers on insert maintain both. A node can belong to more than one graph (`pdb_add_node_to_graph()`). That is why membership is a fact of its own rather than the legacy `graph_id` column on the row.

The active graph is a GUC, `plexaridb.current_graph` (default: `default`). Cypher reads and writes are scoped to it:

```sql
SELECT pdb_create_graph('staging');

BEGIN;
SET LOCAL plexaridb.current_graph = 'staging';
SELECT * FROM pdb_cypher('CREATE (p:Person {name: "Edsger"}) RETURN p.name AS name');
SELECT * FROM pdb_cypher('MATCH (p:Person) RETURN count(*) AS people');
-- {"people": 1}
COMMIT;

SELECT * FROM pdb_cypher('MATCH (p:Person) RETURN count(*) AS people');
-- {"people": 2}
```

Inside the transaction the count is the staging graph's one Person; after it, the
default graph's two, which the examples above created.

`SET LOCAL` scopes the switch to the transaction, which is the recommended pattern: the graph choice travels with the transaction, not the session. `pdb_drop_graph(name, cascade)` removes a graph and, with `cascade`, the nodes and edges exclusive to it.

The APOC procedures act in the same graph: the one the statement's `USE` names, or else `plexaridb.current_graph`.

- `apoc.create.*` writes there. A relationship it creates must join two nodes of that graph.
- `apoc.refactor.*` acts on, and creates in, that graph.
- The readers (`apoc.meta.*`, `apoc.search.*`, `apoc.neighbors.*` and the like) see only its members.
- `apoc.nodes.delete` removes a node from that graph only, so a node that another graph also holds stays there.

The regress suite `plexaridb_multigraph_isolation` pins each of these.

### SQL functions and graph scope

The graph functions written in SQL or PL/pgSQL work the same way. This covers measures such as `pdb_graph_density()`, `pdb_structural_similarity()` and `pdb_schema_overview()`, neighbour lists and traversals, and the `pdb_rerank` degree boost. Each one answers for the current graph, or for the graph id it is given. Each counts a relationship only when both of its nodes are visible to the caller, which is the rule the graph store applies under row security. The regress suites `plexaridb_multigraph` (two graphs, each function asked in each) and `plexaridb_rls_node_only` (a policy on `pdb_nodes` alone) pin this.

The export and report functions that take a graph id keep reading every graph when it is NULL, because narrowing a backup to one graph would lose data. These are `pdb_export_cypher`, `pdb_export_json`, `pdb_schema_report`, `pdb_property_size_audit`, `pdb_property_size_stats` and `pdb_hybrid_search`. They still drop a relationship whose node the caller cannot see.

Four kinds of function read every relationship in every graph, and they are **not row security aware**:

- the writers;
- the administration functions (expiry, membership repair, policy setup);
- the integrity checks;
- the storage reports.

A row-security policy on `pdb_nodes` does not narrow what they read, because each of them must see every row to do its job. The ones that would list relationship or node ids raise an error for a caller whose node reads row security restricts, rather than report a relationship whose node is merely hidden as dangling. These are `pdb_constraint_violations`, `pdb_ranking_dangling_edges`, `pdb_ranking_cleanup_dangling`, `pdb_reserved_key_check`, `pdb_scope_check` and `pdb_list_ttl`. Run them as a role row security does not restrict.

This scoping gives consistent answers, not confidentiality. A caller's own condition in a query can be evaluated on a relationship before the visibility check is, as with any row a policy filters. So keep secrets out of what a condition can observe, and rely on the policies on the tables themselves for confidentiality.

[Mapped Graph](/concepts/mapped-graph/) builds on the same scoping — a mapped copy is always a named graph in `pdb_graphs`, and a topology graph is one unless it is registered into the default graph.

## What PostgreSQL tables give you

Because the graph is PostgreSQL tables written through the WAL:

- Physical backups, point-in-time recovery and streaming replication cover the graph with no extra tooling. A `pg_dump` carries the graph's nodes, relationships and named graphs, not yet every table the graph uses: see [Backups](/operations/backups/#logical-backups-pg_dump).
- ACID applies. A transaction that writes three edges and a relational row commits or rolls back atomically. `TRUNCATE` of the graph's nodes or relationships cannot be rolled back, so it is refused inside a transaction ([Known Issues](/reference/known-issues/#errors-and-refusals)).
- Plain `INSERT ... SELECT` loads rows from your other tables; for millions of rows, `pdb_graph_bulk_load()` loads faster ([Migrating from Neo4j](/getting-started/neo4j-migration/#roll-your-own-bulk-load)).

## Next

- [Cypher overview](/cypher/overview/) — the query language over this model
- [Mapped Graph](/concepts/mapped-graph/) — query *existing* tables as a graph without migrating them
- [Projections](/concepts/projections/) — named, reusable snapshots of a subgraph for algorithms
