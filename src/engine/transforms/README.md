# Utility Module

Graph generators, sampling, sparsification, subgraph operations, transformations, and supporting utilities for PlexariDB property graphs.

## Functions

### Graph Generators

- `pdb_generate_random_graph(graph_name, n, p)` -- Generates an Erdos-Renyi random graph with n nodes and edge probability p.
- `pdb_generate_complete_graph(graph_name, n)` -- Generates a complete graph (all pairs connected).
- `pdb_generate_path_graph(graph_name, n)` -- Generates a path graph (linear chain).
- `pdb_generate_star_graph(graph_name, n)` -- Generates a star graph (one hub, n-1 spokes).
- `pdb_generate_cycle_graph(graph_name, n)` -- Generates a cycle graph (ring topology).

### Graph Sampling

- `pdb_random_node_sample(graph_name, fraction)` -- Uniform random node sampling with induced subgraph.
- `pdb_snowball_sample(graph_name, seed_nodes, max_hops)` -- Snowball sampling starting from seed nodes, expanding by neighborhood.

### Graph Sparsification

- `pdb_random_edge_sparsify(graph_name, fraction)` -- Randomly removes edges to create a sparser graph.
- `pdb_sparsification_quality(graph_name, original, sparsified)` -- Measures how well the sparsified graph preserves properties of the original.

### Subgraph Operations

- `pdb_induced_subgraph(graph_name, node_list)` -- Creates a named subgraph induced by the given nodes.
- `pdb_ego_graph(graph_name, center, radius)` -- Extracts the ego network around a node within a given radius.
- `pdb_neighborhood_size(graph_name, node_id, hops)` -- Counts nodes within k hops (without materializing the subgraph).
- `pdb_project_subgraph(graph_name, edge_filter)` -- Projects a filtered subgraph into a new named graph.
- `pdb_project_subgraph_from_nodes(graph_name, node_filter)` -- Projects a subgraph from a node set.
- `pdb_drop_subgraph(subgraph_name)` -- Removes a previously created named subgraph.
- `pdb_subgraph_stats(subgraph_name)` -- Returns size and density statistics for a subgraph.

### Graph Complement

- `pdb_graph_complement(graph_name)` -- Computes the complement graph (edges where none exist, and vice versa).
- `pdb_complement_edge_count(graph_name)` -- Number of edges in the complement.
- `pdb_is_self_complementary(graph_name)` -- Tests whether the graph is isomorphic to its complement.

### Graph Compression

- `pdb_structural_equivalence(graph_name)` -- Groups structurally equivalent nodes (identical neighbor sets).
- `pdb_compression_stats(graph_name)` -- Statistics on potential compression via structural equivalence.

### Graph Transformations

- `pdb_line_graph(graph_name)` -- Constructs the line graph (edges become nodes, shared endpoints become edges).
- `pdb_graph_power(graph_name, k)` -- k-th power of the graph (nodes connected if distance <= k in original).

### Graph Comparison

- `pdb_edge_jaccard(graph_a, graph_b)` -- Jaccard similarity between edge sets of two graphs.
- `pdb_graph_edit_distance(graph_a, graph_b)` -- Minimum number of edits (add/remove node/edge) to transform one graph into another.

### Graph Coarsening

- `pdb_heavy_edge_coarsen(graph_name, target_size)` -- Coarsens the graph by merging endpoints of heavy edges. Preserves structure for multi-level algorithms.
- `pdb_coarsening_quality(graph_name, coarsened)` -- Measures how well the coarsened graph preserves the original structure.

### Temporal Graph Analysis

- `pdb_temporal_degree(graph_name, time_window)` -- Degree of each node within a time window.
- `pdb_growth_analysis(graph_name, intervals)` -- Tracks graph growth metrics (nodes, edges, density) over time intervals.

### Weighted Graph

- `pdb_node_strength(graph_name)` -- Sum of edge weights per node (weighted degree).
- `pdb_weighted_clustering(graph_name)` -- Clustering coefficient weighted by edge weights.

### Hypergraph

- `pdb_hyperedge_detect(graph_name)` -- Detects implicit hyperedges (cliques or dense substructures that represent multi-way relationships).
- `pdb_hypergraph_degree(graph_name)` -- Hypergraph degree for each node (number of hyperedges it participates in).

## Architecture

This module collects utility functions that support the other analytical modules. Key design patterns:

- **Generators** create graphs directly in the PlexariDB edge/node tables using SPI INSERT statements
- **Subgraph operations** use named subgraphs stored as filtered views or materialized edge sets, enabling algorithms to run on subsets without copying data
- **Sampling** produces representative subgraphs for testing algorithms on large graphs before running at full scale
- **Coarsening** and **sparsification** reduce graph size while preserving key structural properties, enabling multi-level algorithm strategies
