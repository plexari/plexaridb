/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Resource Allocation Index - Link Prediction
 * ============================================
 * Measures link prediction potential based on network resource flow simulation.
 *
 * The Resource Allocation (RA) index simulates resource transmission through
 * common neighbors. Each common neighbor contributes a weight inversely proportional
 * to its degree, representing how much "resource" it can allocate to each connection.
 *
 * Formula:
 *   RA(u, v) = Σ (1 / degree(z)) for all common neighbors z
 *
 * Key Differences:
 * - Common Neighbors: CN(u,v) = count of common neighbors
 * - Adamic-Adar: AA(u,v) = Σ(1/log(degree(z))) - logarithmic penalty
 * - Resource Allocation: RA(u,v) = Σ(1/degree(z)) - linear penalty
 *
 * Intuition:
 * - Common neighbor with degree 100 → weight = 1/100 = 0.01
 * - Common neighbor with degree 10  → weight = 1/10 = 0.10
 * - Common neighbor with degree 2   → weight = 1/2 = 0.50
 * - Hub nodes contribute less (resources spread thin)
 * - Low-degree nodes contribute more (focused resources)
 *
 * Network Flow Interpretation:
 * Imagine each common neighbor has 1 unit of resource to distribute equally
 * among its neighbors. The RA index sums how much resource flows from u to v
 * through all common neighbors.
 *
 * Comparison with Adamic-Adar:
 * - RA penalizes high-degree nodes more aggressively (1/d vs 1/log(d))
 * - RA: degree 100 → 0.01 weight
 * - AA: degree 100 → 0.217 weight (1/log(100))
 * - RA typically gives lower scores but sharper distinctions
 *
 * Use Cases:
 * - Link prediction in social networks
 * - Friend recommendations
 * - Collaboration prediction
 * - Resource allocation optimization
 * - Network flow analysis
 *
 * Performance:
 * Often outperforms Adamic-Adar in dense networks where high-degree nodes
 * should be penalized more heavily.
 *
 * References:
 * - Zhou et al. (2009): "Predicting missing links via local information"
 * - Lü & Zhou (2011): "Link prediction in complex networks: A survey"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/array.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <string.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */
#include "pdb_args.h"

/* Forward declarations */
PG_FUNCTION_INFO_V1(pdb_resource_allocation);
PG_FUNCTION_INFO_V1(pdb_resource_allocation_pairs);

/*
 * Get degree (number of neighbors) of a node
 */
static int32
get_degree(int64 node_id, bool outgoing, bool incoming)
{
    StringInfoData query;
    int ret;
    int gid = get_current_graph_id();

    initStringInfo(&query);

    if (outgoing && incoming) {
        appendStringInfoString(&query,
            "SELECT COUNT(DISTINCT e.to_node) "
            "FROM pdb_edges_undirected e ");
        pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
        appendStringInfo(&query,
            "WHERE e.from_node = " INT64_FORMAT,
            node_id);
    } else if (outgoing) {
        appendStringInfoString(&query,
            "SELECT COUNT(DISTINCT e.to_node) FROM pdb_edges e ");
        pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
        appendStringInfo(&query,
            "WHERE e.from_node = " INT64_FORMAT,
            node_id);
    } else if (incoming) {
        appendStringInfoString(&query,
            "SELECT COUNT(DISTINCT e.from_node) FROM pdb_edges e ");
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

    if (SPI_processed > 0) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[0];
        return (int32) DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
    }

    return 0;
}

/*
 * Get neighbors of a node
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
 * Compute Resource Allocation index between two neighbor sets
 */
static float8
compute_resource_allocation(int64 *neighbors1, int32 count1, int64 *neighbors2, int32 count2,
                            bool outgoing, bool incoming)
{
    float8 score = 0.0;
    int i, j;

    /* Find common neighbors and sum weighted scores */
    for (i = 0; i < count1; i++) {
        CHECK_FOR_INTERRUPTS();
        for (j = 0; j < count2; j++) {
            if (neighbors1[i] == neighbors2[j]) {
                /* Common neighbor found */
                int64 common_neighbor = neighbors1[i];
                int32 degree = get_degree(common_neighbor, outgoing, incoming);

                if (degree > 0) {
                    /* Add 1/degree to score */
                    score += 1.0 / (float8)degree;
                }
                /* With one direction asked for, a common neighbor can have
                 * no neighbors of its own in that direction; it adds
                 * nothing. */

                break;
            }
        }
    }

    return score;
}

/*
 * pdb_resource_allocation
 *
 * Compute Resource Allocation index between two nodes.
 * Higher score = higher likelihood of future connection.
 *
 * Parameters:
 *   node1_id: First node ID
 *   node2_id: Second node ID
 *   direction: 'both' (default), 'outgoing', or 'incoming'
 *
 * Returns:
 *   Resource Allocation score (REAL, typically 0-5 range)
 */
Datum
pdb_resource_allocation(PG_FUNCTION_ARGS)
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
    float8 score;

    /* Get parameters */
    node1_id = PG_GETARG_INT64(0);
    node2_id = PG_GETARG_INT64(1);

    /* Get direction */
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

    /* Same node */
    if (node1_id == node2_id) {
        PG_RETURN_FLOAT4(0.0);
    }

    /* Connect to SPI */
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Get neighbors */
    neighbors1 = get_neighbors(node1_id, &count1, outgoing, incoming);
    neighbors2 = get_neighbors(node2_id, &count2, outgoing, incoming);

    /* Compute Resource Allocation index */
    score = compute_resource_allocation(neighbors1, count1, neighbors2, count2, outgoing, incoming);

    /* Cleanup */
    if (neighbors1)
        pfree(neighbors1);
    if (neighbors2)
        pfree(neighbors2);

    SPI_finish();

    PG_RETURN_FLOAT4((float4)score);
}

/*
 * pdb_resource_allocation_pairs
 *
 * Compute Resource Allocation index for all pairs (bulk link prediction).
 *
 * Parameters:
 *   node_ids: Array of node IDs
 *   direction: 'both' (default), 'outgoing', or 'incoming'
 *   min_score: Minimum score to return (default 0.0)
 *
 * Returns:
 *   TABLE (node1_id BIGINT, node2_id BIGINT, score REAL)
 */
Datum
pdb_resource_allocation_pairs(PG_FUNCTION_ARGS)
{
    ArrayType *node_array;
    int64 *node_ids;
    int32 node_count;
    text *direction_text;
    char *direction = "both";
    float4 min_score;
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

    /* Get direction */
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

    /* Get min_score */
    min_score = PG_ARGISNULL(2) ? 0.0 : PG_GETARG_FLOAT4(2);

    if (node_count < 2)
        PDB_SRF_RETURN_EMPTY();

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
    TupleDescInitEntry(tupdesc, (AttrNumber) 3, "score", FLOAT4OID, -1, 0);

    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    /* Connect to SPI */
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Fetch neighbors for all nodes */
    all_neighbors = (int64 **) palloc_extended(node_count * sizeof(int64 *), MCXT_ALLOC_HUGE);
    neighbor_counts = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

    for (i = 0; i < node_count; i++) {
        CHECK_FOR_INTERRUPTS();
        all_neighbors[i] = get_neighbors(node_ids[i], &neighbor_counts[i], outgoing, incoming);
    }

    /* Compute Resource Allocation for all pairs */
    for (i = 0; i < node_count; i++) {
        CHECK_FOR_INTERRUPTS();
        for (j = i + 1; j < node_count; j++) {
            float8 score;
            Datum values[3];
            bool nulls[3] = {false, false, false};
            CHECK_FOR_INTERRUPTS();

            /* Compute score */
            score = compute_resource_allocation(
                all_neighbors[i], neighbor_counts[i],
                all_neighbors[j], neighbor_counts[j],
                outgoing, incoming
            );

            /* Only return pairs above threshold */
            if (score >= min_score) {
                values[0] = Int64GetDatum(node_ids[i]);
                values[1] = Int64GetDatum(node_ids[j]);
                values[2] = Float4GetDatum((float4)score);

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
