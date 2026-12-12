# Optimization Module

Graph optimization and combinatorial algorithms for PlexariDB property graphs. Most problems in this module are NP-hard, so implementations use heuristic or approximation algorithms.

## Functions

### Steiner Tree

- `pdb_steiner_tree(graph_name, terminal_nodes)` -- Finds a minimum-weight tree connecting the specified terminal nodes. Uses a 2-approximation algorithm.
- `pdb_steiner_tree_cost(graph_name, terminal_nodes)` -- Returns only the total cost of the Steiner tree.

### Traveling Salesman Problem (TSP)

- `pdb_tsp_tour(graph_name, start_node)` -- Finds a near-optimal Hamiltonian tour visiting all nodes. Uses nearest-neighbor heuristic with 2-opt improvement.
- `pdb_tsp_cost(graph_name, start_node)` -- Returns the total cost of the TSP tour.

### Vehicle Routing Problem (VRP)

- `pdb_vrp_routes(graph_name, depot, num_vehicles, capacity)` -- Assigns routes to vehicles with capacity constraints. Returns per-vehicle route sequences.
- `pdb_vrp_cost(graph_name, depot, num_vehicles, capacity)` -- Returns the total cost across all routes.

### Vertex Cover

- `pdb_vertex_cover(graph_name)` -- Finds a small vertex cover (set of nodes covering all edges). Uses a 2-approximation algorithm.
- `pdb_vertex_cover_size(graph_name)` -- Returns the size of the vertex cover.

### Dominating Set

- `pdb_dominating_set(graph_name)` -- Finds a small dominating set (every node is in the set or adjacent to it). Greedy approximation.
- `pdb_dominating_set_size(graph_name)` -- Returns the size of the dominating set.

### K-Core Decomposition

- `pdb_k_core(graph_name, k)` -- Returns the k-core subgraph (maximal subgraph where every node has degree >= k).
- `pdb_core_numbers(graph_name)` -- Assigns each node its core number (maximum k for which it belongs to the k-core).

### Independent Set

- `pdb_independent_set(graph_name)` -- Finds a large independent set (no two nodes are adjacent). Greedy heuristic.
- `pdb_independent_set_size(graph_name)` -- Returns the size of the independent set.

### Graph Matching

- `pdb_max_matching(graph_name)` -- Maximum cardinality matching in a general graph.
- `pdb_matching_stats(graph_name)` -- Statistics on the matching (size, coverage, edge utilization).

### Hungarian Algorithm (Weighted Matching)

- `pdb_hungarian_matching(graph_name)` -- Optimal weighted bipartite matching using the Hungarian algorithm. O(V^3).
- `pdb_hungarian_cost(graph_name)` -- Returns the total cost of the optimal assignment.

### Algorithm Cost Estimation

- `pdb_estimate(graph_name, algorithm)` -- Estimates runtime and memory usage for a given algorithm on the current graph.
- `pdb_estimate_all(graph_name)` -- Estimates costs for all available algorithms, helping users choose the right one.

## Architecture

Since most problems in this module are NP-hard, implementations favor practical approximation algorithms over exact solutions:

- **Vertex cover** uses the standard 2-approximation (greedily pick both endpoints of uncovered edges)
- **TSP** uses nearest-neighbor construction followed by 2-opt local search
- **VRP** extends the TSP heuristic with capacity-constrained route splitting
- **Steiner tree** uses shortest-path-based approximation
- **K-core** uses the efficient O(V+E) peeling algorithm

The `algorithm_estimate.c` module provides cost estimation based on graph size statistics (node/edge counts, density) and known algorithm complexity bounds, enabling users to predict feasibility before running expensive computations.
