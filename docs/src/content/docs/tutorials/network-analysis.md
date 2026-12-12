---
title: "Tutorial: Network Analysis"
description: Find influential nodes and single points of failure with degree, betweenness, harmonic centrality, PageRank, and articulation-point analysis.
---

Centrality measures answer "which nodes matter?" — but each one defines "matter" differently. We'll analyze a corporate communication network and see how degree, betweenness, harmonic centrality, and PageRank rank the same people differently, then find the network's structural weak points.

## The Graph

A 10-person org. The VP of Engineering connects leadership (CEO, CTO) to three team leads; each lead manages engineers; two cross-team collaboration links connect engineers directly.

```
CEO -- CTO          Alice -- Charlie  (cross-team)
  \   /             Bob   -- Diana    (cross-team)
   VP Engineering
   /      |      \
Backend  Frontend  Data
 Lead     Lead     Lead
 /  \       |       |
Alice Bob  Charlie  Diana
```

## Setup

```sql
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (958001, 'TutNet', ARRAY['TutNet'], '{"name": "CEO",            "level": "exec"}'),
  (958002, 'TutNet', ARRAY['TutNet'], '{"name": "CTO",            "level": "exec"}'),
  (958003, 'TutNet', ARRAY['TutNet'], '{"name": "VP Engineering", "level": "vp"}'),
  (958004, 'TutNet', ARRAY['TutNet'], '{"name": "Backend Lead",   "level": "lead"}'),
  (958005, 'TutNet', ARRAY['TutNet'], '{"name": "Frontend Lead",  "level": "lead"}'),
  (958006, 'TutNet', ARRAY['TutNet'], '{"name": "Data Lead",      "level": "lead"}'),
  (958007, 'TutNet', ARRAY['TutNet'], '{"name": "Alice",          "level": "eng"}'),
  (958008, 'TutNet', ARRAY['TutNet'], '{"name": "Bob",            "level": "eng"}'),
  (958009, 'TutNet', ARRAY['TutNet'], '{"name": "Charlie",        "level": "eng"}'),
  (958010, 'TutNet', ARRAY['TutNet'], '{"name": "Diana",          "level": "eng"}');

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type) VALUES
  (958501, 958001, 958002, 'TUTNET_COMM'),
  (958502, 958001, 958003, 'TUTNET_COMM'),
  (958503, 958002, 958003, 'TUTNET_COMM'),
  (958504, 958003, 958004, 'TUTNET_COMM'),
  (958505, 958003, 958005, 'TUTNET_COMM'),
  (958506, 958003, 958006, 'TUTNET_COMM'),
  (958507, 958004, 958007, 'TUTNET_COMM'),
  (958508, 958004, 958008, 'TUTNET_COMM'),
  (958509, 958005, 958009, 'TUTNET_COMM'),
  (958510, 958006, 958010, 'TUTNET_COMM'),
  (958511, 958007, 958009, 'TUTNET_COMM'),   -- Alice <-> Charlie
  (958512, 958008, 958010, 'TUTNET_COMM');   -- Bob <-> Diana
```

## 1. Degree Centrality: Raw Connectivity

Who has the most direct connections? `pdb_degree_centrality` ranks the whole database, so filter to this tutorial's ID range:

```sql
SELECT d.node_id, n.properties->>'name' AS name, d.degree_score
FROM pdb_degree_centrality('both', 100) d
JOIN pdb_nodes n ON n.node_id = d.node_id
WHERE d.node_id BETWEEN 958001 AND 958999
ORDER BY d.degree_score DESC, d.node_id LIMIT 5;
```

```
 node_id |      name      | degree_score
---------+----------------+--------------
  958003 | VP Engineering |            5
  958004 | Backend Lead   |            3
  958001 | CEO            |            2
  958002 | CTO            |            2
  958005 | Frontend Lead  |            2
(5 rows)
```

## 2. Betweenness Centrality: The Gatekeepers

Betweenness counts how many shortest paths run *through* a node. It reads the [graph store](/operations/graph-store/), which the janitor rebuilds shortly after writes; to have it now, after loading data, build it yourself:

```sql
SELECT pdb_graph_store_build();
```

```sql
SELECT b.node_id, n.properties->>'name' AS name, round(b.centrality_score::numeric, 2) AS betweenness
FROM pdb_betweenness_centrality(100) b
JOIN pdb_nodes n ON n.node_id = b.node_id
WHERE b.node_id BETWEEN 958001 AND 958999
ORDER BY b.centrality_score DESC, b.node_id LIMIT 5;
```

```
 node_id |      name      | betweenness
---------+----------------+-------------
  958003 | VP Engineering |       14.00
  958004 | Backend Lead   |        6.00
  958005 | Frontend Lead  |        3.00
  958006 | Data Lead      |        3.00
  958007 | Alice          |        1.00
(5 rows)
```

The VP's betweenness dwarfs everyone else's: every message between leadership and the teams crosses that desk.

## 3. Harmonic Centrality: Who Reaches Everyone Fastest

Harmonic centrality sums `1/distance` to every other node — high scores mean short paths to most of the network. It takes a node array directly, so no filtering is needed:

```sql
SELECT h.node_id, n.properties->>'name' AS name, round(h.harmonic_centrality::numeric, 4) AS harmonic
FROM pdb_harmonic_centrality(ARRAY[958001,958002,958003,958004,958005,958006,958007,958008,958009,958010], 'both', true) h
JOIN pdb_nodes n ON n.node_id = h.node_id
ORDER BY h.harmonic_centrality DESC, h.node_id LIMIT 5;
```

```
 node_id |      name      | harmonic
---------+----------------+----------
  958003 | VP Engineering |   0.7778
  958004 | Backend Lead   |   0.6667
  958005 | Frontend Lead  |   0.5741
  958006 | Data Lead      |   0.5741
  958001 | CEO            |   0.5370
(5 rows)
```

An announcement seeded with the VP reaches the whole org in the fewest hops.

## 4. PageRank on a Projection

PageRank measures influence through connection *quality*: links from important nodes count more. Build a [projection](/concepts/projections/) of this tutorial's label and run PageRank on it. That keeps the computation to these ten nodes, and it is also how you would run it again and again on a large graph:

```sql
SELECT pdb_mem_project('tutnet_proj', '{"node_types": "TutNet", "edge_types": "TUTNET_COMM"}'::jsonb);
```

```
                                                       pdb_mem_project
-----------------------------------------------------------------------------------------------------------------------------
 {"format": "CSR", "memory_mb": 0.00, "edge_count": 12, "node_count": 10, "projection": "tutnet_proj", "memory_bytes": 4096}
(1 row)
```

```sql
SELECT p.node_id, n.properties->>'name' AS name, round(p.score::numeric, 4) AS pagerank
FROM pdb_mem_project_pagerank('tutnet_proj') p
JOIN pdb_nodes n ON n.node_id = p.node_id
ORDER BY p.score DESC, p.node_id DESC LIMIT 5;
```

```
 node_id |      name      | pagerank
---------+----------------+----------
  958003 | VP Engineering |   0.1923
  958004 | Backend Lead   |   0.1215
  958010 | Diana          |   0.0881
  958009 | Charlie        |   0.0881
  958007 | Alice          |   0.0869
(5 rows)
```

Note the difference from degree: Diana and Charlie (2 connections each) outrank the CEO because their links come from well-connected leads and cross-team peers.

## 5. Single Points of Failure

Articulation points are nodes whose removal disconnects the graph:

```sql
SELECT a.node_id, n.properties->>'name' AS name
FROM pdb_find_articulation_points(ARRAY[958001,958002,958003,958004,958005,958006,958007,958008,958009,958010]) a
JOIN pdb_nodes n ON n.node_id = a.node_id
ORDER BY a.node_id;
```

```
 node_id |      name
---------+----------------
  958003 | VP Engineering
(1 row)
```

If the VP leaves, leadership is cut off from all three teams. Bridges are the edge equivalent:

```sql
SELECT * FROM pdb_find_bridges(ARRAY[958001,958002,958003,958004,958005,958006,958007,958008,958009,958010])
ORDER BY from_node, to_node;
```

```
 from_node | to_node
-----------+---------
(0 rows)
```

No bridges — every link sits on a cycle, thanks to the two cross-team collaborations. Watch what happens when one of them disappears:

```sql
DELETE FROM pdb_edges WHERE edge_id = 958512;   -- Bob <-> Diana stop collaborating

SELECT b.from_node, b.to_node, fn.properties->>'name' AS from_name, tn.properties->>'name' AS to_name
FROM pdb_find_bridges(ARRAY[958001,958002,958003,958004,958005,958006,958007,958008,958009,958010]) b
JOIN pdb_nodes fn ON fn.node_id = b.from_node
JOIN pdb_nodes tn ON tn.node_id = b.to_node
ORDER BY b.from_node, b.to_node;
```

```
 from_node | to_node |   from_name    |  to_name
-----------+---------+----------------+-----------
    958003 |  958006 | VP Engineering | Data Lead
    958004 |  958008 | Backend Lead   | Bob
    958006 |  958010 | Data Lead      | Diana
(3 rows)
```

One lost collaboration turned three links into single points of failure — the entire data team now hangs off one edge.

## Reading the Measures Together

| Measure | Top node | What it tells you |
|---------|----------|-------------------|
| Degree | VP Engineering (5) | Most direct connections |
| Betweenness | VP Engineering (14.0) | Critical bottleneck on shortest paths |
| Harmonic | VP Engineering (0.78) | Fastest information spread |
| PageRank | VP, then leads and cross-team engineers | Influence weighted by neighbor importance |
| Articulation points | VP Engineering | Removal disconnects the graph |

When one node tops every measure, that's your organizational (or infrastructural) risk concentrated in a single place.

## Cleanup

```sql
SELECT pdb_mem_project_drop('tutnet_proj');
DELETE FROM pdb_edges WHERE edge_type = 'TUTNET_COMM';
DELETE FROM pdb_nodes WHERE node_type = 'TutNet';
```

```
 pdb_mem_project_drop
----------------------
 t

DELETE 11
DELETE 10
```

## Next Steps

- [Community Detection](/tutorials/community-detection/) — cluster the network instead of ranking it
- [Graph Scaling](/tutorials/graph-scaling/) — centrality on 10K+ node graphs via projections
- [Projections](/concepts/projections/) — what a projection is and when to use one
- [Core Function Reference](/reference/core/) — all centrality functions
