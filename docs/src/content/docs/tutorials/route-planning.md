---
title: "Tutorial: Route Planning"
description: Find optimal routes through a weighted road network with Dijkstra, Bellman-Ford, and k-shortest-paths.
---

Model a road network in the western US with cities as nodes and roads as weighted edges, then compare hop-count paths against true weighted shortest paths and route alternatives.

## The Graph

Eight cities. Edge weights are road distances in km. There is also a long direct road from Portland to Las Vegas (1,700 km) — fewest hops, but not the shortest drive.

```
Portland --280-- Seattle
Portland --430-- Boise --340-- Salt Lake City --420-- Las Vegas
Portland --640-- San Francisco --140-- Sacramento --210-- Reno --450-- Las Vegas
Seattle  --490-- Boise          Reno --520-- Salt Lake City
Portland --------------1700-------------- Las Vegas
```

## Setup

Edge weights live in the `weight` column of `pdb_edges` — that is what every weighted algorithm reads (default `1.0`):

```sql
INSERT INTO pdb_nodes (node_id, node_type, node_labels, properties) VALUES
  (956001, 'TutRouteCity', ARRAY['TutRouteCity'], '{"name": "Portland"}'),
  (956002, 'TutRouteCity', ARRAY['TutRouteCity'], '{"name": "Seattle"}'),
  (956003, 'TutRouteCity', ARRAY['TutRouteCity'], '{"name": "Boise"}'),
  (956004, 'TutRouteCity', ARRAY['TutRouteCity'], '{"name": "San Francisco"}'),
  (956005, 'TutRouteCity', ARRAY['TutRouteCity'], '{"name": "Sacramento"}'),
  (956006, 'TutRouteCity', ARRAY['TutRouteCity'], '{"name": "Reno"}'),
  (956007, 'TutRouteCity', ARRAY['TutRouteCity'], '{"name": "Salt Lake City"}'),
  (956008, 'TutRouteCity', ARRAY['TutRouteCity'], '{"name": "Las Vegas"}');

INSERT INTO pdb_edges (edge_id, from_node, to_node, edge_type, weight) VALUES
  (956501, 956001, 956002, 'TUTROUTE_ROAD', 280),
  (956502, 956001, 956004, 'TUTROUTE_ROAD', 640),
  (956503, 956001, 956003, 'TUTROUTE_ROAD', 430),
  (956504, 956002, 956003, 'TUTROUTE_ROAD', 490),
  (956505, 956003, 956007, 'TUTROUTE_ROAD', 340),
  (956506, 956004, 956005, 'TUTROUTE_ROAD', 140),
  (956507, 956005, 956006, 'TUTROUTE_ROAD', 210),
  (956508, 956006, 956007, 'TUTROUTE_ROAD', 520),
  (956509, 956006, 956008, 'TUTROUTE_ROAD', 450),
  (956510, 956007, 956008, 'TUTROUTE_ROAD', 420),
  (956511, 956001, 956008, 'TUTROUTE_ROAD', 1700);
```

Roads are traversed in both directions by default — the path functions accept a direction argument (`'both'` is the default), so one stored edge per road is enough.

## 1. Fewest Hops vs Shortest Distance

The unweighted shortest path from Portland (956001) to Las Vegas (956008):

```sql
SELECT * FROM pdb_find_shortest_path(956001, 956008);
```

```
 pdb_find_shortest_path
------------------------
 {956001,956008}
(1 row)
```

One hop — straight down the 1,700 km direct road. Hop count is the wrong metric here.

## 2. Dijkstra: The Actual Shortest Route

`pdb_dijkstra_path` minimizes total edge weight and returns the route step by step, with cumulative distance. Join against `pdb_nodes` for city names:

```sql
SELECT d.step, n.properties->>'name' AS city, d.distance AS km
FROM pdb_dijkstra_path(956001, 956008) d
JOIN pdb_nodes n ON n.node_id = d.node_id
ORDER BY d.step;
```

```
 step |      city      |  km
------+----------------+------
    0 | Portland       |    0
    1 | Boise          |  430
    2 | Salt Lake City |  770
    3 | Las Vegas      | 1190
(4 rows)
```

1,190 km via Boise — 510 km shorter than the "fewest hops" route.

## 3. All Distances from One Source

`pdb_dijkstra(source, node_ids)` computes the full shortest-path tree. Scoping it to this tutorial's node IDs keeps the result independent of anything else in your database:

```sql
SELECT * FROM pdb_dijkstra(956001, ARRAY[956001,956002,956003,956004,956005,956006,956007,956008])
ORDER BY distance;
```

```
 node_id | distance | predecessor
---------+----------+-------------
  956001 |        0 |
  956002 |      280 |      956001
  956003 |      430 |      956001
  956004 |      640 |      956001
  956007 |      770 |      956003
  956005 |      780 |      956004
  956006 |      990 |      956005
  956008 |     1190 |      956007
(8 rows)
```

The `predecessor` column encodes the shortest-path tree: follow it backwards from any node to reconstruct its route.

## 4. Route Alternatives: K-Shortest Paths

Offer the driver three options, best first:

```sql
SELECT * FROM pdb_k_shortest_paths(956001, 956008, 3);
```

```
 path_id | step | node_id | cost
---------+------+---------+------
       1 |    0 |  956001 | 1190
       1 |    1 |  956003 | 1190
       1 |    2 |  956007 | 1190
       1 |    3 |  956008 | 1190
       2 |    0 |  956001 | 1440
       2 |    1 |  956004 | 1440
       2 |    2 |  956005 | 1440
       2 |    3 |  956006 | 1440
       2 |    4 |  956008 | 1440
       3 |    0 |  956001 | 1530
       3 |    1 |  956002 | 1530
       3 |    2 |  956003 | 1530
       3 |    3 |  956007 | 1530
       3 |    4 |  956008 | 1530
(14 rows)
```

Route 1 goes through Boise/SLC (1,190 km), route 2 through California (1,440 km), route 3 detours via Seattle (1,530 km). The 1,700 km direct road doesn't even make the top three.

## 5. Bellman-Ford

Same shortest-path tree as Dijkstra, but tolerant of negative edge weights (costs that include rebates, toll offsets, etc.). Its direction defaults to `'outgoing'`, so pass `'both'` for two-way roads; read both ways, a negative weight is a negative cycle by itself, and `'both'` refuses one. It reports every node in the graph, so filter unreachable rows:

```sql
SELECT b.node_id, n.properties->>'name' AS city, b.distance AS km
FROM pdb_bellman_ford(956001, 'both') b
JOIN pdb_nodes n ON n.node_id = b.node_id
WHERE b.distance IS NOT NULL
ORDER BY b.distance;
```

```
 node_id |      city      |  km
---------+----------------+------
  956001 | Portland       |    0
  956002 | Seattle        |  280
  956003 | Boise          |  430
  956004 | San Francisco  |  640
  956007 | Salt Lake City |  770
  956005 | Sacramento     |  780
  956006 | Reno           |  990
  956008 | Las Vegas      | 1190
(8 rows)
```

## Choosing an Algorithm

| Algorithm | Function | Use when |
|-----------|----------|----------|
| BFS shortest path | `pdb_find_shortest_path` | Hop count is the metric (social distance, degrees of separation) |
| Dijkstra | `pdb_dijkstra_path`, `pdb_dijkstra` | Non-negative weights — the default choice |
| K-shortest paths | `pdb_k_shortest_paths` | Ranked alternatives |
| Bellman-Ford | `pdb_bellman_ford` | Weights can be negative |

To run Dijkstra again and again on one part of a large graph, build a [projection](/concepts/projections/) and use `pdb_mem_project_dijkstra`; see the [Graph Scaling tutorial](/tutorials/graph-scaling/).

## Cleanup

```sql
DELETE FROM pdb_edges WHERE edge_type = 'TUTROUTE_ROAD';
DELETE FROM pdb_nodes WHERE node_type = 'TutRouteCity';
```

```
DELETE 11
DELETE 8
```

## Next Steps

- [Graph Scaling](/tutorials/graph-scaling/) — run path algorithms on projections at scale
- [Network Analysis](/tutorials/network-analysis/) — which city is the critical junction?
- [Performance Tuning](/performance/tuning/) — indexing and planner notes for traversal-heavy workloads
- [Core Function Reference](/reference/core/) — all path-finding functions
