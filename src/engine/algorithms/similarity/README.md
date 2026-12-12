# Similarity Module

Node similarity measures and link prediction algorithms for PlexariDB property graphs.

## Functions

### Neighborhood-Based Similarity

- `pdb_jaccard_similarity(graph_name, node_a, node_b)` -- Ratio of common neighbors to total neighbors. Range [0, 1].
- `pdb_jaccard_similarity_pairs(graph_name, options)` -- Computes Jaccard similarity for all node pairs above a threshold.
- `pdb_cosine_similarity(graph_name, node_a, node_b)` -- Cosine of the angle between neighbor vectors. Handles weighted edges.
- `pdb_cosine_similarity_neighbors(graph_name, node_id, k)` -- Returns k most similar nodes by cosine similarity.
- `pdb_pearson_similarity(graph_name, node_a, node_b)` -- Pearson correlation between property vectors of two nodes.
- `pdb_adamic_adar(graph_name, node_a, node_b)` -- Weights common neighbors inversely by their degree. Better than Jaccard for hub-heavy networks.
- `pdb_adamic_adar_pairs(graph_name, options)` -- Batch Adamic-Adar computation for all candidate pairs.
- `pdb_common_neighbors(graph_name, node_a, node_b)` -- Count of shared neighbors between two nodes.
- `pdb_common_neighbors_pairs(graph_name, options)` -- Batch common neighbor counts.
- `pdb_resource_allocation(graph_name, node_a, node_b)` -- Sum of inverse degrees of common neighbors. Penalizes high-degree intermediaries more than Adamic-Adar.
- `pdb_resource_allocation_pairs(graph_name, options)` -- Batch resource allocation scores.
- `pdb_preferential_attachment(graph_name, node_a, node_b)` -- Product of node degrees. Based on the rich-get-richer model.
- `pdb_preferential_attachment_pairs(graph_name, options)` -- Batch preferential attachment scores.

### Overlap and Dice Coefficients

- `pdb_overlap_coefficient(graph_name, node_a, node_b)` -- Common neighbors divided by minimum degree. Range [0, 1].
- `pdb_dice_coefficient(graph_name, node_a, node_b)` -- 2 * common neighbors / sum of degrees. Harmonic mean variant.
- `pdb_neighborhood_similarity(graph_name, node_a, node_b)` -- Combined neighborhood similarity measure.
- `pdb_dice_similarity(graph_name, node_a, node_b)` -- Dice similarity index between node neighborhoods.
- `pdb_hub_promoted_similarity(graph_name, node_a, node_b)` -- Similarity measure that promotes hub connections.

### Structural Similarity

- `pdb_simrank(graph_name, options)` -- Iterative structural similarity: two nodes are similar if their neighbors are similar. Global measure.
- `pdb_simrank_pair(graph_name, node_a, node_b)` -- SimRank between a specific pair of nodes.
- `pdb_cosine_similarity_matrix(graph_name, options)` -- Full pairwise cosine similarity matrix.
- `pdb_role_similarity(graph_name, options)` -- Structural role similarity based on node feature vectors.

### Link Prediction

- `pdb_link_prediction(graph_name, options)` -- Predicts missing edges using an ensemble of similarity measures.
- `pdb_link_prediction_pair(graph_name, node_a, node_b)` -- Link prediction score for a specific node pair.

### Graph-Level Similarity

- `pdb_graph_fingerprint(graph_name)` -- Compact structural fingerprint of the entire graph for fast comparison.
- `pdb_degree_sequence(graph_name)` -- Returns the sorted degree sequence for graph comparison.

### KNN Graph Construction

- `pdb_knn_graph(graph_name, k, metric)` -- Constructs a k-nearest-neighbor graph from node properties.
- `pdb_filtered_knn(graph_name, k, filter)` -- KNN graph with predicate filtering on candidate neighbors.

## Architecture

Similarity functions operate on the neighborhood structure of the graph. Most functions follow a two-phase approach:

1. **Neighbor set retrieval** -- Load neighbor lists for the target nodes via SPI
2. **Set comparison** -- Compute intersection/union/product depending on the metric

Pairwise variants (`_pairs` suffix) iterate over candidate pairs, typically using a shared-neighbor pruning strategy to avoid O(V^2) comparisons. SimRank uses iterative matrix computation with a configurable convergence threshold.

Link prediction in `link_prediction.c` combines multiple similarity signals (Adamic-Adar, Jaccard, preferential attachment) into a composite score for ranking candidate edges.
