# Traversal Module

Path finding and graph traversal algorithms for PlexariDB property graphs.

## Functions

### Shortest Path (Single-Source)

- `pdb_dijkstra(graph_name, source, target, weight_property)` -- Shortest weighted path using Dijkstra's algorithm. Requires non-negative edge weights.
- `pdb_dijkstra_path(graph_name, source, target)` -- Returns the full path as an ordered list of nodes.
- `pdb_shortest_path_auto(graph_name, source, target)` -- Automatically selects the best algorithm based on graph properties (unweighted BFS, Dijkstra, or Bellman-Ford).
- `pdb_dijkstra_bidirectional(graph_name, source, target)` -- Bidirectional Dijkstra for faster point-to-point queries.
- `pdb_dijkstra_turn_cost(graph_name, source, target, turn_cost)` -- Dijkstra with turn penalties at intermediate nodes.
- `pdb_bellman_ford(graph_name, source, target)` -- Shortest path supporting negative edge weights. Detects negative cycles.
- `pdb_has_negative_cycle(graph_name)` -- Tests for the existence of a negative-weight cycle.

### Shortest Path (Landmarks)

- `pdb_sp_landmarks_build(graph_name, num_landmarks)` -- Precomputes landmark distances for fast approximate shortest-path queries.
- `pdb_sp_landmarks_query(graph_name, source, target)` -- Approximate shortest path using precomputed landmarks. Sub-millisecond queries.
- `pdb_sp_landmarks_stats(graph_name)` -- Statistics on the landmark index.

### A* Search

- `pdb_astar_path(graph_name, source, target, heuristic)` -- A* pathfinding with a user-supplied heuristic function. Optimal for spatial/geographic graphs.
- `pdb_astar_distance(graph_name, source, target, heuristic)` -- Returns only the distance (not the path) for faster computation.

### K-Shortest Paths

- `pdb_k_shortest_paths(graph_name, source, target, k)` -- Yen's algorithm for finding k shortest simple paths.
- `pdb_k_shortest_distances(graph_name, source, target, k)` -- Returns only distances for the k shortest paths.

### BFS and DFS

- `bfs_traversal_pg(graph_name, source, max_depth)` -- Breadth-first traversal returning nodes in BFS order.
- `bfs_traversal_batched_pg(graph_name, source, max_depth)` -- Batched BFS for improved performance on large graphs.
- `dfs_traversal_pg(graph_name, source, max_depth)` -- Depth-first traversal returning nodes in DFS order.
- `find_shortest_path_pg(graph_name, source, target)` -- Unweighted shortest path via BFS.

### Filtered Traversal

- `pdb_bfs_filtered_pg(graph_name, source, filter)` -- BFS with predicate filtering on edges/nodes.
- `pdb_dfs_filtered_pg(graph_name, source, filter)` -- DFS with predicate filtering.
- `pdb_dijkstra_jsonb_weight(graph_name, source, target, weight_key)` -- Dijkstra using a weight extracted from JSONB edge properties.

### Random Walks

- `pdb_random_walk(graph_name, source, length)` -- Single random walk starting from a node.
- `pdb_random_walk_batch(graph_name, source, num_walks, length)` -- Multiple random walks for statistical analysis.
- `pdb_random_walk_restart(graph_name, source, restart_prob, steps)` -- Random walk with restart (teleportation back to source).
- `pdb_personalized_pagerank(graph_name, source)` -- Personalized PageRank via random walk with restart.

### All-Pairs Shortest Path

- `pdb_floyd_warshall(graph_name)` -- All-pairs shortest paths. O(V^3), suitable only for small graphs.
- `pdb_graph_eccentricity(graph_name)` -- Eccentricity of each node computed via Floyd-Warshall.

### Path Statistics

- `pdb_avg_path_length(graph_name)` -- Average shortest-path length across all reachable pairs.
- `pdb_global_efficiency(graph_name)` -- Average inverse shortest-path length. Handles disconnected graphs.
- `pdb_small_world_metrics(graph_name)` -- Small-world coefficient (clustering / path length ratio vs. random graph).
- `pdb_node_eccentricity(graph_name)` -- Per-node eccentricity.
- `pdb_path_count(graph_name, source, target, max_length)` -- Number of distinct paths between two nodes up to a maximum length.

### Widest Path

- `pdb_widest_path(graph_name, source, target)` -- Path maximizing the minimum edge weight (bottleneck path).
- `pdb_widest_path_width(graph_name, source, target)` -- Returns only the bottleneck width.

## Architecture

Traversal algorithms are the most performance-critical module. Each algorithm loads the graph into an in-memory adjacency list and uses appropriate data structures:

- **Dijkstra**: Binary heap priority queue, with bidirectional and landmark variants for speedup
- **A***: Priority queue with heuristic-guided exploration
- **Bellman-Ford**: Edge relaxation with negative cycle detection
- **BFS/DFS**: Queue/stack-based traversal with optional filtering
- **Floyd-Warshall**: Dense distance matrix, only for small graphs

The landmark index (`pdb_sp_landmarks_build`) precomputes distances from a set of landmark nodes, enabling sub-millisecond approximate shortest-path queries via triangle inequality bounds. The index persists in shared memory across queries.

Random walk functions use PostgreSQL's random number generator and support weighted edge selection for biased walks.
