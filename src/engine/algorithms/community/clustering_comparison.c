/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Clustering Comparison
 * =====================
 * Compare two community/clustering assignments using standard metrics.
 *
 * Provides:
 * - Normalized Mutual Information (NMI): information-theoretic measure
 * - Adjusted Rand Index (ARI): chance-corrected pairwise agreement
 *
 * Both metrics range from 0 (no agreement) to 1 (perfect agreement).
 * These are essential for evaluating community detection algorithms
 * against ground truth or comparing different algorithms.
 *
 * Use Cases:
 * - Evaluating community detection quality against ground truth
 * - Comparing Louvain vs Leiden vs Label Propagation results
 * - Measuring clustering stability across parameters
 *
 * References:
 * - Danon et al. (2005): "Comparing community structure identification"
 * - Hubert & Arabie (1985): "Comparing partitions"
 * - Vinh et al. (2010): "Information Theoretic Measures for Clusterings Comparison"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/array.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <math.h>
#include <string.h>

PG_FUNCTION_INFO_V1(pdb_nmi);
PG_FUNCTION_INFO_V1(pdb_adjusted_rand_index);

/*
 * Helper: build contingency table from two label arrays.
 * Returns the contingency matrix, row sums, col sums, and dimensions.
 */
static void
build_contingency(int32 *labels_a, int32 *labels_b, int n,
                  int64 **contingency, int64 **row_sums, int64 **col_sums,
                  int *num_a, int *num_b, MemoryContext ctx)
{
    int i, j;
    int32 max_a = 0, max_b = 0;
    int32 *unique_a, *unique_b;
    int na = 0, nb = 0;
    int *map_a, *map_b;
    int32 min_a = labels_a[0], min_b = labels_b[0];

    /* Find range of labels */
    for (i = 0; i < n; i++) {
        if (labels_a[i] > max_a) max_a = labels_a[i];
        if (labels_b[i] > max_b) max_b = labels_b[i];
        if (labels_a[i] < min_a) min_a = labels_a[i];
        if (labels_b[i] < min_b) min_b = labels_b[i];
    }

    /* Build unique label sets and mapping */
    unique_a = palloc_extended((max_a - min_a + 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    unique_b = palloc_extended((max_b - min_b + 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    map_a = palloc_extended((max_a - min_a + 1) * sizeof(int), MCXT_ALLOC_HUGE);
    map_b = palloc_extended((max_b - min_b + 1) * sizeof(int), MCXT_ALLOC_HUGE);

    memset(map_a, -1, (max_a - min_a + 1) * sizeof(int));
    memset(map_b, -1, (max_b - min_b + 1) * sizeof(int));

    for (i = 0; i < n; i++) {
        int idx_a = labels_a[i] - min_a;
        int idx_b = labels_b[i] - min_b;
        if (map_a[idx_a] < 0) {
            map_a[idx_a] = na;
            unique_a[na] = labels_a[i];
            na++;
        }
        if (map_b[idx_b] < 0) {
            map_b[idx_b] = nb;
            unique_b[nb] = labels_b[i];
            nb++;
        }
    }

    /* Build contingency table */
    *contingency = MemoryContextAllocZero(ctx, na * nb * sizeof(int64));
    *row_sums = MemoryContextAllocExtended(ctx, na * sizeof(int64), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    *col_sums = MemoryContextAllocExtended(ctx, nb * sizeof(int64), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    for (i = 0; i < n; i++) {
        int ra = map_a[labels_a[i] - min_a];
        int cb = map_b[labels_b[i] - min_b];
        (*contingency)[ra * nb + cb]++;
    }

    for (i = 0; i < na; i++) {
        CHECK_FOR_INTERRUPTS();
        for (j = 0; j < nb; j++) {
            (*row_sums)[i] += (*contingency)[i * nb + j];
            (*col_sums)[j] += (*contingency)[i * nb + j];
        }
    }

    *num_a = na;
    *num_b = nb;

    pfree(unique_a);
    pfree(unique_b);
    pfree(map_a);
    pfree(map_b);
}

/*
 * pdb_nmi
 *
 * Compute Normalized Mutual Information between two clustering assignments.
 *
 * Parameters:
 *   labels_a: INTEGER[] community labels for clustering A
 *   labels_b: INTEGER[] community labels for clustering B
 *
 * Both arrays must have the same length (one label per node).
 * Returns DOUBLE PRECISION in [0, 1].
 */
Datum
pdb_nmi(PG_FUNCTION_ARGS)
{
    ArrayType *arr_a = PG_GETARG_ARRAYTYPE_P(0);
    ArrayType *arr_b = PG_GETARG_ARRAYTYPE_P(1);
    Datum *elems_a, *elems_b;
    int na_elems, nb_elems;
    int32 *labels_a, *labels_b;
    int64 *contingency, *row_sums, *col_sums;
    int num_clusters_a, num_clusters_b;
    int i, j, n;
    float8 mi = 0.0, ha = 0.0, hb = 0.0, nmi_val;

    deconstruct_array(arr_a, INT4OID, 4, true, TYPALIGN_INT,
                      &elems_a, NULL, &na_elems);
    deconstruct_array(arr_b, INT4OID, 4, true, TYPALIGN_INT,
                      &elems_b, NULL, &nb_elems);

    if (na_elems != nb_elems)
        elog(ERROR, "nmi: label arrays must have the same length");

    n = na_elems;
    if (n == 0)
        PG_RETURN_FLOAT8(0.0);

    labels_a = palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE);
    labels_b = palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE);
    for (i = 0; i < n; i++) {
        labels_a[i] = DatumGetInt32(elems_a[i]);
        labels_b[i] = DatumGetInt32(elems_b[i]);
    }

    build_contingency(labels_a, labels_b, n,
                      &contingency, &row_sums, &col_sums,
                      &num_clusters_a, &num_clusters_b,
                      CurrentMemoryContext);

    /* Compute MI = sum_ij n_ij/N * log(N * n_ij / (a_i * b_j)) */
    for (i = 0; i < num_clusters_a; i++) {
        CHECK_FOR_INTERRUPTS();
        for (j = 0; j < num_clusters_b; j++) {
            int64 nij = contingency[i * num_clusters_b + j];
            if (nij > 0) {
                mi += ((float8)nij / n) *
                      log(((float8)n * nij) / ((float8)row_sums[i] * col_sums[j]));
            }
        }
    }

    /* Compute H(A) and H(B) */
    for (i = 0; i < num_clusters_a; i++) {
        if (row_sums[i] > 0) {
            float8 p = (float8)row_sums[i] / n;
            ha -= p * log(p);
        }
    }
    for (j = 0; j < num_clusters_b; j++) {
        if (col_sums[j] > 0) {
            float8 p = (float8)col_sums[j] / n;
            hb -= p * log(p);
        }
    }

    /* NMI = 2 * MI / (H(A) + H(B)) */
    if (ha + hb < 1e-15)
        nmi_val = 1.0;  /* Both are single-cluster → perfect agreement */
    else
        nmi_val = 2.0 * mi / (ha + hb);

    /* Clamp to [0, 1] for numerical stability */
    if (nmi_val < 0.0) nmi_val = 0.0;
    if (nmi_val > 1.0) nmi_val = 1.0;

    PG_RETURN_FLOAT8(nmi_val);
}

/*
 * pdb_adjusted_rand_index
 *
 * Compute the Adjusted Rand Index between two clustering assignments.
 *
 * Parameters:
 *   labels_a: INTEGER[] community labels for clustering A
 *   labels_b: INTEGER[] community labels for clustering B
 *
 * Returns DOUBLE PRECISION. 1.0 = perfect agreement, 0.0 = random,
 * can be negative for worse-than-random.
 */
Datum
pdb_adjusted_rand_index(PG_FUNCTION_ARGS)
{
    ArrayType *arr_a = PG_GETARG_ARRAYTYPE_P(0);
    ArrayType *arr_b = PG_GETARG_ARRAYTYPE_P(1);
    Datum *elems_a, *elems_b;
    int na_elems, nb_elems;
    int32 *labels_a, *labels_b;
    int64 *contingency, *row_sums, *col_sums;
    int num_clusters_a, num_clusters_b;
    int i, j, n;
    float8 sum_nij_c2 = 0.0, sum_ai_c2 = 0.0, sum_bj_c2 = 0.0;
    float8 index, expected, max_index, ari;

    deconstruct_array(arr_a, INT4OID, 4, true, TYPALIGN_INT,
                      &elems_a, NULL, &na_elems);
    deconstruct_array(arr_b, INT4OID, 4, true, TYPALIGN_INT,
                      &elems_b, NULL, &nb_elems);

    if (na_elems != nb_elems)
        elog(ERROR, "ari: label arrays must have the same length");

    n = na_elems;
    if (n <= 1)
        PG_RETURN_FLOAT8(1.0);

    labels_a = palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE);
    labels_b = palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE);
    for (i = 0; i < n; i++) {
        labels_a[i] = DatumGetInt32(elems_a[i]);
        labels_b[i] = DatumGetInt32(elems_b[i]);
    }

    build_contingency(labels_a, labels_b, n,
                      &contingency, &row_sums, &col_sums,
                      &num_clusters_a, &num_clusters_b,
                      CurrentMemoryContext);

    /* sum of C(n_ij, 2) */
    for (i = 0; i < num_clusters_a; i++) {
        CHECK_FOR_INTERRUPTS();
        for (j = 0; j < num_clusters_b; j++) {
            int64 nij = contingency[i * num_clusters_b + j];
            sum_nij_c2 += (float8)nij * (nij - 1) / 2.0;
        }
    }

    /* sum of C(a_i, 2) */
    for (i = 0; i < num_clusters_a; i++) {
        sum_ai_c2 += (float8)row_sums[i] * (row_sums[i] - 1) / 2.0;
    }

    /* sum of C(b_j, 2) */
    for (j = 0; j < num_clusters_b; j++) {
        sum_bj_c2 += (float8)col_sums[j] * (col_sums[j] - 1) / 2.0;
    }

    /* ARI = (index - expected) / (max_index - expected) */
    index = sum_nij_c2;
    expected = sum_ai_c2 * sum_bj_c2 / ((float8)n * (n - 1) / 2.0);
    max_index = (sum_ai_c2 + sum_bj_c2) / 2.0;

    if (fabs(max_index - expected) < 1e-15)
        ari = 1.0;  /* Edge case: both single cluster */
    else
        ari = (index - expected) / (max_index - expected);

    PG_RETURN_FLOAT8(ari);
}
