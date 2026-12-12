/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Community Quality Metrics
 * ==========================
 * Evaluate the quality of a node set as a community/cluster.
 *
 * Provides metrics for assessing how well a group of nodes forms
 * a cohesive community:
 * - Conductance: ratio of external to total edges
 * - Normalized Cut: symmetric version of conductance
 * - Internal density: fraction of possible internal edges
 * - Cut ratio: fraction of external edges out of possible
 *
 * These metrics are essential for evaluating community detection
 * algorithms and for graph-based clustering.
 *
 * Use Cases:
 * - Community detection evaluation
 * - Cluster quality assessment
 * - Graph partitioning optimization
 * - Network segmentation validation
 *
 * References:
 * - Shi & Malik (2000): "Normalized Cuts and Image Segmentation"
 * - Leskovec et al. (2010): "Empirical comparison of algorithms for
 *   network community detection"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/memutils.h"
#include "utils/array.h"
#include "utils/lsyscache.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <math.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */

PG_FUNCTION_INFO_V1(pdb_conductance);
PG_FUNCTION_INFO_V1(pdb_normalized_cut);
PG_FUNCTION_INFO_V1(pdb_community_metrics);

/*
 * Helper: given a community (set of node IDs), compute key metrics.
 */
typedef struct CommunityStats {
    int32 internal_edges;   /* edges with both endpoints in community */
    int32 external_edges;   /* edges with exactly one endpoint in community */
    int32 community_volume; /* sum of degrees of community nodes */
    int32 complement_volume; /* sum of degrees of non-community nodes */
    int32 community_size;
    int32 total_nodes;
    int32 total_edges;
} CommunityStats;

static CommunityStats
compute_community_stats(int64 *community_set, int32 comm_size,
                        int64 *node_ids, int32 node_count,
                        int64 *edge_from, int64 *edge_to,
                        int32 edge_count, int32 *degrees)
{
    CommunityStats stats;
    bool *in_community;
    int i, j;

    memset(&stats, 0, sizeof(CommunityStats));
    stats.community_size = comm_size;
    stats.total_nodes = node_count;
    stats.total_edges = edge_count;

    in_community = (bool *) palloc_extended(node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    for (i = 0; i < comm_size; i++) {
        CHECK_FOR_INTERRUPTS();
        for (j = 0; j < node_count; j++) {
            if (node_ids[j] == community_set[i]) {
                in_community[j] = true;
                break;
            }
        }
    }

    /* Volume calculations */
    for (i = 0; i < node_count; i++) {
        if (in_community[i])
            stats.community_volume += degrees[i];
        else
            stats.complement_volume += degrees[i];
    }

    /* Edge classification */
    for (i = 0; i < edge_count; i++) {
        int32 from_idx = -1, to_idx = -1;

        CHECK_FOR_INTERRUPTS();

        for (j = 0; j < node_count; j++) {
            if (node_ids[j] == edge_from[i]) from_idx = j;
            if (node_ids[j] == edge_to[i]) to_idx = j;
        }

        if (from_idx >= 0 && to_idx >= 0) {
            if (in_community[from_idx] && in_community[to_idx])
                stats.internal_edges++;
            else if (in_community[from_idx] || in_community[to_idx])
                stats.external_edges++;
        }
    }

    pfree(in_community);
    return stats;
}

/*
 * Read the community's node ids from an integer or bigint array.
 */
static int64 *
read_community_ids(ArrayType *arr, int *out_n)
{
    Oid elemtype = ARR_ELEMTYPE(arr);
    Datum *elems;
    int nelems;
    int16 elmlen;
    bool elmbyval;
    char elmalign;
    int64 *ids;
    int i;

    if (elemtype != INT4OID && elemtype != INT8OID)
        ereport(ERROR,
                (errcode(ERRCODE_DATATYPE_MISMATCH),
                 errmsg("community_ids must be an integer or bigint array")));

    get_typlenbyvalalign(elemtype, &elmlen, &elmbyval, &elmalign);
    deconstruct_array(arr, elemtype, elmlen, elmbyval, elmalign,
                      &elems, NULL, &nelems);

    ids = (int64 *) palloc_extended(Max(nelems, 1) * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < nelems; i++)
        ids[i] = (elemtype == INT8OID) ? DatumGetInt64(elems[i])
                                       : (int64) DatumGetInt32(elems[i]);

    *out_n = nelems;
    return ids;
}

/*
 * Load graph data from SPI.
 */
static void
load_graph(MemoryContext caller_ctx, int64 **out_node_ids, int32 *out_node_count,
           int64 **out_edge_from, int64 **out_edge_to, int32 *out_edge_count,
           int32 **out_degrees)
{
    int i, j, ret;
    int32 node_count, edge_count;
    int64 *node_ids, *edge_from, *edge_to;
    int32 *degrees;

    int gid = get_current_graph_id();
    StringInfoData q;
    initStringInfo(&q);
    appendStringInfoString(&q,
        "SELECT n.node_id FROM pdb_nodes n ");
    pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
    appendStringInfoString(&q,
        "ORDER BY n.node_id");
    ret = SPI_execute(q.data, true, 0);
    pfree(q.data);
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "Failed to fetch nodes");

    node_count = SPI_processed;
    node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, Max(node_count, 1) * sizeof(int64), MCXT_ALLOC_HUGE);
    degrees = (int32 *) MemoryContextAllocExtended(caller_ctx, Max(node_count, 1) * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    for (i = 0; i < node_count; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
    }

    initStringInfo(&q);
    appendStringInfoString(&q,
        "SELECT e.from_node, e.to_node "
        "FROM pdb_edges e ");
    pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
    ret = SPI_execute(q.data, true, 0);
    pfree(q.data);

    edge_count = (ret == SPI_OK_SELECT) ? SPI_processed : 0;
    edge_from = (int64 *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(int64), MCXT_ALLOC_HUGE);
    edge_to = (int64 *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(int64), MCXT_ALLOC_HUGE);

    if (ret == SPI_OK_SELECT) {
        for (i = 0; i < edge_count; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];

            CHECK_FOR_INTERRUPTS();

            edge_from[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            edge_to[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));

            for (j = 0; j < node_count; j++) {
                if (node_ids[j] == edge_from[i]) degrees[j]++;
                if (node_ids[j] == edge_to[i]) degrees[j]++;
            }
        }
    }

    *out_node_ids = node_ids;
    *out_node_count = node_count;
    *out_edge_from = edge_from;
    *out_edge_to = edge_to;
    *out_edge_count = edge_count;
    *out_degrees = degrees;
}

/*
 * pdb_conductance
 *
 * Compute conductance of a node set.
 * Conductance = cut(S, V\S) / min(vol(S), vol(V\S))
 * Range: 0 (perfect community) to 1 (worst partition)
 *
 * Parameters:
 *   community_ids: INTEGER[] or BIGINT[] - node IDs forming the community
 *
 * Returns:
 *   DOUBLE PRECISION - conductance value
 */
Datum
pdb_conductance(PG_FUNCTION_ARGS)
{
    ArrayType *arr = PG_GETARG_ARRAYTYPE_P(0);
    MemoryContext caller_ctx;
    int nelems;
    int64 *community_set;
    int64 *node_ids, *edge_from, *edge_to;
    int32 *degrees;
    int32 node_count, edge_count;
    CommunityStats stats;
    float8 conductance;

    caller_ctx = CurrentMemoryContext;

    community_set = read_community_ids(arr, &nelems);

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    load_graph(caller_ctx, &node_ids, &node_count, &edge_from, &edge_to, &edge_count, &degrees);

    SPI_finish();

    stats = compute_community_stats(community_set, nelems,
                                    node_ids, node_count,
                                    edge_from, edge_to, edge_count, degrees);

    {
        int32 min_vol = (stats.community_volume < stats.complement_volume)
                        ? stats.community_volume : stats.complement_volume;
        conductance = (min_vol > 0) ? (float8)stats.external_edges / min_vol : 0.0;
    }

    pfree(community_set);
    pfree(node_ids);
    pfree(edge_from);
    pfree(edge_to);
    pfree(degrees);

    PG_RETURN_FLOAT8(conductance);
}

/*
 * pdb_normalized_cut
 *
 * Compute normalized cut of a node set.
 * NCut = cut(S, V\S) / vol(S) + cut(S, V\S) / vol(V\S)
 * Range: 0 (perfect community) to 2 (worst partition)
 *
 * Parameters:
 *   community_ids: INTEGER[] or BIGINT[] - node IDs forming the community
 *
 * Returns:
 *   DOUBLE PRECISION - normalized cut value
 */
Datum
pdb_normalized_cut(PG_FUNCTION_ARGS)
{
    ArrayType *arr = PG_GETARG_ARRAYTYPE_P(0);
    MemoryContext caller_ctx;
    int nelems;
    int64 *community_set;
    int64 *node_ids, *edge_from, *edge_to;
    int32 *degrees;
    int32 node_count, edge_count;
    CommunityStats stats;
    float8 ncut;

    caller_ctx = CurrentMemoryContext;

    community_set = read_community_ids(arr, &nelems);

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    load_graph(caller_ctx, &node_ids, &node_count, &edge_from, &edge_to, &edge_count, &degrees);

    SPI_finish();

    stats = compute_community_stats(community_set, nelems,
                                    node_ids, node_count,
                                    edge_from, edge_to, edge_count, degrees);

    ncut = 0.0;
    if (stats.community_volume > 0)
        ncut += (float8)stats.external_edges / stats.community_volume;
    if (stats.complement_volume > 0)
        ncut += (float8)stats.external_edges / stats.complement_volume;

    pfree(community_set);
    pfree(node_ids);
    pfree(edge_from);
    pfree(edge_to);
    pfree(degrees);

    PG_RETURN_FLOAT8(ncut);
}

/*
 * pdb_community_metrics
 *
 * Compute comprehensive quality metrics for a community.
 *
 * Parameters:
 *   community_ids: INTEGER[] or BIGINT[] - node IDs forming the community
 *
 * Returns:
 *   SET OF (metric TEXT, value DOUBLE PRECISION)
 */
Datum
pdb_community_metrics(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        MemoryContext caller_ctx;
        TupleDesc tupdesc;
        ArrayType *arr = PG_GETARG_ARRAYTYPE_P(0);
        int nelems;
        int64 *community_set;
        int64 *node_ids, *edge_from, *edge_to;
        int32 *degrees;
        int32 node_count, edge_count;
        CommunityStats stats;
        text **metric_names;
        float8 *metric_values;
        int32 num_metrics = 7;

        funcctx = SRF_FIRSTCALL_INIT();
        caller_ctx = CurrentMemoryContext;

        community_set = read_community_ids(arr, &nelems);

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        load_graph(caller_ctx, &node_ids, &node_count, &edge_from, &edge_to, &edge_count, &degrees);

        SPI_finish();

        stats = compute_community_stats(community_set, nelems,
                                        node_ids, node_count,
                                        edge_from, edge_to, edge_count, degrees);

        /* Compute metrics */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        metric_names = (text **) palloc_extended(num_metrics * sizeof(text *), MCXT_ALLOC_HUGE);
        metric_values = (float8 *) palloc_extended(num_metrics * sizeof(float8), MCXT_ALLOC_HUGE);

        /* 1. Conductance */
        metric_names[0] = cstring_to_text("conductance");
        {
            int32 min_vol = (stats.community_volume < stats.complement_volume)
                            ? stats.community_volume : stats.complement_volume;
            metric_values[0] = (min_vol > 0) ? (float8)stats.external_edges / min_vol : 0.0;
        }

        /* 2. Normalized Cut */
        metric_names[1] = cstring_to_text("normalized_cut");
        metric_values[1] = 0.0;
        if (stats.community_volume > 0)
            metric_values[1] += (float8)stats.external_edges / stats.community_volume;
        if (stats.complement_volume > 0)
            metric_values[1] += (float8)stats.external_edges / stats.complement_volume;

        /* 3. Internal Density */
        metric_names[2] = cstring_to_text("internal_density");
        {
            int32 max_internal = stats.community_size * (stats.community_size - 1) / 2;
            metric_values[2] = (max_internal > 0) ? (float8)stats.internal_edges / max_internal : 0.0;
        }

        /* 4. Cut Ratio */
        metric_names[3] = cstring_to_text("cut_ratio");
        {
            int32 complement_size = stats.total_nodes - stats.community_size;
            int32 max_external = stats.community_size * complement_size;
            metric_values[3] = (max_external > 0) ? (float8)stats.external_edges / max_external : 0.0;
        }

        /* 5. Internal Edges */
        metric_names[4] = cstring_to_text("internal_edges");
        metric_values[4] = (float8)stats.internal_edges;

        /* 6. External Edges */
        metric_names[5] = cstring_to_text("external_edges");
        metric_values[5] = (float8)stats.external_edges;

        /* 7. Expansion: external edges per community node */
        metric_names[6] = cstring_to_text("expansion");
        metric_values[6] = (stats.community_size > 0)
                           ? (float8)stats.external_edges / stats.community_size : 0.0;

        tupdesc = CreateTemplateTupleDesc(2);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "metric", TEXTOID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "value", FLOAT8OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        {
            void **ctx = (void **) palloc(2 * sizeof(void *));
            ctx[0] = metric_names;
            ctx[1] = metric_values;
            funcctx->user_fctx = ctx;
        }
        funcctx->max_calls = num_metrics;

        MemoryContextSwitchTo(oldcontext);

        pfree(community_set);
        pfree(node_ids);
        pfree(edge_from);
        pfree(edge_to);
        pfree(degrees);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[2];
        bool nulls_out[2] = {false, false};
        HeapTuple tuple;
        void **ctx = (void **) funcctx->user_fctx;
        text **names = (text **) ctx[0];
        float8 *vals = (float8 *) ctx[1];
        int32 idx = funcctx->call_cntr;

        values[0] = PointerGetDatum(names[idx]);
        values[1] = Float8GetDatum(vals[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls_out);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
