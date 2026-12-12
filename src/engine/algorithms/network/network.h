/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * PlexariDB Network Module
 * =========================
 * Network flow, resilience, diffusion, influence propagation,
 * percolation, hierarchy, and motif analysis algorithms.
 */

#ifndef PLEXARIDB_NETWORK_H
#define PLEXARIDB_NETWORK_H

#include "plexaridb.h"

/* max_flow.c */
extern Datum pdb_max_flow(PG_FUNCTION_ARGS);
extern Datum pdb_min_cut(PG_FUNCTION_ARGS);

/* network_flow_ext.c */
extern Datum pdb_min_cost_flow(PG_FUNCTION_ARGS);
extern Datum pdb_flow_decomposition(PG_FUNCTION_ARGS);

/* minimum_spanning_tree.c */
extern Datum pdb_minimum_spanning_tree(PG_FUNCTION_ARGS);
extern Datum pdb_mst_total_weight(PG_FUNCTION_ARGS);

/* influence_maximization.c */
extern Datum pdb_influence_maximization(PG_FUNCTION_ARGS);

/* influence_propagation.c */
extern Datum pdb_independent_cascade(PG_FUNCTION_ARGS);
extern Datum pdb_linear_threshold(PG_FUNCTION_ARGS);
extern Datum pdb_sir_model(PG_FUNCTION_ARGS);

/* network_resilience.c */
extern Datum pdb_edge_connectivity(PG_FUNCTION_ARGS);
extern Datum pdb_network_robustness(PG_FUNCTION_ARGS);

/* network_robustness.c */
extern Datum pdb_targeted_attack(PG_FUNCTION_ARGS);
extern Datum pdb_fragmentation_curve(PG_FUNCTION_ARGS);

/* network_diffusion.c */
extern Datum pdb_heat_diffusion(PG_FUNCTION_ARGS);
extern Datum pdb_sir_simulation(PG_FUNCTION_ARGS);

/* diffusion_kernel.c */
extern Datum pdb_diffusion_distance(PG_FUNCTION_ARGS);
extern Datum pdb_commute_time(PG_FUNCTION_ARGS);

/* percolation.c */
extern Datum pdb_bond_percolation(PG_FUNCTION_ARGS);
extern Datum pdb_site_percolation(PG_FUNCTION_ARGS);
extern Datum pdb_percolation_threshold(PG_FUNCTION_ARGS);

/* flow_analysis.c */
extern Datum pdb_edge_betweenness(PG_FUNCTION_ARGS);
extern Datum pdb_bottleneck_edges(PG_FUNCTION_ARGS);

/* network_motifs.c */
extern Datum pdb_motif_census(PG_FUNCTION_ARGS);
extern Datum pdb_motif_participation(PG_FUNCTION_ARGS);

/* network_hierarchy.c */
extern Datum pdb_hierarchy_levels(PG_FUNCTION_ARGS);
extern Datum pdb_hierarchy_metrics(PG_FUNCTION_ARGS);

#endif /* PLEXARIDB_NETWORK_H */
