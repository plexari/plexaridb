/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * PlexariDB Centrality Module
 * ===========================
 * Graph centrality algorithms for ranking node importance.
 *
 * Includes eigenvector, harmonic, Katz, ArticleRank, HITS,
 * betweenness (approximate), closeness (approximate), degree
 * centralization, decay centrality, and load centrality.
 */

#ifndef PLEXARIDB_CENTRALITY_H
#define PLEXARIDB_CENTRALITY_H

#include "plexaridb.h"

/* eigenvector_centrality.c */
extern Datum pdb_eigenvector_centrality(PG_FUNCTION_ARGS);

/* harmonic_centrality.c */
extern Datum pdb_harmonic_centrality(PG_FUNCTION_ARGS);

/* katz_centrality.c */
extern Datum pdb_katz_centrality(PG_FUNCTION_ARGS);

/* article_rank.c */
extern Datum pdb_article_rank(PG_FUNCTION_ARGS);
extern Datum pdb_article_rank_stream(PG_FUNCTION_ARGS);

/* hits.c */
extern Datum pdb_hits(PG_FUNCTION_ARGS);

/* approx_centrality.c */
extern Datum pdb_approx_betweenness(PG_FUNCTION_ARGS);
extern Datum pdb_approx_closeness(PG_FUNCTION_ARGS);

/* graph_centralization.c */
extern Datum pdb_degree_centralization(PG_FUNCTION_ARGS);
extern Datum pdb_centralization_report(PG_FUNCTION_ARGS);

/* centrality_ranking.c */
extern Datum pdb_centrality_ranking(PG_FUNCTION_ARGS);
extern Datum pdb_top_nodes(PG_FUNCTION_ARGS);

/* centrality_ext.c */
extern Datum pdb_decay_centrality(PG_FUNCTION_ARGS);
extern Datum pdb_load_centrality(PG_FUNCTION_ARGS);

#endif /* PLEXARIDB_CENTRALITY_H */
