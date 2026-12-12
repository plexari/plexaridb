# Centrality Module

Graph centrality algorithms for ranking node importance within a PlexariDB property graph.

## Functions

### Core Centrality Measures

- `pdb_eigenvector_centrality(graph_name, options)` -- Ranks nodes by connections to other highly-connected nodes. Good for finding influential nodes in social networks.
- `pdb_harmonic_centrality(graph_name, options)` -- Variant of closeness centrality that handles disconnected graphs gracefully using harmonic mean of distances.
- `pdb_katz_centrality(graph_name, alpha, beta)` -- Counts all paths from a node, attenuated by a damping factor. Useful when indirect influence matters.
- `pdb_article_rank(graph_name, options)` -- PageRank variant that reduces the influence of low-degree nodes, better for citation and article networks.
- `pdb_article_rank_stream(graph_name, options)` -- Streaming version of ArticleRank returning results row-by-row.
- `pdb_hits(graph_name, options)` -- Hyperlink-Induced Topic Search. Computes hub and authority scores simultaneously. Good for directed web/citation graphs.

### Approximate Centrality (Scalable)

- `pdb_approx_betweenness(graph_name, sample_size)` -- Approximate betweenness centrality using random sampling. O(V*k) instead of O(V^3) for full betweenness.
- `pdb_approx_closeness(graph_name, sample_size)` -- Approximate closeness centrality via landmark-based estimation.

### Centralization & Ranking

- `pdb_degree_centralization(graph_name)` -- Measures how centralized the overall graph is (0=uniform, 1=star topology).
- `pdb_centralization_report(graph_name)` -- Comprehensive centralization report across multiple centrality measures.
- `pdb_centrality_ranking(graph_name, algorithm)` -- Unified interface to run any centrality algorithm and return ranked results.
- `pdb_top_nodes(graph_name, algorithm, k)` -- Returns the top-k nodes by the specified centrality measure.

### Extended Centrality

- `pdb_decay_centrality(graph_name, delta)` -- Centrality where influence decays exponentially with distance. Tunable decay parameter.
- `pdb_load_centrality(graph_name)` -- Fraction of shortest paths through each node, similar to betweenness but normalized differently.

## Architecture

Each centrality algorithm operates on the adjacency structure stored in PlexariDB's `edges` table. The general pattern is:

1. Load the graph into an in-memory adjacency list via SPI queries
2. Run the centrality computation (power iteration for eigenvector/Katz/HITS, BFS for harmonic/closeness, sampling for approximate variants)
3. Return results as a set-returning function (SRF) with `(node_id, score)` tuples

The approximate algorithms (`approx_betweenness`, `approx_closeness`) use random sampling to provide estimates suitable for large graphs where exact computation is infeasible.

`centrality_ranking.c` provides a unified dispatch layer that routes to specific algorithms by name, enabling a single SQL interface for all centrality measures.
