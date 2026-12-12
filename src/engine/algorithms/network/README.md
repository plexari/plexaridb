# Network Module

Network flow, resilience, diffusion, and influence algorithms for PlexariDB property graphs.

## Functions

### Network Flow

- `pdb_max_flow(graph_name, source, sink)` -- Maximum flow between source and sink using augmenting paths. Returns flow value and per-edge flow assignments.
- `pdb_min_cut(graph_name, source, sink)` -- Minimum cut separating source from sink. Dual of max flow.
- `pdb_min_cost_flow(graph_name, options)` -- Minimum cost flow satisfying supply/demand constraints.
- `pdb_flow_decomposition(graph_name, source, sink)` -- Decomposes a flow into path flows and cycle flows.

### Minimum Spanning Tree

- `pdb_minimum_spanning_tree(graph_name)` -- Finds the MST using Kruskal's or Prim's algorithm. Returns the tree edges.
- `pdb_mst_total_weight(graph_name)` -- Total weight of the minimum spanning tree.

### Influence Maximization and Propagation

- `pdb_influence_maximization(graph_name, k, model)` -- Selects k seed nodes to maximize influence spread. Uses greedy submodular optimization.
- `pdb_independent_cascade(graph_name, seeds, probability)` -- Simulates independent cascade diffusion from seed nodes.
- `pdb_linear_threshold(graph_name, seeds)` -- Simulates linear threshold model where nodes activate when enough neighbors are active.
- `pdb_sir_model(graph_name, seeds, beta, gamma)` -- Susceptible-Infected-Recovered epidemic model simulation.

### Network Resilience

- `pdb_edge_connectivity(graph_name)` -- Minimum number of edges whose removal disconnects the graph.
- `pdb_network_robustness(graph_name)` -- Overall robustness score based on connectivity under random failures.
- `pdb_targeted_attack(graph_name, strategy)` -- Simulates targeted node removal (by degree, betweenness, etc.) and measures impact.
- `pdb_fragmentation_curve(graph_name, strategy)` -- Giant component size as nodes are progressively removed.

### Diffusion

- `pdb_heat_diffusion(graph_name, source_nodes, time)` -- Heat kernel diffusion from source nodes. Models information spread.
- `pdb_sir_simulation(graph_name, params)` -- Full SIR simulation with configurable parameters.
- `pdb_diffusion_distance(graph_name, node_a, node_b)` -- Distance based on diffusion kernel similarity.
- `pdb_commute_time(graph_name, node_a, node_b)` -- Expected random walk commute time between two nodes.

### Percolation

- `pdb_bond_percolation(graph_name, probability)` -- Each edge exists independently with given probability. Returns giant component size.
- `pdb_site_percolation(graph_name, probability)` -- Each node exists independently with given probability.
- `pdb_percolation_threshold(graph_name)` -- Estimates the critical probability where a giant component emerges.

### Flow Analysis

- `pdb_edge_betweenness(graph_name)` -- Number of shortest paths through each edge. Useful for community detection (Girvan-Newman).
- `pdb_bottleneck_edges(graph_name, k)` -- Top-k edges by betweenness or flow centrality.

### Network Motifs

- `pdb_motif_census(graph_name, size)` -- Counts occurrences of each directed subgraph motif of given size.
- `pdb_motif_participation(graph_name, size)` -- Per-node participation in each motif type.

### Hierarchy

- `pdb_hierarchy_levels(graph_name)` -- Assigns hierarchy levels to nodes in directed networks.
- `pdb_hierarchy_metrics(graph_name)` -- Measures of hierarchical organization (flow hierarchy, reach centrality).

## Architecture

Flow algorithms (`max_flow.c`, `network_flow_ext.c`) build residual graph representations in memory and use augmenting path or cost-scaling methods. The min-cut is derived from the max-flow residual graph.

Influence and diffusion algorithms use Monte Carlo simulation with configurable iteration counts for statistical accuracy. `influence_maximization.c` uses the CELF (Cost-Effective Lazy Forward) optimization for efficient greedy seed selection.

Resilience functions (`network_resilience.c`, `network_robustness.c`) progressively remove nodes or edges and measure the impact on the giant component, producing robustness curves or single summary scores.

Percolation algorithms generate random subgraphs and analyze connectivity, with `percolation_threshold` using binary search over probabilities to find the critical point.
