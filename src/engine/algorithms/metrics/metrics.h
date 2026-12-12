/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * PlexariDB Metrics Module
 * =========================
 * Graph metrics and statistics: density, diameter, entropy,
 * assortativity, reciprocity, rich club, motif counting,
 * structural holes, curvature, efficiency, and more.
 */

#ifndef PLEXARIDB_METRICS_H
#define PLEXARIDB_METRICS_H

#include "plexaridb.h"

/* graph_density.c */
extern Datum pdb_avg_degree(PG_FUNCTION_ARGS);
extern Datum pdb_graph_info(PG_FUNCTION_ARGS);

/* graph_diameter.c */
extern Datum pdb_eccentricity(PG_FUNCTION_ARGS);

/* graph_entropy.c */
extern Datum pdb_degree_entropy(PG_FUNCTION_ARGS);
extern Datum pdb_graph_entropy(PG_FUNCTION_ARGS);

/* assortativity.c */
extern Datum pdb_degree_assortativity(PG_FUNCTION_ARGS);
extern Datum pdb_degree_correlation(PG_FUNCTION_ARGS);

/* reciprocity.c */
extern Datum pdb_reciprocity(PG_FUNCTION_ARGS);
extern Datum pdb_node_reciprocity(PG_FUNCTION_ARGS);
extern Datum pdb_dyad_census(PG_FUNCTION_ARGS);

/* rich_club.c */
extern Datum pdb_rich_club_coefficient(PG_FUNCTION_ARGS);
extern Datum pdb_rich_club_spectrum(PG_FUNCTION_ARGS);

/* motif_counting.c */
extern Datum pdb_motif_counts(PG_FUNCTION_ARGS);
extern Datum pdb_count_squares(PG_FUNCTION_ARGS);

/* structural_holes.c */
extern Datum pdb_structural_holes(PG_FUNCTION_ARGS);
extern Datum pdb_burt_constraint(PG_FUNCTION_ARGS);

/* graph_curvature.c */
extern Datum pdb_ollivier_ricci(PG_FUNCTION_ARGS);
extern Datum pdb_forman_ricci(PG_FUNCTION_ARGS);

/* graph_stats.c */
extern Datum pdb_graph_summary(PG_FUNCTION_ARGS);
extern Datum pdb_degree_distribution(PG_FUNCTION_ARGS);
extern Datum pdb_degree_histogram(PG_FUNCTION_ARGS);

/* graph_metrics.c */
extern Datum pdb_graph_health(PG_FUNCTION_ARGS);
extern Datum pdb_connectivity_summary(PG_FUNCTION_ARGS);

/* edge_scoring.c */
extern Datum pdb_edge_score(PG_FUNCTION_ARGS);
extern Datum pdb_triad_closure_score(PG_FUNCTION_ARGS);

/* edge_metrics.c */
extern Datum pdb_edge_embeddedness(PG_FUNCTION_ARGS);
extern Datum pdb_edge_clustering(PG_FUNCTION_ARGS);

/* local_efficiency.c */
extern Datum pdb_local_efficiency(PG_FUNCTION_ARGS);
extern Datum pdb_avg_local_efficiency(PG_FUNCTION_ARGS);
extern Datum pdb_node_vulnerability(PG_FUNCTION_ARGS);

/* graph_boundary.c */
extern Datum pdb_boundary_nodes(PG_FUNCTION_ARGS);
extern Datum pdb_periphery_analysis(PG_FUNCTION_ARGS);

/* graph_polynomials.c */
extern Datum pdb_characteristic_polynomial(PG_FUNCTION_ARGS);
extern Datum pdb_spanning_tree_count(PG_FUNCTION_ARGS);

/* structural_features.c */
extern Datum pdb_structural_features(PG_FUNCTION_ARGS);
extern Datum pdb_graph_features(PG_FUNCTION_ARGS);

/* network_signature.c */
extern Datum pdb_degree_moments(PG_FUNCTION_ARGS);
extern Datum pdb_network_profile(PG_FUNCTION_ARGS);

/* degree_sequence.c */
extern Datum pdb_degree_cdf(PG_FUNCTION_ARGS);
extern Datum pdb_power_law_fit(PG_FUNCTION_ARGS);

/* graphlet_counting.c */
extern Datum pdb_graphlet_degree_vector(PG_FUNCTION_ARGS);
extern Datum pdb_graphlet_frequency(PG_FUNCTION_ARGS);

/* distance_distribution.c */
extern Datum pdb_distance_distribution(PG_FUNCTION_ARGS);
extern Datum pdb_hop_plot(PG_FUNCTION_ARGS);

/* neighborhood_diversity.c */
extern Datum pdb_neighborhood_diversity(PG_FUNCTION_ARGS);
extern Datum pdb_neighbor_mixing(PG_FUNCTION_ARGS);

#endif /* PLEXARIDB_METRICS_H */
