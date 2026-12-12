# Structure Module

Graph structure analysis algorithms for PlexariDB property graphs. This is the largest module, covering connectivity, coloring, planarity, cliques, topological ordering, isomorphism, and many other structural properties.

## Functions

### Connectivity

- `pdb_connected_components(graph_name)` -- Assigns each node to its weakly connected component.
- `pdb_component_count(graph_name)` -- Returns the number of connected components.
- `pdb_component_sizes(graph_name)` -- Returns the size of each component.
- `pdb_wcc_init(graph_name)` / `pdb_wcc_add_node` / `pdb_wcc_add_edge` / `pdb_wcc_lookup` / `pdb_wcc_state` -- Incremental union-find connected components (streaming API).
- `pdb_strongly_connected_components(graph_name)` -- Tarjan's algorithm for directed graphs.
- `pdb_vertex_connectivity(graph_name)` -- Minimum number of nodes whose removal disconnects the graph.
- `pdb_min_vertex_separator(graph_name)` -- Finds a minimum vertex cut set.
- `pdb_biconnected_components(graph_name)` -- Decomposes graph into maximal biconnected subgraphs.
- `pdb_block_cut_tree(graph_name)` -- Block-cut tree representation of biconnected structure.

### Bridges and Articulation Points

- `pdb_find_bridges(graph_name)` -- Edges whose removal disconnects the graph. Uses Tarjan's bridge-finding algorithm.
- `pdb_find_articulation_points(graph_name)` -- Nodes whose removal disconnects the graph.

### Bipartiteness

- `pdb_is_bipartite(graph_name)` -- Tests whether the graph is 2-colorable.
- `pdb_bipartite_sets(graph_name)` -- Returns the two partitions if bipartite.
- `pdb_bipartite_matching(graph_name)` -- Maximum matching in a bipartite graph (Hopcroft-Karp).
- `pdb_bipartite_matching_size(graph_name)` -- Size of the maximum bipartite matching.

### Graph Coloring

- `pdb_graph_coloring(graph_name, strategy)` -- Assigns colors to nodes such that no adjacent nodes share a color.
- `pdb_chromatic_number(graph_name)` -- Minimum number of colors needed (exact or heuristic).
- `pdb_edge_coloring(graph_name)` -- Assigns colors to edges such that no incident edges share a color.
- `pdb_chromatic_index(graph_name)` -- Minimum number of edge colors needed.

### Cycles and DAGs

- `pdb_has_cycle(graph_name)` -- Tests whether the graph contains any cycle.
- `pdb_graph_girth(graph_name)` -- Length of the shortest cycle.
- `pdb_topological_sort(graph_name)` -- Linear ordering of vertices in a DAG.
- `pdb_is_dag(graph_name)` -- Tests whether the directed graph is acyclic.
- `pdb_longest_path_dag(graph_name)` -- Longest path in a DAG (critical path).
- `pdb_dag_levels(graph_name)` -- Assigns depth levels to DAG nodes.

### Cliques

- `pdb_find_cliques(graph_name, min_size)` -- Enumerates all maximal cliques (Bron-Kerbosch).
- `pdb_maximum_clique_size(graph_name)` -- Size of the largest clique.

### Planarity

- `pdb_planarity_test(graph_name)` -- Tests whether the graph can be drawn without edge crossings.
- `pdb_face_count(graph_name)` -- Number of faces in a planar embedding (Euler's formula).

### Isomorphism

- `pdb_graph_hash(graph_name)` -- Hash-based graph fingerprint for fast isomorphism rejection.
- `pdb_weisfeiler_leman(graph_name, iterations)` -- Weisfeiler-Leman color refinement for approximate isomorphism testing.

### Transitive Closure and Reachability

- `pdb_transitive_closure(graph_name)` -- Computes the full transitive closure as edge pairs.
- `pdb_can_reach(graph_name, source, target)` -- Fast reachability test between two nodes.

### Graph Condensation

- `pdb_scc_members(graph_name)` -- Lists members of each strongly connected component.
- `pdb_condensation_edges(graph_name)` -- Edges of the DAG formed by collapsing SCCs.

### Decomposition

- `pdb_tree_decomposition(graph_name)` -- Computes a tree decomposition (useful for exact algorithms on bounded-treewidth graphs).
- `pdb_modular_decomposition(graph_name)` -- Decomposes graph into modules (sets of nodes with identical external connections).

### Symmetry

- `pdb_orbit_partition(graph_name)` -- Partitions nodes into orbits under graph automorphisms.
- `pdb_symmetry_measure(graph_name)` -- Quantifies overall graph symmetry.

### Special Graph Recognition

- `pdb_is_eulerian(graph_name)` -- Tests for Eulerian circuit/path existence.
- `pdb_eulerian_path(graph_name)` -- Finds an Eulerian path or circuit if one exists.
- `pdb_is_chordal(graph_name)` -- Tests whether every cycle of length 4+ has a chord.
- `pdb_perfect_elimination_ordering(graph_name)` -- PEO for chordal graphs (enables efficient exact algorithms).
- `pdb_is_tree(graph_name)` -- Tests whether the graph is a tree.
- `pdb_tree_properties(graph_name)` -- Returns tree-specific metrics (height, diameter, leaf count).

### Feedback Sets

- `pdb_feedback_vertex_set(graph_name)` -- Minimum set of nodes whose removal makes the graph acyclic.
- `pdb_feedback_arc_set(graph_name)` -- Minimum set of edges whose removal makes the graph acyclic.

## Architecture

Structure algorithms are organized by concept, one file per algorithm family. Most use DFS-based traversal (Tarjan's algorithm for SCCs, bridges, articulation points, biconnected components) or BFS-based coloring (bipartiteness, graph coloring).

The connected components module includes both batch (`pdb_connected_components`) and incremental (`pdb_wcc_*`) interfaces. The incremental API uses a union-find data structure stored in PostgreSQL shared memory for streaming graph construction.

Algorithms load the graph into memory via SPI, compute results, and return them as SRFs. For expensive operations (clique enumeration, transitive closure), size limits prevent runaway computation on large graphs.
