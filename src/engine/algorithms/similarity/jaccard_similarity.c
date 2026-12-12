/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Jaccard Similarity
 * ==================
 * Measures similarity between two nodes based on their neighbor overlap.
 *
 * The Jaccard similarity coefficient is defined as:
 *   J(A, B) = |A ∩ B| / |A ∪ B|
 *
 * For two nodes in a graph:
 *   J(u, v) = |neighbors(u) ∩ neighbors(v)| / |neighbors(u) ∪ neighbors(v)|
 *
 * Returns a value between 0 (no common neighbors) and 1 (identical neighbors).
 *
 * Use cases:
 * - Recommendation systems (similar users, similar items)
 * - Link prediction (high similarity → likely future connection)
 * - Community detection (group similar nodes)
 * - Deduplication (find duplicate entities)
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "executor/spi.h"
#include "utils/builtins.h"
#include "utils/array.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <string.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */
#include "pdb_args.h"

/* Forward declarations */
PG_FUNCTION_INFO_V1(pdb_jaccard_similarity);
PG_FUNCTION_INFO_V1(pdb_jaccard_similarity_pairs);

/*
 * Helper function to get neighbors of a node
 * Returns array of neighbor node IDs
 */
static int64 *
get_neighbors(int64 node_id, int32 *neighbor_count, bool outgoing, bool incoming)
{
    StringInfoData query;
    int ret;
    int64 *neighbors = NULL;
    int i;
    int gid = get_current_graph_id();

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
            if (nb && nc > 0)
            {
                neighbors = (int64 *) palloc_extended(nc * sizeof(int64), MCXT_ALLOC_HUGE);
                memcpy(neighbors, nb, nc * sizeof(int64));
                *neighbor_count = nc;
                return neighbors;
            }
            *neighbor_count = 0;
            return NULL;
        }
    }

    initStringInfo(&query);

    /* Build query based on direction */
    if (outgoing && incoming) {
        /* Both directions (undirected graph) */
        appendStringInfoString(&query,
            "SELECT DISTINCT e.to_node AS neighbor "
            "FROM pdb_edges_undirected e ");
        pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
        appendStringInfo(&query,
            "WHERE e.from_node = " INT64_FORMAT,
            node_id);
    } else if (outgoing) {
        /* Outgoing only */
        appendStringInfoString(&query,
            "SELECT DISTINCT e.to_node AS neighbor "
            "FROM pdb_edges e ");
        pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
        appendStringInfo(&query,
            "WHERE e.from_node = " INT64_FORMAT,
            node_id);
    } else if (incoming) {
        /* Incoming only */
        appendStringInfoString(&query,
            "SELECT DISTINCT e.from_node AS neighbor "
            "FROM pdb_edges e ");
        pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
        appendStringInfo(&query,
            "WHERE e.to_node = " INT64_FORMAT,
            node_id);
    } else {
        /* No direction specified - error */
        elog(ERROR, "At least one direction (outgoing or incoming) must be true");
    }

    ret = SPI_execute(query.data, true, 0);
    pfree(query.data);

    if (ret != SPI_OK_SELECT)
        elog(ERROR, "SPI_execute failed with code %d", ret);

    *neighbor_count = SPI_processed;

    if (*neighbor_count > 0) {
        neighbors = (int64 *) palloc_extended(*neighbor_count * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < *neighbor_count; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            neighbors[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));

            if (isnull)
                elog(ERROR, "Unexpected NULL neighbor");
        }
    }

    return neighbors;
}

/*
 * Compute Jaccard similarity between two sets of neighbors
 */
static float4
compute_jaccard(int64 *neighbors1, int32 count1, int64 *neighbors2, int32 count2)
{
    int intersection_count = 0;
    int union_count;
    int i, j;

    /* Count intersection */
    for (i = 0; i < count1; i++) {
        CHECK_FOR_INTERRUPTS();
        for (j = 0; j < count2; j++) {
            if (neighbors1[i] == neighbors2[j]) {
                intersection_count++;
                break;
            }
        }
    }

    /* Union = count1 + count2 - intersection */
    union_count = count1 + count2 - intersection_count;

    /* Handle edge cases */
    if (union_count == 0)
        return 0.0;  /* Both nodes have no neighbors */

    return (float4) intersection_count / (float4) union_count;
}

/*
 * pdb_jaccard_similarity
 *
 * Compute Jaccard similarity between two nodes.
 *
 * Parameters:
 *   node1_id: First node ID
 *   node2_id: Second node ID
 *   direction: 'both' (default), 'outgoing', or 'incoming'
 *
 * Returns:
 *   Jaccard similarity coefficient (0.0 to 1.0)
 */
Datum
pdb_jaccard_similarity(PG_FUNCTION_ARGS)
{
    int64 node1_id;
    int64 node2_id;
    text *direction_text;
    char *direction;
    bool outgoing = true;
    bool incoming = true;

    int64 *neighbors1 = NULL;
    int64 *neighbors2 = NULL;
    int32 count1 = 0;
    int32 count2 = 0;
    float4 similarity;

    /* Get parameters */
    node1_id = PG_GETARG_INT64(0);
    node2_id = PG_GETARG_INT64(1);

    /* Get direction parameter (optional, default = 'both') */
    if (!PG_ARGISNULL(2)) {
        direction_text = PG_GETARG_TEXT_PP(2);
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

    /* A node compared with itself scores 1 without reading the graph. */
    if (node1_id == node2_id) {
        PG_RETURN_FLOAT4(1.0);  /* Node is identical to itself */
    }

    /* Connect to SPI */
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Get neighbors of both nodes */
    neighbors1 = get_neighbors(node1_id, &count1, outgoing, incoming);
    neighbors2 = get_neighbors(node2_id, &count2, outgoing, incoming);

    /* Compute Jaccard similarity */
    similarity = compute_jaccard(neighbors1, count1, neighbors2, count2);

    /* Cleanup */
    if (neighbors1)
        pfree(neighbors1);
    if (neighbors2)
        pfree(neighbors2);

    SPI_finish();

    PG_RETURN_FLOAT4(similarity);
}

/*
 * pdb_jaccard_similarity_pairs
 *
 * Compute Jaccard similarity for all pairs of nodes in the given set.
 * Useful for finding similar nodes in bulk.
 *
 * Parameters:
 *   node_ids: Array of node IDs to compare
 *   direction: 'both' (default), 'outgoing', or 'incoming'
 *   min_similarity: Minimum similarity to return (default 0.0)
 *
 * Returns:
 *   TABLE (node1_id BIGINT, node2_id BIGINT, similarity REAL)
 */
Datum
pdb_jaccard_similarity_pairs(PG_FUNCTION_ARGS)
{
    ArrayType *node_array;
    int64 *node_ids;
    int32 node_count;
    text *direction_text;
    char *direction = "both";
    float4 min_similarity;
    bool outgoing = true;
    bool incoming = true;

    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext per_query_ctx;
    MemoryContext oldcontext;

    int64 **all_neighbors;
    int32 *neighbor_counts;
    int i, j;

    /* Get parameters */
    if (PG_ARGISNULL(0))
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("node_ids array cannot be NULL")));

    node_array = PG_GETARG_ARRAYTYPE_P(0);
    node_ids = (int64 *) pdb_array_values(node_array, INT8OID, "node_ids", &node_count);

    /* Get direction parameter */
    if (!PG_ARGISNULL(1)) {
        direction_text = PG_GETARG_TEXT_PP(1);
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

    /* Get min_similarity parameter (default 0.0) */
    min_similarity = PG_ARGISNULL(2) ? 0.0 : PG_GETARG_FLOAT4(2);

    if (node_count < 2)
        PDB_SRF_RETURN_EMPTY();  /* Need at least 2 nodes */

    /* Set up return tuple */
    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("set-valued function called in context that cannot accept a set")));

    rsinfo->returnMode = SFRM_Materialize;

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(3);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node1_id", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "node2_id", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 3, "similarity", FLOAT4OID, -1, 0);

    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    /* Connect to SPI */
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Allocate arrays to store neighbors for all nodes */
    all_neighbors = (int64 **) palloc_extended(node_count * sizeof(int64 *), MCXT_ALLOC_HUGE);
    neighbor_counts = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

    /* Get neighbors for all nodes first (batch operation) */
    for (i = 0; i < node_count; i++) {
        CHECK_FOR_INTERRUPTS();
        all_neighbors[i] = get_neighbors(node_ids[i], &neighbor_counts[i], outgoing, incoming);
    }

    /* Compute similarity for all pairs */
    for (i = 0; i < node_count; i++) {
        CHECK_FOR_INTERRUPTS();
        for (j = i + 1; j < node_count; j++) {
            float4 similarity;
            Datum values[3];
            bool nulls[3] = {false, false, false};
            CHECK_FOR_INTERRUPTS();

            /* Compute Jaccard similarity */
            similarity = compute_jaccard(
                all_neighbors[i], neighbor_counts[i],
                all_neighbors[j], neighbor_counts[j]
            );

            /* Only return pairs above threshold */
            if (similarity >= min_similarity) {
                values[0] = Int64GetDatum(node_ids[i]);
                values[1] = Int64GetDatum(node_ids[j]);
                values[2] = Float4GetDatum(similarity);

                tuplestore_putvalues(tupstore, tupdesc, values, nulls);
            }
        }
    }

    /* Cleanup */
    for (i = 0; i < node_count; i++) {
        if (all_neighbors[i])
            pfree(all_neighbors[i]);
    }
    pfree(all_neighbors);
    pfree(neighbor_counts);

    SPI_finish();

    PG_RETURN_VOID();
}
