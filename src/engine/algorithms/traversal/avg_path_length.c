/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Average Path Length & Small World Metrics
 * ==========================================
 * Compute the average shortest path length and related metrics
 * for characterizing network structure.
 *
 * The average path length is the mean shortest path distance between
 * all pairs of reachable nodes. Combined with the clustering coefficient,
 * it characterizes "small world" networks.
 *
 * Also computes:
 * - Global efficiency: mean of 1/d(i,j) for all pairs (handles disconnected)
 * - Small world sigma: C/C_rand / (L/L_rand) where C_rand and L_rand
 *   are for equivalent random graph
 *
 * Algorithm: breadth-first search (BFS) from each node, edges followed in
 * both directions, to compute all-pairs shortest paths.
 *
 * Complexity: O(V^2 * E): each BFS scans the whole edge list for every node
 * it dequeues.
 *
 * Use Cases:
 * - Characterizing social networks (six degrees of separation)
 * - Measuring communication efficiency
 * - Identifying small-world networks
 * - Comparing network topologies
 *
 * References:
 * - Watts & Strogatz (1998): "Collective dynamics of 'small-world' networks"
 * - Latora & Marchiori (2001): "Efficient behavior of small-world networks"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/memutils.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"
#include <math.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_avg_path_length);
PG_FUNCTION_INFO_V1(pdb_global_efficiency);
PG_FUNCTION_INFO_V1(pdb_small_world_metrics);

typedef struct APEdge {
    int32 from_idx;
    int32 to_idx;
} APEdge;

typedef struct SWState {
    char **keys;
    float8 *values;
    int32 count;
} SWState;

/*
 * BFS from source over the edge list, both directions; computes hop
 * distances to all nodes.  dist[i] = -1 if unreachable.
 */
static void
bfs_distances(int32 source, int32 node_count,
              APEdge *edges, int32 edge_count, int32 *dist)
{
    int32 *queue;
    int32 queue_start = 0, queue_end = 0;
    int i;

    for (i = 0; i < node_count; i++)
        dist[i] = -1;

    dist[source] = 0;
    queue = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    queue[queue_end++] = source;

    while (queue_start < queue_end) {
        int32 u = queue[queue_start++];
        int j;
        CHECK_FOR_INTERRUPTS();

        for (j = 0; j < edge_count; j++) {
            int32 v = -1;

            if (edges[j].from_idx == u)
                v = edges[j].to_idx;
            else if (edges[j].to_idx == u)
                v = edges[j].from_idx;

            if (v >= 0 && dist[v] < 0) {
                dist[v] = dist[u] + 1;
                queue[queue_end++] = v;
            }
        }
    }

    pfree(queue);
}

/*
 * Compute average clustering coefficient of the graph, averaged over the
 * nodes of degree at least 2.
 * C_i = 2 * triangles_i / (deg_i * (deg_i - 1))
 * deg_i counts every edge row at node i (parallel edges included), while
 * the triangle count uses the deduplicated adjacency matrix.
 */
static float8
compute_avg_clustering(int32 node_count, APEdge *edges, int32 edge_count,
                       int32 *degrees)
{
    float8 total_cc = 0.0;
    int32 valid_nodes = 0;
    int i;
    bool *adj_matrix;

    if (node_count <= 2) return 0.0;

    /* Build adjacency matrix for triangle counting */
    adj_matrix = (bool *) pdb_dense_alloc(CurrentMemoryContext, node_count, sizeof(bool), true, "average path length");
    for (i = 0; i < edge_count; i++) {
        int32 u = edges[i].from_idx;
        int32 v = edges[i].to_idx;
        if (u >= 0 && v >= 0) {
            adj_matrix[u * node_count + v] = true;
            adj_matrix[v * node_count + u] = true;
        }
    }

    for (i = 0; i < node_count; i++) {
        if (degrees[i] >= 2) {
            int32 triangles = 0;
            int j, k;

            /* Count triangles involving node i */
            for (j = 0; j < node_count; j++) {
                CHECK_FOR_INTERRUPTS();
                if (!adj_matrix[i * node_count + j]) continue;
                for (k = j + 1; k < node_count; k++) {
                    if (adj_matrix[i * node_count + k] &&
                        adj_matrix[j * node_count + k])
                        triangles++;
                }
            }

            total_cc += (2.0 * triangles) / ((float8)degrees[i] * (degrees[i] - 1));
            valid_nodes++;
        }
    }

    pfree(adj_matrix);

    return (valid_nodes > 0) ? total_cc / valid_nodes : 0.0;
}

/*
 * Load the current graph's node ids (ascending), its edges as pairs of
 * dense indexes, and each node's degree, all allocated in result_ctx.
 */
static void
load_ap_graph(int64 **node_ids_out, int32 *node_count_out,
              APEdge **edges_out, int32 *edge_count_out,
              int32 **degrees_out, MemoryContext result_ctx)
{
    int64 *node_ids;
    int32 node_count;
    APEdge *edges;
    int32 edge_count;
    int32 *degrees;
    int i, j, ret;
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
    *node_count_out = node_count;

    if (node_count == 0) {
        *node_ids_out = NULL;
        *edges_out = NULL;
        *degrees_out = NULL;
        *edge_count_out = 0;
        return;
    }

    node_ids = (int64 *) MemoryContextAllocExtended(result_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    degrees = (int32 *) MemoryContextAllocExtended(result_ctx, node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    for (i = 0; i < node_count; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
    }

    {
        StringInfoData eq;
        initStringInfo(&eq);
        appendStringInfoString(&eq,
            "SELECT e.from_node, e.to_node "
            "FROM pdb_edges e ");
        pdb_scope_join(&eq, "e", PDB_SCOPE_EDGE, gid);
        ret = SPI_execute(eq.data, true, 0);
        pfree(eq.data);
    }

    edge_count = (ret == SPI_OK_SELECT) ? SPI_processed : 0;
    edges = (APEdge *) MemoryContextAllocExtended(result_ctx, Max(edge_count, 1) * sizeof(APEdge), MCXT_ALLOC_HUGE);

    if (ret == SPI_OK_SELECT) {
        for (i = 0; i < edge_count; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            int64 to_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
            CHECK_FOR_INTERRUPTS();

            edges[i].from_idx = -1;
            edges[i].to_idx = -1;

            for (j = 0; j < node_count; j++) {
                if (node_ids[j] == from_id) { edges[i].from_idx = j; degrees[j]++; }
                if (node_ids[j] == to_id) { edges[i].to_idx = j; degrees[j]++; }
            }
        }
    }

    *node_ids_out = node_ids;
    *edges_out = edges;
    *edge_count_out = edge_count;
    *degrees_out = degrees;
}

/*
 * pdb_avg_path_length
 *
 * Compute the average shortest path length between all pairs of
 * reachable nodes. Unreachable pairs are excluded from the average.
 *
 * Returns:
 *   DOUBLE PRECISION - average path length (0 for trivial graphs).
 */
Datum
pdb_avg_path_length(PG_FUNCTION_ARGS)
{
    MemoryContext caller_ctx;
    int64 *node_ids;
    int32 node_count;
    APEdge *edges;
    int32 edge_count;
    int32 *degrees;
    int32 *dist;
    float8 total_dist = 0.0;
    int64 pair_count = 0;
    int i, j;

    caller_ctx = CurrentMemoryContext;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    load_ap_graph(&node_ids, &node_count, &edges, &edge_count,
                  &degrees, caller_ctx);

    SPI_finish();

    if (node_count <= 1) {
        PG_RETURN_FLOAT8(0.0);
    }

    dist = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

    for (i = 0; i < node_count; i++) {
        CHECK_FOR_INTERRUPTS();

        bfs_distances(i, node_count, edges, edge_count, dist);

        for (j = i + 1; j < node_count; j++) {
            if (dist[j] > 0) {
                total_dist += dist[j];
                pair_count++;
            }
        }
    }

    pfree(dist);
    pfree(degrees);
    pfree(edges);
    pfree(node_ids);

    if (pair_count == 0)
        PG_RETURN_FLOAT8(0.0);

    PG_RETURN_FLOAT8(total_dist / pair_count);
}

/*
 * pdb_global_efficiency
 *
 * Compute the global efficiency of the network:
 * E = (1 / N(N-1)) * sum(1/d(i,j)) for all i != j where d(i,j) > 0.
 * Handles disconnected graphs (unreachable pairs contribute 0).
 *
 * Returns:
 *   DOUBLE PRECISION - global efficiency (0 to 1).
 */
Datum
pdb_global_efficiency(PG_FUNCTION_ARGS)
{
    MemoryContext caller_ctx;
    int64 *node_ids;
    int32 node_count;
    APEdge *edges;
    int32 edge_count;
    int32 *degrees;
    int32 *dist;
    float8 total_inv = 0.0;
    int i, j;

    caller_ctx = CurrentMemoryContext;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    load_ap_graph(&node_ids, &node_count, &edges, &edge_count,
                  &degrees, caller_ctx);

    SPI_finish();

    if (node_count <= 1) {
        PG_RETURN_FLOAT8(0.0);
    }

    dist = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

    for (i = 0; i < node_count; i++) {
        CHECK_FOR_INTERRUPTS();

        bfs_distances(i, node_count, edges, edge_count, dist);

        for (j = 0; j < node_count; j++) {
            if (j != i && dist[j] > 0)
                total_inv += 1.0 / dist[j];
        }
    }

    pfree(dist);
    pfree(degrees);
    pfree(edges);
    pfree(node_ids);

    PG_RETURN_FLOAT8(total_inv / ((float8)node_count * (node_count - 1)));
}

/*
 * pdb_small_world_metrics
 *
 * Compute small-world characterization metrics.
 *
 * Returns:
 *   SET OF (metric TEXT, value DOUBLE PRECISION)
 *
 * Metrics:
 * - avg_path_length: mean shortest path (over reachable pairs)
 * - avg_clustering: mean local clustering coefficient (nodes of degree >= 2)
 * - global_efficiency: mean of 1/d(i,j) over ordered pairs, 0 when unreachable
 * - random_path_length: expected for equivalent Erdos-Renyi graph, or the
 *   measured avg_path_length when n*p <= 1
 * - random_clustering: expected for equivalent random graph
 * - sigma: small-world coefficient (C/C_rand) / (L/L_rand)
 */
Datum
pdb_small_world_metrics(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        MemoryContext caller_ctx;
        TupleDesc tupdesc;
        int64 *node_ids;
        int32 node_count;
        APEdge *edges;
        int32 edge_count;
        int32 *degrees;
        int32 *dist;
        float8 total_dist = 0.0, total_inv = 0.0;
        int64 pair_count = 0;
        float8 avg_path, avg_cluster, efficiency;
        float8 random_path, random_cluster, sigma;
        int i, j;
        SWState *state;

        funcctx = SRF_FIRSTCALL_INIT();
        caller_ctx = CurrentMemoryContext;

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        load_ap_graph(&node_ids, &node_count, &edges, &edge_count,
                      &degrees, caller_ctx);

        SPI_finish();

        if (node_count <= 1) {
            funcctx->max_calls = 0;
            SRF_RETURN_DONE(funcctx);
        }

        /* Compute all-pairs BFS */
        dist = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

        for (i = 0; i < node_count; i++) {
            CHECK_FOR_INTERRUPTS();

            bfs_distances(i, node_count, edges, edge_count, dist);

            for (j = i + 1; j < node_count; j++) {
                if (dist[j] > 0) {
                    total_dist += dist[j];
                    pair_count++;
                }
            }

            for (j = 0; j < node_count; j++) {
                if (j != i && dist[j] > 0)
                    total_inv += 1.0 / dist[j];
            }
        }

        pfree(dist);

        avg_path = (pair_count > 0) ? total_dist / pair_count : 0.0;
        efficiency = total_inv / ((float8)node_count * (node_count - 1));

        /* Compute clustering coefficient */
        avg_cluster = compute_avg_clustering(node_count, edges, edge_count, degrees);

        /* Expected values for random graph with same n and m */
        {
            float8 n = node_count;
            float8 m = edge_count;
            float8 p = (n > 1) ? (2.0 * m) / (n * (n - 1)) : 0.0;

            /* Expected path length: ln(n) / ln(n*p) for connected ER */
            if (p > 0 && n * p > 1.0)
                random_path = log(n) / log(n * p);
            else
                random_path = avg_path; /* fallback */

            /* Expected clustering: p */
            random_cluster = p;

            /* Small-world sigma = (C/C_rand) / (L/L_rand) */
            /* sigma > 1 indicates small-world network */
            if (random_cluster > 1e-10 && random_path > 1e-10 && avg_path > 1e-10)
                sigma = (avg_cluster / random_cluster) / (avg_path / random_path);
            else
                sigma = 0.0;
        }

        /* Store results */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = (SWState *) palloc(sizeof(SWState));
        state->count = 6;
        state->keys = (char **) palloc(6 * sizeof(char *));
        state->values = (float8 *) palloc(6 * sizeof(float8));

        state->keys[0] = pstrdup("avg_path_length");    state->values[0] = avg_path;
        state->keys[1] = pstrdup("avg_clustering");      state->values[1] = avg_cluster;
        state->keys[2] = pstrdup("global_efficiency");   state->values[2] = efficiency;
        state->keys[3] = pstrdup("random_path_length");  state->values[3] = random_path;
        state->keys[4] = pstrdup("random_clustering");   state->values[4] = random_cluster;
        state->keys[5] = pstrdup("sigma");               state->values[5] = sigma;

        tupdesc = CreateTemplateTupleDesc(2);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "metric", TEXTOID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "value", FLOAT8OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->user_fctx = state;
        funcctx->max_calls = state->count;

        MemoryContextSwitchTo(oldcontext);

        pfree(degrees);
        pfree(edges);
        pfree(node_ids);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        SWState *state = (SWState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = CStringGetTextDatum(state->keys[idx]);
        values[1] = Float8GetDatum(state->values[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
