---
title: "Tutorial: Social Network"
description: Build a 10-person social network and explore it with Cypher pattern matching, BFS/DFS traversal, and shortest-path queries.
---

Build a small social network, then query it three ways: Cypher pattern matching via `pdb_cypher()`, direct SQL traversal functions, and path finding. Every statement below is copy-paste runnable with `psql`.

If you haven't installed PlexariDB yet, start with the [Quickstart](/getting-started/quickstart/).

## The Graph

Ten people arranged in layers around Alice:

- **Layer 1**: Alice (the hub)
- **Layer 2**: Bob, Charlie, Diana (Alice's direct friends)
- **Layer 3**: Eve, Frank, Grace (friends of friends)
- **Layer 4**: Henry, Ivy, Jack (3 hops from Alice)

## Setup

Batch-insert the nodes. `node_labels` is what Cypher `MATCH` uses to find nodes, so it must be set:

```sql
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (954001, 'TutSocial', ARRAY['TutSocial'], '{"name": "Alice",   "role": "engineer"}'),
  (954002, 'TutSocial', ARRAY['TutSocial'], '{"name": "Bob",     "role": "designer"}'),
  (954003, 'TutSocial', ARRAY['TutSocial'], '{"name": "Charlie", "role": "manager"}'),
  (954004, 'TutSocial', ARRAY['TutSocial'], '{"name": "Diana",   "role": "analyst"}'),
  (954005, 'TutSocial', ARRAY['TutSocial'], '{"name": "Eve",     "role": "developer"}'),
  (954006, 'TutSocial', ARRAY['TutSocial'], '{"name": "Frank",   "role": "scientist"}'),
  (954007, 'TutSocial', ARRAY['TutSocial'], '{"name": "Grace",   "role": "architect"}'),
  (954008, 'TutSocial', ARRAY['TutSocial'], '{"name": "Henry",   "role": "writer"}'),
  (954009, 'TutSocial', ARRAY['TutSocial'], '{"name": "Ivy",     "role": "artist"}'),
  (954010, 'TutSocial', ARRAY['TutSocial'], '{"name": "Jack",    "role": "teacher"}');
```

Then the friendships, layer by layer:

```sql
INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
  -- Layer 1 -> 2: Alice knows Bob, Charlie, Diana
  (954501, 954001, 954002, 'TUTSOCIAL_KNOWS'),
  (954502, 954001, 954003, 'TUTSOCIAL_KNOWS'),
  (954503, 954001, 954004, 'TUTSOCIAL_KNOWS'),
  -- Layer 2 -> 3
  (954504, 954002, 954005, 'TUTSOCIAL_KNOWS'),
  (954505, 954003, 954005, 'TUTSOCIAL_KNOWS'),
  (954506, 954003, 954006, 'TUTSOCIAL_KNOWS'),
  (954507, 954004, 954007, 'TUTSOCIAL_KNOWS'),
  -- Layer 3 -> 4
  (954508, 954005, 954008, 'TUTSOCIAL_KNOWS'),
  (954509, 954006, 954009, 'TUTSOCIAL_KNOWS'),
  (954510, 954007, 954010, 'TUTSOCIAL_KNOWS'),
  -- Cross-connections
  (954511, 954002, 954003, 'TUTSOCIAL_KNOWS'),
  (954512, 954005, 954006, 'TUTSOCIAL_KNOWS');
```

## 1. Direct Friends (Cypher)

Who does Alice know directly?

```sql
SELECT * FROM pdb_cypher('MATCH (a:TutSocial {name: "Alice"})-[:TUTSOCIAL_KNOWS]->(f) RETURN f.name AS friend ORDER BY friend');
```

```
      pdb_cypher
-----------------------
 {"friend": "Bob"}
 {"friend": "Charlie"}
 {"friend": "Diana"}
(3 rows)
```

`pdb_cypher()` returns one JSONB row per result. Note the quoting convention: the Cypher query is a single-quoted SQL string, and Cypher string literals inside it use double quotes.

The same 1-hop lookup is available as a plain SQL function:

```sql
SELECT * FROM pdb_neighbors(954001, 'out');
```

```
 node_id
---------
  954002
  954003
  954004
(3 rows)
```

Direction is `'out'`, `'in'`, or `'both'`.

## 2. BFS: Expanding the Frontier

Breadth-first search explores layer by layer. Watch the frontier grow as max depth increases (direction values here are `'outgoing'`, `'incoming'`, `'both'`):

```sql
SELECT * FROM pdb_bfs_traversal(954001, 1, 'outgoing');
SELECT * FROM pdb_bfs_traversal(954001, 2, 'outgoing');
SELECT * FROM pdb_bfs_traversal(954001, 3, 'outgoing');
```

```
       pdb_bfs_traversal
-------------------------------
 {954001,954002,954003,954004}

                 pdb_bfs_traversal
----------------------------------------------------
 {954001,954002,954003,954004,954005,954006,954007}

                            pdb_bfs_traversal
-------------------------------------------------------------------------
 {954001,954002,954003,954004,954005,954006,954007,954008,954009,954010}
```

Depth 1 is Alice plus her direct friends, depth 2 adds friends-of-friends, depth 3 reaches everyone.

## 3. DFS: Deep First

Depth-first search follows one branch to its end before backtracking:

```sql
SELECT * FROM pdb_dfs_traversal(954001, 3);
```

```
                            pdb_dfs_traversal
-------------------------------------------------------------------------
 {954001,954002,954003,954004,954007,954010,954005,954006,954009,954008}
(1 row)
```

Compare the ordering against BFS: after Diana (954004), DFS dives to Grace (954007) and Jack (954010) before returning to Eve (954005). BFS would have visited all of layer 2 first.

## 4. Variable-Length Patterns

The Cypher equivalent of a bounded BFS — everyone within 2 hops of Alice:

```sql
SELECT * FROM pdb_cypher('MATCH (a:TutSocial {name: "Alice"})-[:TUTSOCIAL_KNOWS*1..2]->(fof) RETURN DISTINCT fof.name AS name ORDER BY name');
```

```
     pdb_cypher
---------------------
 {"name": "Bob"}
 {"name": "Charlie"}
 {"name": "Diana"}
 {"name": "Eve"}
 {"name": "Frank"}
 {"name": "Grace"}
(6 rows)
```

See [Querying with Cypher](/cypher/querying/) for the full pattern syntax.

## 5. Shortest Path

How does Alice reach Ivy?

```sql
SELECT * FROM pdb_find_shortest_path(954001, 954009);
```

```
    pdb_find_shortest_path
-------------------------------
 {954001,954003,954006,954009}
(1 row)
```

Alice → Charlie → Frank → Ivy, 3 hops. The Cypher version returns the path with names by mapping over `nodes(p)`:

```sql
SELECT * FROM pdb_cypher('MATCH p = (a:TutSocial {name: "Alice"})-[:TUTSOCIAL_KNOWS*..3]->(t:TutSocial {name: "Ivy"}) RETURN [n IN nodes(p) | n.name] AS route');
```

```
                   pdb_cypher
-------------------------------------------------
 {"route": ["Alice", "Charlie", "Frank", "Ivy"]}
(1 row)
```

For *weighted* shortest paths (distances, costs), see the [Route Planning tutorial](/tutorials/route-planning/).

## 6. Who Are the Connectors?

Aggregate over undirected matches to count each person's connections:

```sql
SELECT * FROM pdb_cypher('MATCH (p:TutSocial)-[:TUTSOCIAL_KNOWS]-(other) RETURN p.name AS person, count(other) AS connections ORDER BY connections DESC, person LIMIT 3');
```

```
               pdb_cypher
-----------------------------------------
 {"person": "Charlie", "connections": 4}
 {"person": "Eve", "connections": 4}
 {"person": "Alice", "connections": 3}
(3 rows)
```

Charlie and Eve bridge more of the network than the nominal hub Alice — a hint of what centrality algorithms formalize in the [Network Analysis tutorial](/tutorials/network-analysis/).

## 7. The Same Network in Your Own Tables

When the people and friendships already live in tables of your own,
[topology mode](/concepts/topology-mode/) registers them as a graph without
copying a value: the store keeps the connections, and every property is read from
your table. Put the same network in two tables:

```sql
CREATE SCHEMA tut_social;
CREATE TABLE tut_social.people (person_id bigint PRIMARY KEY, name text NOT NULL, role text);
CREATE TABLE tut_social.knows (
  from_id bigint NOT NULL REFERENCES tut_social.people,
  to_id   bigint NOT NULL REFERENCES tut_social.people
);
INSERT INTO tut_social.people
SELECT node_id, properties->>'name', properties->>'role' FROM pdb_nodes WHERE node_type = 'TutSocial';
INSERT INTO tut_social.knows
SELECT from_node, to_node FROM pdb_edges WHERE edge_type = 'TUTSOCIAL_KNOWS';
```

Register them in a graph of their own, with the friendship table as the relationships.

A named graph has a cost while it exists: it closes the graph store's fast paths for the whole database. Queries on every graph answer through SQL until the cleanup below drops it ([Topology mode](/concepts/topology-mode/#the-default-graph-or-a-named-one)).

```sql
SELECT * FROM pdb_mapped_graph_create_topology('tut_social_live', 'tut_social.people',
       ARRAY['person_id'], NULL, ARRAY['person_id', 'name', 'role']);
SELECT pdb_mapped_graph_add_join_table('tut_social_live', 'tut_social.knows',
       ARRAY['from_id'], 'tut_social.people', ARRAY['to_id'], 'tut_social.people', 'KNOWS');
SELECT pdb_graph_store_build();
```

Query it with `plexaridb.current_graph` naming the graph:

```sql
SET plexaridb.current_graph = 'tut_social_live';
SELECT * FROM pdb_cypher('MATCH (:People {name: "Alice"})-[:KNOWS*1..2]->(p)
                          RETURN DISTINCT p.name AS name ORDER BY name');
-- {"name": "Bob"}
-- {"name": "Charlie"}
-- {"name": "Diana"}
-- {"name": "Eve"}
-- {"name": "Frank"}
-- {"name": "Grace"}
```

A change to the table is what the next query reads, with no refresh:

```sql
UPDATE tut_social.people SET role = 'staff engineer' WHERE name = 'Alice';
SELECT * FROM pdb_cypher('MATCH (p:People {name: "Alice"}) RETURN p.role AS role');
-- {"role": "staff engineer"}
RESET plexaridb.current_graph;
```

## Cleanup

Remove only this tutorial's data (scoped by label), and the tables and graph of
step 7:

<!-- example: cleanup -->
```sql
SELECT * FROM pdb_cypher('MATCH (n:TutSocial) DETACH DELETE n');
SELECT pdb_mapped_graph_drop('tut_social_live');
DROP SCHEMA tut_social CASCADE;
```

```
                                                                                        pdb_cypher
---------------------------------------------------------------------------------------------------------------------------
 {"labels_added": 0, "nodes_created": 0, "nodes_deleted": 10, "labels_removed": 0, "properties_set": 0, "_mutation_stats": true, "relationships_created": 0, "relationships_deleted": 12}
(1 row)
```

## Next Steps

- [Route Planning](/tutorials/route-planning/) — weighted paths with Dijkstra and k-shortest-paths
- [Community Detection](/tutorials/community-detection/) — find clusters in a network
- [Cypher Querying](/cypher/querying/) — full MATCH/WHERE/RETURN reference
- [Core Function Reference](/reference/core/) — all node, edge, and traversal functions
