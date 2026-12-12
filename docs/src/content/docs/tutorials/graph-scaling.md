---
title: "Tutorial: Scaling Graph Workloads"
description: Bulk-load a 10,000-node graph in one call, then run PageRank, connected components and community detection on a projection.
---

Row-at-a-time inserts are fine for thousands of nodes. Past that, two tools help: **bulk loading** (one call that loads nodes and relationships from any SQL query) and **projections** (frozen, named copies of a subgraph that algorithms read from memory). This tutorial builds a 10,000-node follower graph and uses both. Turn on `\timing` in `psql` to see what each step costs on your machine.

## 1. Bulk Loading

`pdb_graph_bulk_load` takes SQL queries as its source — staging tables, foreign tables, or plain `generate_series`. It reads their columns by name; an optional column a query leaves out, or returns as NULL, takes its default:

| Query | Required | Optional | Notes |
|---|---|---|---|
| nodes | `node_id` | `node_labels, node_type, properties, vector_embedding` | a non-NULL `vector_embedding` is stored in `pdb_node_embeddings` |
| edges | `from_node, to_node, edge_type` | `edge_id, properties, weight` | a missing `edge_id` is assigned, missing `properties` are empty, a missing `weight` is 1 |

Generate 10,000 users where everyone follows three others — two pseudo-random targets plus one of the first 97 users (creating deliberate hubs):

```sql
SELECT pdb_graph_bulk_load(
    nodes_query := 'SELECT 960000 + i AS node_id,
                           ARRAY[''TutScale'']::text[] AS node_labels,
                           ''TutScale''::text AS node_type,
                           jsonb_build_object(''handle'', ''user_'' || i) AS properties,
                           NULL::real[] AS vector_embedding
                    FROM generate_series(1, 10000) AS i',
    edges_query := 'SELECT 960000 + i AS from_node,
                           960000 + 1 + ((i * 7 + 13) % 10000) AS to_node,
                           ''TUTSCALE_FOLLOWS''::text AS edge_type,
                           NULL::bigint AS edge_id,
                           ''{}''::jsonb AS properties,
                           1.0::real AS weight
                    FROM generate_series(1, 10000) AS i
                    UNION ALL
                    SELECT 960000 + i, 960000 + 1 + ((i * 13 + 101) % 10000), ''TUTSCALE_FOLLOWS'', NULL, ''{}''::jsonb, 1.0
                    FROM generate_series(1, 10000) AS i
                    UNION ALL
                    SELECT 960000 + i, 960000 + 1 + (i % 97), ''TUTSCALE_FOLLOWS'', NULL, ''{}''::jsonb, 1.0
                    FROM generate_series(1, 10000) AS i'
) AS result;
```

```
                                                                                     result
---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------
 {"mode": "append", "graph_id": 1, "elapsed_ms": 1851.8, "graph_name": "default", "csr_rebuilt": true, "edges_loaded": 30000, "nodes_loaded": 10000}
(1 row)
```

`csr_rebuilt: true` means the load also rebuilt the [graph store](/operations/graph-store/), so the algorithms see the new data at once. `elapsed_ms` will differ on your machine.

The default mode is `append`. `mode := 'replace'` wipes the target graph first — don't use it on a shared database.

## 2. Build an In-Memory Projection

A projection copies a subgraph, chosen by label and relationship type, into a compressed sparse row (CSR) structure: each node's neighbours in one array. It is stored as a file, shared by every session of the database, and survives a restart:

```sql
SELECT pdb_mem_project('tutscale_proj', '{"node_types": "TutScale", "edge_types": "TUTSCALE_FOLLOWS"}'::jsonb);
```

```
                                                            pdb_mem_project
---------------------------------------------------------------------------------------------------------------------------------------
 {"format": "CSR", "memory_mb": 0.92, "edge_count": 30000, "node_count": 10000, "projection": "tutscale_proj", "memory_bytes": 962560}
(1 row)
```

The whole graph takes under 1 MB. `pdb_mem_project_stats` adds degree distribution — note `max_in_degree: 106`, our deliberate hubs:

```sql
SELECT pdb_mem_project_stats('tutscale_proj');
```

```
 {"format": "CSR", "memory_mb": 0.92, "edge_count": 30000, "node_count": 10000, "projection": "tutscale_proj",
  "has_reverse": true, "memory_bytes": 962560, "avg_in_degree": 3.00, "max_in_degree": 106,
  "avg_out_degree": 3.00, "max_out_degree": 3}
```

See [Projections](/concepts/projections/) for the architecture. `pdb_mem_project_list()` shows everything currently projected.

## 3. Algorithms on the Projection

PageRank over 10K nodes / 30K edges:

```sql
SELECT p.node_id, n.properties->>'handle' AS handle, round(p.score::numeric, 6) AS pagerank
FROM pdb_mem_project_pagerank('tutscale_proj') p
JOIN pdb_nodes n ON n.node_id = p.node_id
ORDER BY p.score DESC, p.node_id LIMIT 5;
```

```
 node_id | handle | pagerank
---------+--------+----------
  960008 | user_8 | 0.001592
  960006 | user_6 | 0.001592
  960005 | user_5 | 0.001592
  960007 | user_7 | 0.001592
  960002 | user_2 | 0.001592
(5 rows)
```

The hub users come first. Connected components and triangle counting:

```sql
SELECT count(DISTINCT component_id) AS components FROM pdb_mem_project_wcc('tutscale_proj');
-- components: 1

SELECT pdb_mem_project_triangle_count('tutscale_proj') AS triangles;
-- triangles: 228
```

Point-to-point shortest path (the function returns all settled nodes; filter for the target):

```sql
SELECT node_id, distance
FROM pdb_mem_project_dijkstra('tutscale_proj', 965000, 960042)
WHERE node_id = 960042;
```

```
 node_id | distance
---------+----------
  960042 |        4
(1 row)
```

Any user reaches any other in a handful of hops — small-world structure from just 3 follows per user.

## 4. Running Leiden on a projection

`pdb_projection_create` builds the same kind of projection as `pdb_mem_project` and returns its node count; `pdb_projection_list()` shows every projection with its size on disk:

```sql
SELECT pdb_projection_create('tutscale_store', '{"node_types": "TutScale", "edge_types": "TUTSCALE_FOLLOWS"}'::jsonb) AS node_count;
-- node_count: 10000

SELECT name, node_count, edge_count, pg_size_pretty(file_size_bytes) AS on_disk
FROM pdb_projection_list() WHERE name = 'tutscale_store';
```

```
      name      | node_count | edge_count | on_disk
----------------+------------+------------+---------
 tutscale_store |      10000 |      30000 | 940 kB
(1 row)
```

Algorithms that accept a projection name read it directly. Compare community detection on the projection with the same call given the node ids, which reads the graph store's whole adjacency:

```sql
-- Via the projection store
SELECT count(DISTINCT community_id) AS communities FROM pdb_leiden_communities('tutscale_store');
-- communities: 24   (varies between runs)

-- Via a node-ID array
SELECT count(DISTINCT community_id) AS communities
FROM pdb_leiden_communities((SELECT array_agg(node_id) FROM pdb_nodes WHERE node_type = 'TutScale'));
-- communities: 31   (varies between runs)
```

With `\timing` on, compare the two. Don't read anything into the differing community counts: Leiden is seeded randomly, and this pseudo-random follower graph has no real community structure, so the partition (and its size) varies between runs and between the two execution paths. On a graph with genuine clusters — like the [Community Detection tutorial](/tutorials/community-detection/)'s — both paths recover the same communities.

## 5. Projections Are Snapshots

A projection is built once and does not track subsequent writes. Add three more users with the array-based loaders, which upsert and are handy for smaller programmatic batches:

```sql
SELECT pdb_batch_create_nodes(
    ARRAY[970001, 970002, 970003]::bigint[],
    ARRAY['TutScale','TutScale','TutScale'],
    ARRAY['{"handle": "extra_1"}','{"handle": "extra_2"}','{"handle": "extra_3"}']::jsonb[]) AS created;
-- created: 3

SELECT pdb_batch_create_edges(
    ARRAY[970001, 970002]::bigint[],
    ARRAY[970002, 970003]::bigint[],
    ARRAY['TUTSCALE_FOLLOWS','TUTSCALE_FOLLOWS'],
    ARRAY['{}','{}']::jsonb[]) AS created;
-- created: 2
```

The new users are not in the projection built in step 2:

```sql
SELECT pdb_mem_project_stats('tutscale_proj')->>'node_count' AS projected_nodes;
-- 10000   (the graph now has 10003 TutScale nodes)
```

Re-running `pdb_mem_project` (or `pdb_projection_create`) with the same name rebuilds it:

```sql
SELECT pdb_mem_project('tutscale_proj', '{"node_types": "TutScale", "edge_types": "TUTSCALE_FOLLOWS"}'::jsonb)->>'node_count' AS projected_nodes;
-- 10003
```

The pattern: load or change the data first, rebuild the projections after, then run the analytics. Ordinary Cypher queries (`MATCH`, point lookups, short traversals) never need a projection: they read the current graph under the statement's snapshot. See [Performance Tuning](/performance/tuning/) for when each engine path pays off.

## Cleanup

```sql
SELECT pdb_mem_project_drop('tutscale_proj') AS mem_dropped,
       pdb_projection_drop('tutscale_store') AS store_dropped;
DELETE FROM pdb_edges WHERE edge_type = 'TUTSCALE_FOLLOWS';
DELETE FROM pdb_nodes WHERE node_type = 'TutScale';
```

```
 mem_dropped | store_dropped
-------------+---------------
 t           | t

DELETE 30002
DELETE 10003
```

## Next Steps

- [Projections](/concepts/projections/) — CSR format, memory layout, invalidation
- [Performance Tuning](/performance/tuning/) — indexes, planner behavior, GUCs
- [Network Analysis](/tutorials/network-analysis/) — the algorithms, explained on a small graph
- [Core Function Reference](/reference/core/) — all projection and bulk-load functions
