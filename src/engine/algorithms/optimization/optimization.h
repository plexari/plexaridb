/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * PlexariDB Optimization Module
 * ==============================
 * Graph optimization and combinatorial algorithms: Steiner tree,
 * TSP, VRP, vertex cover, dominating set, k-core, independent
 * set, matching, and algorithm cost estimation.
 */

#ifndef PLEXARIDB_OPTIMIZATION_H
#define PLEXARIDB_OPTIMIZATION_H

#include "plexaridb.h"

/* steiner_tree.c */
extern Datum pdb_steiner_tree(PG_FUNCTION_ARGS);
extern Datum pdb_steiner_tree_cost(PG_FUNCTION_ARGS);

/* tsp.c */
extern Datum pdb_tsp_tour(PG_FUNCTION_ARGS);
extern Datum pdb_tsp_cost(PG_FUNCTION_ARGS);

/* vrp.c */
extern Datum pdb_vrp_routes(PG_FUNCTION_ARGS);
extern Datum pdb_vrp_cost(PG_FUNCTION_ARGS);

/* vertex_cover.c */
extern Datum pdb_vertex_cover(PG_FUNCTION_ARGS);
extern Datum pdb_vertex_cover_size(PG_FUNCTION_ARGS);

/* dominating_set.c */
extern Datum pdb_dominating_set(PG_FUNCTION_ARGS);
extern Datum pdb_dominating_set_size(PG_FUNCTION_ARGS);

/* k_core.c */
extern Datum pdb_k_core(PG_FUNCTION_ARGS);
extern Datum pdb_core_numbers(PG_FUNCTION_ARGS);

/* independent_set.c */
extern Datum pdb_independent_set(PG_FUNCTION_ARGS);
extern Datum pdb_independent_set_size(PG_FUNCTION_ARGS);

/* graph_matching.c */
extern Datum pdb_max_matching(PG_FUNCTION_ARGS);
extern Datum pdb_matching_stats(PG_FUNCTION_ARGS);

/* hungarian.c */
extern Datum pdb_hungarian_matching(PG_FUNCTION_ARGS);
extern Datum pdb_hungarian_cost(PG_FUNCTION_ARGS);

/* algorithm_estimate.c */
extern Datum pdb_estimate(PG_FUNCTION_ARGS);
extern Datum pdb_estimate_all(PG_FUNCTION_ARGS);

#endif /* PLEXARIDB_OPTIMIZATION_H */
