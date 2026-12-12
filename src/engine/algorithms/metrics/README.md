# Metrics Module

Graph metrics and statistics for PlexariDB property graphs. This module provides quantitative measures of graph structure, from basic statistics to advanced topological measures.

## Functions

### Basic Statistics

- `pdb_avg_degree(graph_name)` -- Average node degree.
- `pdb_graph_info(graph_name)` -- Summary statistics: node count, edge count, density, average degree.
- `pdb_graph_summary(graph_name)` -- Extended summary including degree distribution statistics.
- `pdb_degree_distribution(graph_name)` -- Full degree distribution as (degree, count) pairs.
- `pdb_degree_histogram(graph_name, bins)` -- Binned degree histogram.

### Diameter and Distance

- `pdb_eccentricity(graph_name)` -- Eccentricity of each node (maximum distance to any other node).
- `pdb_distance_distribution(graph_name)` -- Distribution of pairwise shortest-path distances.
- `pdb_hop_plot(graph_name)` -- Cumulative reachability as a function of hop count.

### Entropy

- `pdb_degree_entropy(graph_name)` -- Shannon entropy of the degree distribution. Higher entropy means more uniform degree distribution.
- `pdb_graph_entropy(graph_name)` -- Structural entropy combining multiple graph features.

### Assortativity

- `pdb_degree_assortativity(graph_name)` -- Pearson correlation of degrees across edges. Positive means high-degree nodes connect to high-degree nodes.
- `pdb_degree_correlation(graph_name)` -- Average neighbor degree as a function of node degree.

### Reciprocity (Directed Graphs)

- `pdb_reciprocity(graph_name)` -- Fraction of edges that are reciprocated.
- `pdb_node_reciprocity(graph_name)` -- Per-node reciprocity scores.
- `pdb_dyad_census(graph_name)` -- Counts of mutual, asymmetric, and null dyads.

### Rich Club

- `pdb_rich_club_coefficient(graph_name, k)` -- Fraction of possible edges among nodes with degree >= k.
- `pdb_rich_club_spectrum(graph_name)` -- Rich club coefficient across all degree thresholds.

### Motif Counting

- `pdb_motif_counts(graph_name, size)` -- Counts of each motif type (triangles, paths, stars, etc.).
- `pdb_count_squares(graph_name)` -- Count of 4-cycles (squares) in the graph.

### Structural Holes (Burt)

- `pdb_structural_holes(graph_name)` -- Identifies nodes spanning structural holes (brokers between communities).
- `pdb_burt_constraint(graph_name)` -- Burt's constraint measure per node. Low constraint means high brokerage potential.

### Graph Curvature

- `pdb_ollivier_ricci(graph_name)` -- Ollivier-Ricci curvature per edge. Negative curvature indicates bridges between communities.
- `pdb_forman_ricci(graph_name)` -- Forman-Ricci curvature, a combinatorial approximation that is faster to compute.

### Efficiency and Vulnerability

- `pdb_local_efficiency(graph_name)` -- Efficiency of each node's local neighborhood.
- `pdb_avg_local_efficiency(graph_name)` -- Average local efficiency across all nodes.
- `pdb_node_vulnerability(graph_name)` -- Change in global efficiency when each node is removed.
- `pdb_graph_health(graph_name)` -- Composite graph health score combining multiple resilience metrics.
- `pdb_connectivity_summary(graph_name)` -- Overview of connectivity properties.

### Edge Metrics

- `pdb_edge_score(graph_name, scoring_method)` -- Assigns importance scores to edges.
- `pdb_triad_closure_score(graph_name)` -- Scores edges by their triadic closure contribution.
- `pdb_edge_embeddedness(graph_name)` -- Number of common neighbors for each edge's endpoints.
- `pdb_edge_clustering(graph_name)` -- Edge clustering coefficient.

### Boundary and Periphery

- `pdb_boundary_nodes(graph_name, node_set)` -- Nodes on the boundary of a subgraph.
- `pdb_periphery_analysis(graph_name)` -- Identifies peripheral vs. central regions.

### Algebraic and Spectral

- `pdb_characteristic_polynomial(graph_name)` -- Coefficients of the adjacency matrix characteristic polynomial.
- `pdb_spanning_tree_count(graph_name)` -- Number of spanning trees (Kirchhoff's theorem).
- `pdb_degree_moments(graph_name)` -- First four moments of the degree distribution.
- `pdb_network_profile(graph_name)` -- Multi-dimensional network signature for classification.

### Degree Sequence Analysis

- `pdb_degree_cdf(graph_name)` -- Cumulative degree distribution.
- `pdb_power_law_fit(graph_name)` -- Fits a power-law model to the degree distribution, returns exponent and goodness-of-fit.

### Graphlet Analysis

- `pdb_graphlet_degree_vector(graph_name)` -- Per-node graphlet degree vector (counts of each 2-5 node subgraph).
- `pdb_graphlet_frequency(graph_name)` -- Global graphlet frequency distribution.

### Structural Features

- `pdb_structural_features(graph_name)` -- Extracts a feature vector per node for ML tasks.
- `pdb_graph_features(graph_name)` -- Graph-level feature vector for graph classification.

### Neighborhood Diversity

- `pdb_neighborhood_diversity(graph_name)` -- Measures diversity of node types in each neighborhood.
- `pdb_neighbor_mixing(graph_name)` -- Mixing patterns between node categories.

## Architecture

Metrics are organized by concept, one file per metric family. Most functions query the graph via SPI, compute statistics in memory, and return either scalar results or SRF tuples.

Computationally expensive metrics (diameter, distance distribution, graphlet counting) use sampling or approximation for large graphs.

Curvature algorithms (`graph_curvature.c`) use optimal transport (Ollivier-Ricci) or combinatorial formulas (Forman-Ricci) to assign curvature values to edges, which can identify community boundaries without running community detection.
