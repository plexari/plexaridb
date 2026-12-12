/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * util.h — the SQL-callable utility functions
 *
 * Declares the functions for graph generators, sampling, sparsification,
 * subgraph operations, transformations, coarsening, compression, temporal
 * analysis and hypergraphs.  Each group is defined in the .c file named
 * above it.
 */

#ifndef PLEXARIDB_UTIL_H
#define PLEXARIDB_UTIL_H

#include "plexaridb.h"

/* graph_generators.c */
extern Datum pdb_generate_random_graph(PG_FUNCTION_ARGS);
extern Datum pdb_generate_complete_graph(PG_FUNCTION_ARGS);
extern Datum pdb_generate_path_graph(PG_FUNCTION_ARGS);
extern Datum pdb_generate_star_graph(PG_FUNCTION_ARGS);
extern Datum pdb_generate_cycle_graph(PG_FUNCTION_ARGS);

/* graph_sampling.c */
extern Datum pdb_random_node_sample(PG_FUNCTION_ARGS);
extern Datum pdb_snowball_sample(PG_FUNCTION_ARGS);

/* graph_sparsification.c */
extern Datum pdb_random_edge_sparsify(PG_FUNCTION_ARGS);
extern Datum pdb_sparsification_quality(PG_FUNCTION_ARGS);

/* subgraph.c */
extern Datum pdb_induced_subgraph(PG_FUNCTION_ARGS);
extern Datum pdb_ego_graph(PG_FUNCTION_ARGS);
extern Datum pdb_neighborhood_size(PG_FUNCTION_ARGS);
extern Datum pdb_project_subgraph(PG_FUNCTION_ARGS);
extern Datum pdb_project_subgraph_from_nodes(PG_FUNCTION_ARGS);
extern Datum pdb_drop_subgraph(PG_FUNCTION_ARGS);
extern Datum pdb_subgraph_stats(PG_FUNCTION_ARGS);

/* graph_complement.c */
extern Datum pdb_graph_complement(PG_FUNCTION_ARGS);
extern Datum pdb_complement_edge_count(PG_FUNCTION_ARGS);
extern Datum pdb_is_self_complementary(PG_FUNCTION_ARGS);

/* graph_compression.c */
extern Datum pdb_structural_equivalence(PG_FUNCTION_ARGS);
extern Datum pdb_compression_stats(PG_FUNCTION_ARGS);

/* graph_transform.c */
extern Datum pdb_line_graph(PG_FUNCTION_ARGS);
extern Datum pdb_graph_power(PG_FUNCTION_ARGS);

/* graph_union.c */
extern Datum pdb_edge_jaccard(PG_FUNCTION_ARGS);
extern Datum pdb_graph_edit_distance(PG_FUNCTION_ARGS);

/* graph_coarsening.c */
extern Datum pdb_heavy_edge_coarsen(PG_FUNCTION_ARGS);
extern Datum pdb_coarsening_quality(PG_FUNCTION_ARGS);

/* temporal_graph.c */
extern Datum pdb_temporal_degree(PG_FUNCTION_ARGS);
extern Datum pdb_growth_analysis(PG_FUNCTION_ARGS);

/* weighted_graph.c */
extern Datum pdb_node_strength(PG_FUNCTION_ARGS);
extern Datum pdb_weighted_clustering(PG_FUNCTION_ARGS);

/* hypergraph.c */
extern Datum pdb_hyperedge_detect(PG_FUNCTION_ARGS);
extern Datum pdb_hypergraph_degree(PG_FUNCTION_ARGS);

#endif /* PLEXARIDB_UTIL_H */
