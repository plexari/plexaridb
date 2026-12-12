# Embedding Module

Graph embedding, spectral analysis, graph kernels, and GraphRAG integration for PlexariDB property graphs.

## Functions

### Node Embeddings

- `pdb_node2vec_walks(graph_name, p, q, walk_length, num_walks)` -- Generates biased random walks for node2vec. Parameters p (return) and q (in-out) control BFS vs. DFS bias.
- `pdb_node2vec_cooccurrence(graph_name, p, q, window_size)` -- Builds a co-occurrence matrix from node2vec walks for downstream embedding.
- `pdb_node_embedding(graph_name, dimensions)` -- Computes node embeddings using a combination of structural and property features.
- `pdb_structural_embedding(graph_name, dimensions)` -- Embeddings based purely on graph topology (degree, centrality, neighborhood structure).
- `pdb_property_embedding(graph_name, properties, dimensions)` -- Embeddings combining node properties with structural context.

### Spectral Analysis

- `pdb_algebraic_connectivity(graph_name)` -- Second-smallest eigenvalue of the Laplacian. Measures how well-connected the graph is.
- `pdb_spectral_gap(graph_name)` -- Gap between first and second eigenvalues. Relates to mixing time of random walks.
- `pdb_laplacian_spectrum(graph_name, k)` -- First k eigenvalues of the graph Laplacian.

### Spectral Clustering

- `pdb_fiedler_vector(graph_name)` -- Eigenvector corresponding to algebraic connectivity. Provides a natural graph bisection.
- `pdb_spectral_partition(graph_name, k)` -- Partitions graph into k clusters using spectral methods.

### Graph Kernels

- `pdb_wl_features(graph_name, iterations)` -- Weisfeiler-Leman feature extraction. Produces label histograms for graph classification kernels.
- `pdb_walk_kernel(graph_name, max_length)` -- Random walk kernel features for graph-level comparison.

### GraphRAG (Retrieval-Augmented Generation)

- `pdb_graphrag_chunk_text(text, chunk_size)` -- Splits text into chunks suitable for graph-based RAG indexing.
- `pdb_graphrag_search(graph_name, query, k)` -- Graph-aware semantic search combining structural context with text similarity.
- `pdb_graphrag_extract_keywords(text)` -- Extracts keywords from text for graph construction in RAG pipelines.
- `pdb_semantic_expand(graph_name, node_id, hops)` -- Expands a query context by traversing the knowledge graph, gathering related entities for RAG augmentation.

### Graph Wavelets

- `pdb_wavelet_coefficients(graph_name, scale)` -- Spectral graph wavelet coefficients at a given scale. Captures multi-scale structure.
- `pdb_wavelet_energy(graph_name)` -- Energy distribution across wavelet scales.

### Topological Data Analysis

- `pdb_persistence_diagram(graph_name)` -- Computes persistence diagram (birth/death pairs of topological features). Identifies robust structural features.
- `pdb_betti_numbers(graph_name)` -- Betti numbers: connected components (b0), loops (b1), cavities (b2).

### Embedding Quality

- `pdb_embedding_distortion(graph_name, embedding_table)` -- Measures how well an embedding preserves graph distances. Lower distortion is better.
- `pdb_neighborhood_preservation(graph_name, embedding_table, k)` -- Fraction of k-nearest graph neighbors preserved in the embedding space.

## Architecture

Spectral methods (`spectral.c`, `spectral_clustering.c`) compute eigenvalues and eigenvectors of the graph Laplacian matrix using power iteration or Lanczos methods. These are limited to moderate-sized graphs (up to ~50K nodes) due to memory requirements.

Node2vec (`node2vec.c`) generates random walks that are then processed externally (or via co-occurrence matrix) to produce embeddings. The walk generation runs entirely in PostgreSQL, with parameters p and q controlling the walk behavior.

GraphRAG functions (`graphrag.c`) provide in-database building blocks for retrieval-augmented generation pipelines: text chunking, keyword extraction, and graph-aware search that combines structural proximity with semantic similarity.

Topological data analysis (`persistence_homology.c`) uses filtration-based methods to compute persistent homology, identifying structural features that persist across multiple scales.
