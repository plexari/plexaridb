/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * PlexariDB Embedding Module
 * ===========================
 * Graph embeddings, spectral analysis, graph kernels, semantic neighbour
 * expansion over vector embeddings, topological data analysis, and
 * embedding quality metrics.
 */

#ifndef PLEXARIDB_EMBEDDING_H
#define PLEXARIDB_EMBEDDING_H

#include "plexaridb.h"

/* node2vec.c */
extern Datum pdb_node2vec_walks(PG_FUNCTION_ARGS);
extern Datum pdb_node2vec_cooccurrence(PG_FUNCTION_ARGS);

/* node_embedding.c */
extern Datum pdb_node_embedding(PG_FUNCTION_ARGS);
extern Datum pdb_structural_embedding(PG_FUNCTION_ARGS);
extern Datum pdb_property_embedding(PG_FUNCTION_ARGS);

/* spectral.c */
extern Datum pdb_algebraic_connectivity(PG_FUNCTION_ARGS);
extern Datum pdb_spectral_gap(PG_FUNCTION_ARGS);
extern Datum pdb_laplacian_spectrum(PG_FUNCTION_ARGS);

/* spectral_clustering.c */
extern Datum pdb_fiedler_vector(PG_FUNCTION_ARGS);
extern Datum pdb_spectral_partition(PG_FUNCTION_ARGS);

/* graph_kernel.c */
extern Datum pdb_wl_features(PG_FUNCTION_ARGS);
extern Datum pdb_walk_kernel(PG_FUNCTION_ARGS);

/* hybrid_search.c */
extern Datum pdb_semantic_expand(PG_FUNCTION_ARGS);

/* graph_wavelets.c */
extern Datum pdb_wavelet_coefficients(PG_FUNCTION_ARGS);
extern Datum pdb_wavelet_energy(PG_FUNCTION_ARGS);

/* persistence_homology.c */
extern Datum pdb_persistence_diagram(PG_FUNCTION_ARGS);
extern Datum pdb_betti_numbers(PG_FUNCTION_ARGS);

/* embedding_quality.c */
extern Datum pdb_embedding_distortion(PG_FUNCTION_ARGS);
extern Datum pdb_neighborhood_preservation(PG_FUNCTION_ARGS);

#endif /* PLEXARIDB_EMBEDDING_H */
