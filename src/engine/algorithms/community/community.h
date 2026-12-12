/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * PlexariDB Community Detection Module
 * =====================================
 * Algorithms for discovering community structure in graphs.
 *
 * Includes Leiden, Louvain, label propagation, modularity,
 * clique percolation, community quality metrics, core-periphery
 * detection, graph partitioning, overlap analysis, role extraction,
 * and clustering comparison measures.
 */

#ifndef PLEXARIDB_COMMUNITY_H
#define PLEXARIDB_COMMUNITY_H

#include "plexaridb.h"

/* leiden.c */
extern Datum pdb_leiden_communities(PG_FUNCTION_ARGS);

/* louvain.c */
extern Datum pdb_louvain_communities(PG_FUNCTION_ARGS);

/* label_propagation.c */
extern Datum pdb_label_propagation_communities(PG_FUNCTION_ARGS);

/* modularity.c */
extern Datum pdb_modularity(PG_FUNCTION_ARGS);
extern Datum pdb_modularity_components(PG_FUNCTION_ARGS);

/* clique_percolation.c */
extern Datum pdb_clique_percolation(PG_FUNCTION_ARGS);
extern Datum pdb_clique_membership(PG_FUNCTION_ARGS);

/* community_quality.c */
extern Datum pdb_conductance(PG_FUNCTION_ARGS);
extern Datum pdb_normalized_cut(PG_FUNCTION_ARGS);
extern Datum pdb_community_metrics(PG_FUNCTION_ARGS);

/* core_periphery.c */
extern Datum pdb_core_periphery(PG_FUNCTION_ARGS);
extern Datum pdb_core_periphery_quality(PG_FUNCTION_ARGS);

/* graph_partition.c */
extern Datum pdb_graph_partition(PG_FUNCTION_ARGS);
extern Datum pdb_graph_partition_cut(PG_FUNCTION_ARGS);

/* overlap_communities.c */
extern Datum pdb_overlap_communities(PG_FUNCTION_ARGS);
extern Datum pdb_overlap_analysis(PG_FUNCTION_ARGS);

/* community_bridges.c */
extern Datum pdb_inter_community_edges(PG_FUNCTION_ARGS);
extern Datum pdb_bridge_nodes(PG_FUNCTION_ARGS);

/* clustering_comparison.c */
extern Datum pdb_nmi(PG_FUNCTION_ARGS);
extern Datum pdb_adjusted_rand_index(PG_FUNCTION_ARGS);

/* role_extraction.c */
extern Datum pdb_role_features(PG_FUNCTION_ARGS);
extern Datum pdb_role_assignment(PG_FUNCTION_ARGS);

#endif /* PLEXARIDB_COMMUNITY_H */
