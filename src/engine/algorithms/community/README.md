# Community Detection Module

Algorithms for discovering and evaluating community structure in PlexariDB property graphs.

## Functions

### Community Detection Algorithms

- `pdb_leiden_communities(graph_name, options)` -- State-of-the-art community detection. Guarantees well-connected communities (fixes Louvain's disconnected community problem). Preferred for most use cases.
- `pdb_leiden_local_move_neo4j(graph_name, options)` -- Neo4j-compatible Leiden variant with local move phase.
- `pdb_louvain_communities(graph_name, options)` -- Fast modularity optimization via hierarchical agglomeration. Good baseline but may produce disconnected communities.
- `pdb_label_propagation_communities(graph_name, options)` -- Near-linear-time community detection via iterative label diffusion. Best for very large graphs where speed matters more than quality.
- `pdb_clique_percolation(graph_name, k)` -- Finds overlapping communities by merging adjacent k-cliques. Good when nodes belong to multiple communities.
- `pdb_clique_membership(graph_name, k)` -- Returns per-node clique membership counts from clique percolation.

### Community Quality Metrics

- `pdb_modularity(graph_name, community_column)` -- Computes Newman modularity score for a given partition. Range [-0.5, 1], higher is better.
- `pdb_modularity_components(graph_name, community_column)` -- Per-community contribution to overall modularity.
- `pdb_conductance(graph_name, community_id)` -- Ratio of external to total edges for a community. Lower is better.
- `pdb_normalized_cut(graph_name, community_column)` -- Normalized min-cut quality metric.
- `pdb_community_metrics(graph_name, community_column)` -- Combined quality report (modularity, conductance, coverage, density).

### Structural Analysis

- `pdb_core_periphery(graph_name)` -- Classifies nodes as core (densely connected) or periphery. Useful for organizational network analysis.
- `pdb_core_periphery_quality(graph_name)` -- Measures how well the graph fits a core-periphery model.
- `pdb_graph_partition(graph_name, k)` -- Balanced k-way graph partitioning minimizing edge cuts.
- `pdb_graph_partition_cut(graph_name, k)` -- Returns the cut size of a k-way partition.
- `pdb_overlap_communities(graph_name, options)` -- Detects overlapping community structure.
- `pdb_overlap_analysis(graph_name, options)` -- Analyzes overlap patterns between communities.

### Inter-Community Analysis

- `pdb_inter_community_edges(graph_name, community_column)` -- Finds edges crossing community boundaries.
- `pdb_bridge_nodes(graph_name, community_column)` -- Identifies nodes that connect multiple communities.

### Clustering Comparison

- `pdb_nmi(graph_name, col_a, col_b)` -- Normalized Mutual Information between two partitions. Range [0, 1].
- `pdb_adjusted_rand_index(graph_name, col_a, col_b)` -- Adjusted Rand Index comparing two clusterings, corrected for chance.

### Role Extraction

- `pdb_role_features(graph_name)` -- Extracts structural feature vectors for role-based analysis.
- `pdb_role_assignment(graph_name, k)` -- Assigns structural roles to nodes based on feature similarity.

## Architecture

Community detection algorithms follow a common pattern:

1. Build an in-memory weighted adjacency representation from the graph's edge table
2. Iterate until convergence (modularity optimization for Louvain/Leiden, label stability for LPA)
3. Return `(node_id, community_id)` tuples as an SRF

The Leiden implementation (`leiden.c`) is the most sophisticated, with multi-level refinement and guaranteed connectivity. The Louvain implementation (`louvain.c`) uses hierarchical coarsening with modularity-driven merges. Label propagation (`label_propagation.c`) is the simplest and fastest, using asynchronous label updates.

Quality metrics in `community_quality.c` and `modularity.c` evaluate partitions independently of how they were produced, enabling algorithm comparison.
