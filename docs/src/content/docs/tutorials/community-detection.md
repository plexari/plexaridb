---
title: "Tutorial: Community Detection"
description: Find clusters in a graph with Leiden, Louvain, and label propagation, and score the result with modularity.
---

Community detection finds groups of nodes that are densely connected internally and sparsely connected to the rest of the graph. We'll build a miniature version of the classic karate-club split — two tight friend groups joined by a single acquaintance — and watch three algorithms recover it.

## The Graph

Eight members, two 4-person cliques, one bridge edge:

- **Group A**: Mr. Hi, Ana, Ben, Cleo — all friends with each other (6 edges)
- **Group B**: Officer, Dev, Elle, Finn — all friends with each other (6 edges)
- **Bridge**: Cleo and Officer are acquaintances (1 edge)

## Setup

```sql
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (957001, 'TutCommMember', ARRAY['TutCommMember'], '{"name": "Mr. Hi"}'),
  (957002, 'TutCommMember', ARRAY['TutCommMember'], '{"name": "Ana"}'),
  (957003, 'TutCommMember', ARRAY['TutCommMember'], '{"name": "Ben"}'),
  (957004, 'TutCommMember', ARRAY['TutCommMember'], '{"name": "Cleo"}'),
  (957005, 'TutCommMember', ARRAY['TutCommMember'], '{"name": "Officer"}'),
  (957006, 'TutCommMember', ARRAY['TutCommMember'], '{"name": "Dev"}'),
  (957007, 'TutCommMember', ARRAY['TutCommMember'], '{"name": "Elle"}'),
  (957008, 'TutCommMember', ARRAY['TutCommMember'], '{"name": "Finn"}');

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
  -- Group A clique
  (957501, 957001, 957002, 'TUTCOMM_FRIEND'),
  (957502, 957001, 957003, 'TUTCOMM_FRIEND'),
  (957503, 957001, 957004, 'TUTCOMM_FRIEND'),
  (957504, 957002, 957003, 'TUTCOMM_FRIEND'),
  (957505, 957002, 957004, 'TUTCOMM_FRIEND'),
  (957506, 957003, 957004, 'TUTCOMM_FRIEND'),
  -- Group B clique
  (957507, 957005, 957006, 'TUTCOMM_FRIEND'),
  (957508, 957005, 957007, 'TUTCOMM_FRIEND'),
  (957509, 957005, 957008, 'TUTCOMM_FRIEND'),
  (957510, 957006, 957007, 'TUTCOMM_FRIEND'),
  (957511, 957006, 957008, 'TUTCOMM_FRIEND'),
  (957512, 957007, 957008, 'TUTCOMM_FRIEND'),
  -- The bridge
  (957513, 957004, 957005, 'TUTCOMM_ACQUAINTANCE');
```

## 1. Leiden

The highest-quality method. Pass the node IDs to scope the run to this dataset, and join `pdb_nodes` to show names. The defaults are `gamma = 1.0`, `theta = 0.01` and `max_iterations = 10`:

```sql
SELECT l.node_id, n.properties->>'name' AS name, l.community_id
FROM pdb_leiden_communities(ARRAY[957001,957002,957003,957004,957005,957006,957007,957008]::bigint[]) l
JOIN pdb_nodes n ON n.node_id = l.node_id
ORDER BY l.community_id, l.node_id;
```

```
 node_id |  name   | community_id
---------+---------+--------------
  957001 | Mr. Hi  |            0
  957002 | Ana     |            0
  957003 | Ben     |            0
  957004 | Cleo    |            0
  957005 | Officer |            1
  957006 | Dev     |            1
  957007 | Elle    |            1
  957008 | Finn    |            1
(8 rows)
```

Both groups recovered exactly. The function also returns a `modularity` column (0.423 here) scoring the partition quality.

## 2. The Resolution Parameter

`gamma` controls granularity. Low values merge, high values split:

```sql
-- gamma = 0.2: still finds the two natural groups
SELECT community_id, count(*) AS members
FROM pdb_leiden_communities(ARRAY[957001,957002,957003,957004,957005,957006,957007,957008]::bigint[], 0.2)
GROUP BY community_id ORDER BY community_id;
```

```
 community_id | members
--------------+---------
            0 |       4
            1 |       4
(2 rows)
```

```sql
-- gamma = 4.0: too aggressive, shatters into singletons
SELECT community_id, count(*) AS members
FROM pdb_leiden_communities(ARRAY[957001,957002,957003,957004,957005,957006,957007,957008]::bigint[], 4.0)
GROUP BY community_id ORDER BY community_id;
```

```
 community_id | members
--------------+---------
            0 |       1
            1 |       1
            2 |       1
            3 |       1
            4 |       1
            5 |       1
            6 |       1
            7 |       1
(8 rows)
```

In practice: start at `1.0`, then sweep up or down until community sizes match what your domain expects.

## 3. Louvain

Leiden's faster predecessor. Same calling convention (second parameter is resolution):

```sql
SELECT * FROM pdb_louvain_communities(ARRAY[957001,957002,957003,957004,957005,957006,957007,957008]::bigint[])
ORDER BY node_id;
```

```
 node_id | community_id | modularity
---------+--------------+------------
  957001 |            0 | 0.42307693
  957002 |            0 | 0.42307693
  957003 |            0 | 0.42307693
  957004 |            0 | 0.42307693
  957005 |            1 | 0.42307693
  957006 |            1 | 0.42307693
  957007 |            1 | 0.42307693
  957008 |            1 | 0.42307693
(8 rows)
```

On a graph this clean it agrees with Leiden. On larger graphs, Louvain can produce badly-connected communities that Leiden's refinement phase fixes.

## 4. Label Propagation

The fastest option: every node repeatedly adopts the most common label among its neighbors. The third argument seeds the RNG for reproducible runs:

```sql
SELECT * FROM pdb_label_propagation_communities(ARRAY[957001,957002,957003,957004,957005,957006,957007,957008], 10, 42)
ORDER BY node_id;
```

```
 node_id | community_id
---------+--------------
  957001 |            0
  957002 |            0
  957003 |            0
  957004 |            0
  957005 |            6
  957006 |            6
  957007 |            6
  957008 |            6
(8 rows)
```

Same two groups. Community IDs are arbitrary: here `0` and `6`.

## 5. Scoring Partitions with Modularity

`pdb_modularity(node_ids, community_ids)` scores any assignment you hand it — useful for comparing a detected partition against alternatives:

```sql
SELECT round(pdb_modularity(ARRAY[957001,957002,957003,957004,957005,957006,957007,957008],
                            ARRAY[0,0,0,0,1,1,1,1])::numeric, 4) AS two_communities,
       round(pdb_modularity(ARRAY[957001,957002,957003,957004,957005,957006,957007,957008],
                            ARRAY[0,0,0,0,0,0,0,0])::numeric, 4) AS one_community;
```

```
 two_communities | one_community
-----------------+---------------
          0.4231 |        0.0000
(1 row)
```

The natural split scores well above the trivial single-community assignment (which always scores 0).

## Choosing an Algorithm

| Algorithm | Function | Speed | Quality |
|-----------|----------|-------|---------|
| Leiden | `pdb_leiden_communities` | Medium | Highest — guaranteed well-connected communities |
| Louvain | `pdb_louvain_communities` | Fast | Good |
| Label propagation | `pdb_label_propagation_communities` | Fastest | Approximate, seed-dependent |

For large graphs, `pdb_leiden_communities` also accepts a projection name instead of a node array, running against a pre-built in-memory CSR — see [Graph Scaling](/tutorials/graph-scaling/).

## Cleanup

```sql
DELETE FROM pdb_edges WHERE edge_type IN ('TUTCOMM_FRIEND', 'TUTCOMM_ACQUAINTANCE');
DELETE FROM pdb_nodes WHERE node_type = 'TutCommMember';
```

```
DELETE 13
DELETE 8
```

## Next Steps

- [Network Analysis](/tutorials/network-analysis/) — find the bridge nodes that connect communities
- [Graph Scaling](/tutorials/graph-scaling/) — community detection on projections
- [Projections](/concepts/projections/) — how in-memory CSR projections work
- [Core Function Reference](/reference/core/) — all community functions
