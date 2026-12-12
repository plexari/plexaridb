/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * PlexariDB Structure Module
 * ===========================
 * Graph structure analysis: components, bridges, bipartiteness,
 * coloring, cycles, planarity, cliques, topological sort,
 * isomorphism, connectivity, decomposition, and more.
 */

#ifndef PLEXARIDB_STRUCTURE_H
#define PLEXARIDB_STRUCTURE_H

#include "plexaridb.h"

/* connected_components.c */
extern Datum pdb_connected_components(PG_FUNCTION_ARGS);
extern Datum pdb_component_count(PG_FUNCTION_ARGS);
extern Datum pdb_component_sizes(PG_FUNCTION_ARGS);
extern Datum pdb_wcc_init(PG_FUNCTION_ARGS);
extern Datum pdb_wcc_add_node(PG_FUNCTION_ARGS);
extern Datum pdb_wcc_add_edge(PG_FUNCTION_ARGS);
extern Datum pdb_wcc_lookup(PG_FUNCTION_ARGS);

#include "pdb_neighbours.h"     /* PdbAdjMode */

/* directed_adjacency.c: the scope's graph as adjacency lists, read once */
typedef struct DirectedAdjacency
{
    int64      *node_ids;       /* ascending */
    int32       node_count;
    int64      *out_start;      /* node_count + 1 offsets into out_adj */
    int32      *out_adj;        /* neighbours as node indexes, ascending and distinct per node */
    int64       edge_count;     /* entries in out_adj */
} DirectedAdjacency;

extern void pdb_adjacency_load(DirectedAdjacency *adj, PdbAdjMode mode,
                               const int64 *ids, int32 id_count);
extern void pdb_directed_adjacency_load(DirectedAdjacency *adj);
extern bool pdb_adjacency_load_store_out(DirectedAdjacency *adj, const int64 *ids,
                                         int32 id_count);

/* graph_condensation.c: Tarjan over the adjacency, iteratively; scc_id per node index, components numbered as they close; returns the count */
extern int32 pdb_tarjan_scc(const DirectedAdjacency *adj, int32 *scc_id);

/* bipartite.c: two-colour every component (colors[i] 0 or 1); false at an odd cycle */
extern bool pdb_bipartite_color(const DirectedAdjacency *adj, int32 *colors);
extern int32 pdb_directed_adjacency_index(const DirectedAdjacency *adj, int64 node_id);

/* strongly_connected_components.c */
extern Datum pdb_strongly_connected_components(PG_FUNCTION_ARGS);

/* bridges_articulation.c */
extern Datum pdb_find_bridges(PG_FUNCTION_ARGS);
extern Datum pdb_find_articulation_points(PG_FUNCTION_ARGS);

/* bipartite.c */
extern Datum pdb_is_bipartite(PG_FUNCTION_ARGS);
extern Datum pdb_bipartite_sets(PG_FUNCTION_ARGS);

/* bipartite_matching.c */
extern Datum pdb_bipartite_matching(PG_FUNCTION_ARGS);
extern Datum pdb_bipartite_matching_size(PG_FUNCTION_ARGS);

/* graph_coloring.c */
extern Datum pdb_graph_coloring(PG_FUNCTION_ARGS);
extern Datum pdb_chromatic_number(PG_FUNCTION_ARGS);

/* edge_coloring.c */
extern Datum pdb_edge_coloring(PG_FUNCTION_ARGS);
extern Datum pdb_chromatic_index(PG_FUNCTION_ARGS);

/* cycle_detection.c */
extern Datum pdb_has_cycle(PG_FUNCTION_ARGS);
extern Datum pdb_graph_girth(PG_FUNCTION_ARGS);

/* planarity.c */
extern Datum pdb_planarity_test(PG_FUNCTION_ARGS);
extern Datum pdb_face_count(PG_FUNCTION_ARGS);

/* topological_sort.c */
extern Datum pdb_topological_sort(PG_FUNCTION_ARGS);
extern Datum pdb_is_dag(PG_FUNCTION_ARGS);

/* clique_detection.c */
extern Datum pdb_find_cliques(PG_FUNCTION_ARGS);
extern Datum pdb_maximum_clique_size(PG_FUNCTION_ARGS);

/* graph_isomorphism.c */
extern Datum pdb_graph_hash(PG_FUNCTION_ARGS);
extern Datum pdb_weisfeiler_leman(PG_FUNCTION_ARGS);

/* transitive_closure.c */
extern Datum pdb_transitive_closure(PG_FUNCTION_ARGS);
extern Datum pdb_can_reach(PG_FUNCTION_ARGS);

/* vertex_connectivity.c */
extern Datum pdb_vertex_connectivity(PG_FUNCTION_ARGS);
extern Datum pdb_min_vertex_separator(PG_FUNCTION_ARGS);

/* biconnected_components.c */
extern Datum pdb_biconnected_components(PG_FUNCTION_ARGS);
extern Datum pdb_block_cut_tree(PG_FUNCTION_ARGS);

/* graph_condensation.c */
extern Datum pdb_scc_members(PG_FUNCTION_ARGS);
extern Datum pdb_condensation_edges(PG_FUNCTION_ARGS);

/* graph_decomposition.c */
extern Datum pdb_tree_decomposition(PG_FUNCTION_ARGS);
extern Datum pdb_modular_decomposition(PG_FUNCTION_ARGS);

/* graph_symmetry.c */
extern Datum pdb_orbit_partition(PG_FUNCTION_ARGS);
extern Datum pdb_symmetry_measure(PG_FUNCTION_ARGS);

/* dag_analysis.c */
extern Datum pdb_longest_path_dag(PG_FUNCTION_ARGS);
extern Datum pdb_dag_levels(PG_FUNCTION_ARGS);

/* eulerian.c */
extern Datum pdb_is_eulerian(PG_FUNCTION_ARGS);
extern Datum pdb_eulerian_path(PG_FUNCTION_ARGS);

/* chordal.c */
extern Datum pdb_is_chordal(PG_FUNCTION_ARGS);
extern Datum pdb_perfect_elimination_ordering(PG_FUNCTION_ARGS);

/* tree_recognition.c */
extern Datum pdb_is_tree(PG_FUNCTION_ARGS);
extern Datum pdb_tree_properties(PG_FUNCTION_ARGS);

/* feedback_sets.c */
extern Datum pdb_feedback_vertex_set(PG_FUNCTION_ARGS);
extern Datum pdb_feedback_arc_set(PG_FUNCTION_ARGS);

#endif /* PLEXARIDB_STRUCTURE_H */
