---
title: Quickstart
description: Create a graph with Cypher, query it, and run graph algorithms, all from psql.
---

This walkthrough builds a small social graph with Cypher, queries it, and runs two graph algorithms. Everything happens in `psql`: the graph is stored inside PostgreSQL, so there is no second server to run.

The graph it builds is a **native graph**: its nodes and relationships are written into PlexariDB. If your data is already in PostgreSQL tables and should stay there, start with [Topology mode](/concepts/topology-mode/) instead. [Which graph to use](/concepts/graph-model/#which-graph-to-use) compares the three kinds.

It assumes a server with PlexariDB installed, as in [Installation](/getting-started/installation/). Work in a database made for this page, so that nothing here touches a graph of yours and cleaning up is dropping it. In `psql`, as a superuser:

```text
CREATE DATABASE graph_quickstart;
ALTER DATABASE graph_quickstart SET search_path = plexaridb, public;
\c graph_quickstart
CREATE EXTENSION plexaridb;
```

Every statement in steps 1 to 5 runs on each test run of the docs, starting from an empty database, and the Cypher results shown as `--` comments are checked. In a database that already holds nodes, the node ids and the PageRank scores differ.

## 1. Check the install

```sql
SELECT pdb_version();
```

```
 pdb_version
-------------
 0.3.0
```

If this says `function pdb_version() does not exist`, the database's `search_path` does not include the `plexaridb` schema: see [Set up a database](/getting-started/installation/#set-up-a-database).

## 2. Create a graph with Cypher

`pdb_cypher(query text, params jsonb)` is the Cypher entry point. It returns `SETOF jsonb`: one JSON object per result row, keyed by the `RETURN` aliases. Cypher string literals can use double quotes, which keeps SQL quoting simple.

Create four people. A write with no `RETURN` returns one row of counters, as Neo4j's result summary does (shown here, and below, as the comment under each statement):

```sql
SELECT * FROM pdb_cypher('
  CREATE (alice:Person {name: "Alice", city: "Berlin"}),
         (bob:Person   {name: "Bob",   city: "Berlin"}),
         (carol:Person {name: "Carol", city: "Lisbon"}),
         (dave:Person  {name: "Dave",  city: "Lisbon"})
');
-- {"labels_added": 4, "nodes_created": 4, "nodes_deleted": 0, "labels_removed": 0, "properties_set": 8, "_mutation_stats": true, "relationships_created": 0, "relationships_deleted": 0}
```

Then connect them:

```sql
SELECT * FROM pdb_cypher('
  MATCH (alice:Person {name: "Alice"}), (bob:Person {name: "Bob"}),
        (carol:Person {name: "Carol"}), (dave:Person {name: "Dave"})
  CREATE (alice)-[:KNOWS {since: 2019}]->(bob),
         (alice)-[:KNOWS {since: 2021}]->(carol),
         (bob)-[:KNOWS {since: 2020}]->(carol),
         (carol)-[:KNOWS {since: 2024}]->(dave)
');
-- {"labels_added": 0, "nodes_created": 0, "nodes_deleted": 0, "labels_removed": 0, "properties_set": 4, "_mutation_stats": true, "relationships_created": 4, "relationships_deleted": 0}
```

## 3. Query with pattern matching

Who does Alice know directly?

```sql
SELECT * FROM pdb_cypher('
  MATCH (a:Person {name: "Alice"})-[:KNOWS]->(friend)
  RETURN friend.name AS friend, friend.city AS city
  ORDER BY friend
');
-- {"city": "Berlin", "friend": "Bob"}
-- {"city": "Lisbon", "friend": "Carol"}
```

Variable-length paths work as in Neo4j. Everyone within two hops:

```sql
SELECT * FROM pdb_cypher('
  MATCH (a:Person {name: "Alice"})-[:KNOWS*1..2]->(p)
  RETURN DISTINCT p.name AS name
  ORDER BY name
');
-- {"name": "Bob"}
-- {"name": "Carol"}
-- {"name": "Dave"}
```

Parameters are passed as the second argument, as JSONB:

```sql
SELECT * FROM pdb_cypher(
  'MATCH (p:Person) WHERE p.city = $city RETURN p.name AS name ORDER BY name',
  '{"city": "Lisbon"}'
);
-- {"name": "Carol"}
-- {"name": "Dave"}
```

On a real dataset, index the properties you look nodes up by, as in Neo4j:
`MATCH (p:Person {id: $id})` reads every `Person` until `p.id` has an index. Declare one with
`CREATE INDEX FOR (p:Person) ON (p.id)` or a uniqueness constraint; see
[Schema commands](/cypher/writing/#schema-commands).

## 4. Read it with SQL

The graph is held in PostgreSQL tables, `pdb_nodes` and `pdb_edges`, stored by PlexariDB's own table access method. Plain SQL reads them and joins them to your other tables, and physical backups and replication cover them. `pg_dump` carries the graph's nodes, relationships and named graphs, not yet every table the graph uses: [Backups](/operations/backups/#logical-backups-pg_dump) says what it leaves out.

The four people, read with SQL:

```sql
SELECT node_id, node_type, properties FROM pdb_nodes ORDER BY node_id;
```

```
 node_id | node_type |             properties
---------+-----------+-------------------------------------
       1 | Person    | {"city": "Berlin", "name": "Alice"}
       2 | Person    | {"city": "Berlin", "name": "Bob"}
       3 | Person    | {"city": "Lisbon", "name": "Carol"}
       4 | Person    | {"city": "Lisbon", "name": "Dave"}
```

Because the graph lives inside PostgreSQL, Cypher, vector search, full-text search and SQL in one statement all read the same MVCC snapshot. See [Snapshot consistency](/concepts/snapshot-consistency/).

## 5. Run graph algorithms

The core extension ships %%code.algorithmsApprox%% graph algorithms as ordinary SQL functions. Most of them read the [graph store](/operations/graph-store/), where the graph's nodes and relationships are kept as adjacency lists (CSR, compressed sparse row). With the library preloaded, a background worker (the janitor) rebuilds the store shortly after writes commit. An algorithm run before that still answers from the current data. After a bulk load, build it at once:

```sql
SELECT pdb_graph_store_build();
```

PageRank is a set-returning function, so you can join its output straight back to node properties. Called with no arguments it returns the 10 highest-ranked nodes; `pdb_pagerank(top_k => 100)` returns more:

```sql
SELECT n.properties->>'name' AS name,
       round(p.pagerank_score::numeric, 4) AS score
FROM pdb_pagerank() p
JOIN pdb_nodes n ON n.node_id = p.node_id
ORDER BY p.pagerank_score DESC;
```

```
 name  | score
-------+--------
 Dave  | 0.4861
 Carol | 0.3954
 Bob   | 0.2138
 Alice | 0.1500
```

Dave ranks highest: Carol collects rank from both Alice and Bob, and passes all of it to her only outgoing neighbor.

Shortest path between two nodes, resolving the endpoints with subqueries:

```sql
SELECT pdb_find_shortest_path(
  (SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'Alice'),
  (SELECT node_id FROM pdb_nodes WHERE properties->>'name' = 'Dave')
);
```

```
 pdb_find_shortest_path
------------------------
 {1,3,4}
```

Alice → Carol → Dave, skipping the longer route through Bob.

## 6. Clean up

The examples in [Projections](/concepts/projections/) and [Tuning](/performance/tuning/) run on this graph, so keep the database if you want to try those. When you are done, drop it, with everything in it:

```text
\c postgres
DROP DATABASE graph_quickstart;
```

## Where to go next

- [Cypher overview](/cypher/overview/) — supported clauses, functions, and PlexariDB extensions.
- [Graph model](/concepts/graph-model/) — nodes, edges, labels, properties, and multi-graph support.
- [Mapped Graph](/concepts/mapped-graph/) — register your existing tables and foreign keys as a graph, without moving the data.
- [Hybrid search](/hybrid/hybrid-search/) — combine graph, vector, and full-text signals in one query plan.
- [Social network tutorial](/tutorials/social-network/) — a longer, end-to-end build.
- [Migrating from Neo4j](/getting-started/neo4j-migration/) — keep your drivers and Cypher.
