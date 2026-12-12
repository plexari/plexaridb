/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Cosine Similarity
 * =================
 * Measures similarity between two vectors based on the cosine of the angle.
 *
 * Cosine similarity is widely used for:
 * - Content-based similarity (text, documents)
 * - Recommendation systems (user preferences, item features)
 * - Image similarity
 * - Any vector-based comparison
 *
 * Formula:
 *   cosine_sim(A, B) = (A · B) / (||A|| * ||B||)
 *                    = Σ(Ai * Bi) / (√Σ(Ai²) * √Σ(Bi²))
 *
 * Result range: [-1, 1]
 *   1 = identical direction
 *   0 = orthogonal (no similarity)
 *  -1 = opposite direction
 *
 * For graphs, cosine similarity can be computed over:
 * - Neighbor vectors (pdb_cosine_similarity_neighbors uses 0/1 vectors,
 *   so its result is |N(u) ∩ N(v)| / sqrt(|N(u)| * |N(v)|))
 * - Feature vectors (node attributes)
 * - Embedding vectors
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

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */
#include "pdb_args.h"

/* Forward declarations */
PG_FUNCTION_INFO_V1(pdb_cosine_similarity);
PG_FUNCTION_INFO_V1(pdb_cosine_similarity_neighbors);

/*
 * Compute cosine similarity between two float arrays
 */
static float8
compute_cosine(float4 *vec1, int32 len1, float4 *vec2, int32 len2)
{
    float8 dot_product = 0.0;
    float8 norm1 = 0.0;
    float8 norm2 = 0.0;
    int i;

    /* Vectors must be same length */
    if (len1 != len2)
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("vectors must have the same length: %d vs %d", len1, len2)));

    if (len1 == 0)
        return 0.0;  /* Empty vectors */

    /* Compute dot product and norms */
    for (i = 0; i < len1; i++) {
        dot_product += (float8)vec1[i] * (float8)vec2[i];
        norm1 += (float8)vec1[i] * (float8)vec1[i];
        norm2 += (float8)vec2[i] * (float8)vec2[i];
    }

    norm1 = sqrt(norm1);
    norm2 = sqrt(norm2);

    /* Handle zero vectors */
    if (norm1 == 0.0 || norm2 == 0.0)
        return 0.0;

    return dot_product / (norm1 * norm2);
}

/*
 * pdb_cosine_similarity
 *
 * Compute cosine similarity between two vectors.
 *
 * Parameters:
 *   vector1: First vector (REAL[])
 *   vector2: Second vector (REAL[])
 *
 * Returns:
 *   Cosine similarity [-1, 1] (REAL)
 */
Datum
pdb_cosine_similarity(PG_FUNCTION_ARGS)
{
    ArrayType *array1, *array2;
    float4 *vec1, *vec2;
    int32 len1, len2;
    float8 similarity;

    /* Get parameters */
    if (PG_ARGISNULL(0) || PG_ARGISNULL(1))
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("vectors cannot be NULL")));

    array1 = PG_GETARG_ARRAYTYPE_P(0);
    array2 = PG_GETARG_ARRAYTYPE_P(1);

    /* Extract vectors */
    vec1 = (float4 *) pdb_array_values(array1, FLOAT4OID, "the first vector", &len1);
    vec2 = (float4 *) pdb_array_values(array2, FLOAT4OID, "the second vector", &len2);

    /* Compute cosine similarity */
    similarity = compute_cosine(vec1, len1, vec2, len2);

    PG_RETURN_FLOAT4((float4)similarity);
}

/*
 * Get a node's neighbors as a binary vector over node_ids: element i is 1
 * when node_ids[i] is a neighbor and 0 otherwise.  Neighbors not in
 * node_ids are left out.
 */
static float4 *
get_neighbor_vector(int64 node_id, int64 *node_ids, int32 node_count, bool outgoing, bool incoming)
{
    StringInfoData query;
    int ret, i, j;
    float4 *vector;
    int gid = get_current_graph_id();

    /* Initialize vector to all zeros */
    vector = (float4 *) palloc_extended(node_count * sizeof(float4), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    /* With both directions asked for, read the neighbors from the graph
     * store through GraphView, which answers undirected.  One direction,
     * or no graph store, takes the SQL below. */
    if (outgoing && incoming)
    {
        GraphView *gv = graphview_default();
        if (gv != NULL)
        {
            int32 nc = 0;
            int64 *nb = graphview_get_distinct_neighbors(gv, node_id, &nc);
            int k;

            if (!nb)
                return vector;

            for (k = 0; k < nc; k++)
            {
                int64 nb_id = nb[k];

                CHECK_FOR_INTERRUPTS();
                for (j = 0; j < node_count; j++)
                {
                    if (node_ids[j] == nb_id)
                    {
                        vector[j] = 1.0;
                        break;
                    }
                }
            }
            return vector;
        }
    }

    initStringInfo(&query);

    /* Build query */
    if (outgoing && incoming) {
        appendStringInfoString(&query,
            "SELECT DISTINCT e.to_node AS neighbor "
            "FROM pdb_edges_undirected e ");
        pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
        appendStringInfo(&query,
            "WHERE e.from_node = " INT64_FORMAT,
            node_id);
    } else if (outgoing) {
        appendStringInfoString(&query,
            "SELECT DISTINCT e.to_node AS neighbor FROM pdb_edges e ");
        pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
        appendStringInfo(&query,
            "WHERE e.from_node = " INT64_FORMAT,
            node_id);
    } else if (incoming) {
        appendStringInfoString(&query,
            "SELECT DISTINCT e.from_node AS neighbor FROM pdb_edges e ");
        pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
        appendStringInfo(&query,
            "WHERE e.to_node = " INT64_FORMAT,
            node_id);
    } else {
        elog(ERROR, "At least one direction must be true");
    }

    ret = SPI_execute(query.data, true, 0);
    pfree(query.data);

    if (ret != SPI_OK_SELECT)
        elog(ERROR, "SPI_execute failed");

    /* Mark neighbors in vector */
    for (i = 0; i < SPI_processed; i++) {
        bool isnull;

        CHECK_FOR_INTERRUPTS();
        HeapTuple tuple = SPI_tuptable->vals[i];
        int64 neighbor_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));

        if (isnull)
            continue;

        /* Find neighbor in node list */
        for (j = 0; j < node_count; j++) {
            if (node_ids[j] == neighbor_id) {
                vector[j] = 1.0;
                break;
            }
        }
    }

    return vector;
}

/*
 * pdb_cosine_similarity_neighbors
 *
 * Compute cosine similarity between two nodes based on their neighbor vectors.
 * Each node is represented as a binary vector where position i is 1 if node i
 * is a neighbor, 0 otherwise.
 *
 * Parameters:
 *   node1_id: First node ID
 *   node2_id: Second node ID
 *   node_ids: Array of all node IDs (defines vector space)
 *   direction: 'both' (default), 'outgoing', or 'incoming'
 *
 * Returns:
 *   Cosine similarity [0, 1] (REAL)
 */
Datum
pdb_cosine_similarity_neighbors(PG_FUNCTION_ARGS)
{
    int64 node1_id, node2_id;
    ArrayType *node_array;
    int64 *node_ids;
    int32 node_count;
    text *direction_text;
    char *direction;
    bool outgoing = true;
    bool incoming = true;

    float4 *vec1 = NULL;
    float4 *vec2 = NULL;
    float8 similarity;

    /* Get parameters */
    node1_id = PG_GETARG_INT64(0);
    node2_id = PG_GETARG_INT64(1);

    if (PG_ARGISNULL(2))
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("node_ids array cannot be NULL")));

    node_array = PG_GETARG_ARRAYTYPE_P(2);
    node_ids = (int64 *) pdb_array_values(node_array, INT8OID, "node_ids", &node_count);

    /* Get direction */
    if (!PG_ARGISNULL(3)) {
        direction_text = PG_GETARG_TEXT_PP(3);
        direction = pdb_direction_text(direction_text, PDB_DIRECTION_WORDS_LONG);

        if (strcmp(direction, "outgoing") == 0) {
            outgoing = true;
            incoming = false;
        } else if (strcmp(direction, "incoming") == 0) {
            outgoing = false;
            incoming = true;
        } else if (strcmp(direction, "both") != 0) {
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("direction must be 'both', 'outgoing', or 'incoming'")));
        }
    }

    /* Same node */
    if (node1_id == node2_id) {
        PG_RETURN_FLOAT4(1.0);
    }

    /* Connect to SPI */
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Get neighbor vectors */
    vec1 = get_neighbor_vector(node1_id, node_ids, node_count, outgoing, incoming);
    vec2 = get_neighbor_vector(node2_id, node_ids, node_count, outgoing, incoming);

    /* Compute cosine similarity */
    similarity = compute_cosine(vec1, node_count, vec2, node_count);

    /* Cleanup */
    pfree(vec1);
    pfree(vec2);

    SPI_finish();

    PG_RETURN_FLOAT4((float4)similarity);
}
