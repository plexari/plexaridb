/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * PlexariDB Similarity Module
 * ============================
 * Node similarity measures and link prediction algorithms.
 *
 * Includes Jaccard, cosine, Pearson, Adamic-Adar, SimRank,
 * link prediction, common neighbors, preferential attachment,
 * resource allocation, overlap/Dice coefficients, KNN graph
 * construction, and graph-level similarity measures.
 */

#ifndef PLEXARIDB_SIMILARITY_H
#define PLEXARIDB_SIMILARITY_H

#include "plexaridb.h"

/* jaccard_similarity.c */
extern Datum pdb_jaccard_similarity(PG_FUNCTION_ARGS);
extern Datum pdb_jaccard_similarity_pairs(PG_FUNCTION_ARGS);

/* cosine_similarity.c */
extern Datum pdb_cosine_similarity(PG_FUNCTION_ARGS);
extern Datum pdb_cosine_similarity_neighbors(PG_FUNCTION_ARGS);

/* pearson_similarity.c */
extern Datum pdb_pearson_similarity(PG_FUNCTION_ARGS);

/* adamic_adar.c */
extern Datum pdb_adamic_adar(PG_FUNCTION_ARGS);
extern Datum pdb_adamic_adar_pairs(PG_FUNCTION_ARGS);

/* simrank.c */
extern Datum pdb_simrank(PG_FUNCTION_ARGS);
extern Datum pdb_simrank_pair(PG_FUNCTION_ARGS);

/* link_prediction.c */
extern Datum pdb_link_prediction(PG_FUNCTION_ARGS);
extern Datum pdb_link_prediction_pair(PG_FUNCTION_ARGS);

/* common_neighbors.c */
extern Datum pdb_common_neighbors(PG_FUNCTION_ARGS);
extern Datum pdb_common_neighbors_pairs(PG_FUNCTION_ARGS);

/* preferential_attachment.c */
extern Datum pdb_preferential_attachment(PG_FUNCTION_ARGS);
extern Datum pdb_preferential_attachment_pairs(PG_FUNCTION_ARGS);

/* resource_allocation.c */
extern Datum pdb_resource_allocation(PG_FUNCTION_ARGS);
extern Datum pdb_resource_allocation_pairs(PG_FUNCTION_ARGS);

/* neighbor_overlap.c */
extern Datum pdb_overlap_coefficient(PG_FUNCTION_ARGS);
extern Datum pdb_dice_coefficient(PG_FUNCTION_ARGS);
extern Datum pdb_neighborhood_similarity(PG_FUNCTION_ARGS);

/* vertex_similarity.c */
extern Datum pdb_dice_similarity(PG_FUNCTION_ARGS);
extern Datum pdb_hub_promoted_similarity(PG_FUNCTION_ARGS);

/* node_similarity_matrix.c */
extern Datum pdb_cosine_similarity_matrix(PG_FUNCTION_ARGS);
extern Datum pdb_role_similarity(PG_FUNCTION_ARGS);

/* graph_similarity.c */
extern Datum pdb_graph_fingerprint(PG_FUNCTION_ARGS);
extern Datum pdb_degree_sequence(PG_FUNCTION_ARGS);

/* knn_graph.c */
extern Datum pdb_knn_graph(PG_FUNCTION_ARGS);
extern Datum pdb_filtered_knn(PG_FUNCTION_ARGS);

#endif /* PLEXARIDB_SIMILARITY_H */
