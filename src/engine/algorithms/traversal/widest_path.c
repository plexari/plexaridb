/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Widest Path (Bottleneck Shortest Path)
 * ========================================
 * Find the path between two nodes that maximizes the minimum edge weight.
 *
 * Unlike shortest path which minimizes total weight, the widest path
 * (bottleneck path) maximizes the minimum weight along the path.
 * This is useful when edge weights represent capacity/bandwidth.
 *
 * Algorithm (Modified Dijkstra):
 * - Instead of minimizing cumulative distance, maximize minimum edge weight
 * - Use a max-heap priority queue (simulated with linear scan)
 * - bottleneck[v] = max over all paths P from s to v of (min edge weight in P)
 *
 * Edges are followed in both directions.  A node reached only through
 * negative-weight edges counts as unreachable.
 *
 * Complexity: O(V * (V + E)) here: each node settled scans the node array
 * for the next node and the whole edge list for its neighbours.  A binary
 * heap and adjacency lists would give O((V + E) log V).
 *
 * Use Cases:
 * - Network bandwidth optimization (find maximum throughput path)
 * - Transportation: find path supporting heaviest load
 * - Communication networks: maximum reliable channel
 * - Supply chain: maximum capacity route
 *
 * References:
 * - Pollack (1960): "The Maximum Capacity Route Problem"
 * - Hu (1961): "The Maximum Capacity Route Problem"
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
#include <float.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */

PG_FUNCTION_INFO_V1(pdb_widest_path);
PG_FUNCTION_INFO_V1(pdb_widest_path_width);

typedef struct WPEdge {
    int32 from_idx;
    int32 to_idx;
    float8 weight;
} WPEdge;

typedef struct WPState {
    int64 *path;
    float8 *widths;
    int32 path_len;
} WPState;

Datum
pdb_widest_path(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        MemoryContext caller_ctx;
        TupleDesc tupdesc;
        int64 source_id = PG_GETARG_INT64(0);
        int64 target_id = PG_GETARG_INT64(1);
        int64 *node_ids;
        int32 node_count;
        WPEdge *edges;
        int32 edge_count;
        float8 *bottleneck;
        int32 *pred;
        bool *visited;
        int32 source_idx = -1, target_idx = -1;
        int i, j, ret;
        WPState *state;

        funcctx = SRF_FIRSTCALL_INIT();
        caller_ctx = CurrentMemoryContext;

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        {
            StringInfoData nq;
            int gid = get_current_graph_id();
            initStringInfo(&nq);
            appendStringInfoString(&nq,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&nq, "n", PDB_SCOPE_NODE, gid);
            appendStringInfoString(&nq,
                "ORDER BY n.node_id");
            ret = SPI_execute(nq.data, true, 0);
            pfree(nq.data);
        }
        if (ret != SPI_OK_SELECT)
            elog(ERROR, "Failed to fetch nodes");

        node_count = SPI_processed;
        if (node_count == 0) {
            SPI_finish();
            funcctx->max_calls = 0;
            SRF_RETURN_DONE(funcctx);
        }

        node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < node_count; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            if (node_ids[i] == source_id) source_idx = i;
            if (node_ids[i] == target_id) target_idx = i;
        }

        if (source_idx < 0 || target_idx < 0) {
            SPI_finish();
            ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                            errmsg("source or target node not found")));
        }

        {
            StringInfoData eq;
            int gid = get_current_graph_id();
            initStringInfo(&eq);
            appendStringInfoString(&eq,
                "SELECT e.from_node, e.to_node, "
                "CAST(COALESCE(e.weight, 1.0) AS DOUBLE PRECISION) AS w "
                "FROM pdb_edges e ");
            pdb_scope_join(&eq, "e", PDB_SCOPE_EDGE, gid);
            ret = SPI_execute(eq.data, true, 0);
            pfree(eq.data);
        }

        edge_count = (ret == SPI_OK_SELECT) ? SPI_processed : 0;
        edges = (WPEdge *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(WPEdge), MCXT_ALLOC_HUGE);

        if (ret == SPI_OK_SELECT) {
            for (i = 0; i < edge_count; i++) {
                bool isnull;
                HeapTuple tuple = SPI_tuptable->vals[i];
                int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
                int64 to_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
                float8 weight = DatumGetFloat8(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 3, &isnull));
                CHECK_FOR_INTERRUPTS();

                edges[i].from_idx = -1;
                edges[i].to_idx = -1;
                edges[i].weight = isnull ? 1.0 : weight;

                for (j = 0; j < node_count; j++) {
                    if (node_ids[j] == from_id) edges[i].from_idx = j;
                    if (node_ids[j] == to_id) edges[i].to_idx = j;
                }
            }
        }

        SPI_finish();

        /* Modified Dijkstra for widest path */
        bottleneck = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);
        pred = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
        visited = (bool *) palloc_extended(node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        for (i = 0; i < node_count; i++) {
            bottleneck[i] = -1.0;
            pred[i] = -1;
        }
        bottleneck[source_idx] = DBL_MAX;

        for (i = 0; i < node_count; i++) {
            CHECK_FOR_INTERRUPTS();

            /* Find unvisited node with maximum bottleneck */
            int32 u = -1;
            float8 max_b = -1.0;

            for (j = 0; j < node_count; j++) {
                if (!visited[j] && bottleneck[j] > max_b) {
                    max_b = bottleneck[j];
                    u = j;
                }
            }

            if (u < 0 || max_b < 0)
                break;

            visited[u] = true;

            if (u == target_idx)
                break;

            /* Relax neighbors */
            for (j = 0; j < edge_count; j++) {
                int32 v = -1;
                float8 w = edges[j].weight;

                /* Undirected: check both directions */
                if (edges[j].from_idx == u)
                    v = edges[j].to_idx;
                else if (edges[j].to_idx == u)
                    v = edges[j].from_idx;

                if (v < 0 || visited[v]) continue;

                /* Bottleneck through u = min(bottleneck[u], edge weight) */
                float8 new_b = (bottleneck[u] < w) ? bottleneck[u] : w;

                if (new_b > bottleneck[v]) {
                    bottleneck[v] = new_b;
                    pred[v] = u;
                }
            }
        }

        /* Reconstruct path */
        if (bottleneck[target_idx] < 0) {
            pfree(bottleneck);
            pfree(pred);
            pfree(visited);
            pfree(edges);
            pfree(node_ids);
            funcctx->max_calls = 0;
            SRF_RETURN_DONE(funcctx);
        }

        {
            int32 *path_rev = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
            float8 *width_rev = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);
            int32 path_len = 0;
            int32 curr = target_idx;

            while (curr >= 0) {
                CHECK_FOR_INTERRUPTS();
                path_rev[path_len] = curr;
                if (pred[curr] >= 0) {
                    /*
                     * The width of the step from pred[curr] to curr: the
                     * widest of the parallel edges between them, the one
                     * the search relaxed.
                     */
                    float8 edge_w = -DBL_MAX;
                    for (j = 0; j < edge_count; j++) {
                        if (((edges[j].from_idx == pred[curr] && edges[j].to_idx == curr) ||
                             (edges[j].to_idx == pred[curr] && edges[j].from_idx == curr)) &&
                            edges[j].weight > edge_w)
                            edge_w = edges[j].weight;
                    }
                    width_rev[path_len] = edge_w;
                } else {
                    width_rev[path_len] = 0.0;
                }
                curr = pred[curr];
                path_len++;
            }

            /* Store reversed path in multi_call context */
            oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

            state = (WPState *) palloc(sizeof(WPState));
            state->path_len = path_len;
            state->path = (int64 *) palloc_extended(path_len * sizeof(int64), MCXT_ALLOC_HUGE);
            state->widths = (float8 *) palloc_extended(path_len * sizeof(float8), MCXT_ALLOC_HUGE);

            for (i = 0; i < path_len; i++) {
                state->path[i] = node_ids[path_rev[path_len - 1 - i]];
                state->widths[i] = width_rev[path_len - 1 - i];
            }
            /* The source's row carries the whole path's width, its
             * bottleneck; every later row carries the weight of the edge
             * that reached its node. */
            state->widths[0] = bottleneck[target_idx];

            tupdesc = CreateTemplateTupleDesc(3);
            TupleDescInitEntry(tupdesc, (AttrNumber) 1, "step", INT4OID, -1, 0);
            TupleDescInitEntry(tupdesc, (AttrNumber) 2, "node_id", INT8OID, -1, 0);
            TupleDescInitEntry(tupdesc, (AttrNumber) 3, "width", FLOAT8OID, -1, 0);
            funcctx->tuple_desc = BlessTupleDesc(tupdesc);

            funcctx->user_fctx = state;
            funcctx->max_calls = path_len;

            MemoryContextSwitchTo(oldcontext);

            pfree(path_rev);
            pfree(width_rev);
        }

        pfree(bottleneck);
        pfree(pred);
        pfree(visited);
        pfree(edges);
        pfree(node_ids);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        WPState *state = (WPState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int32GetDatum(idx);
        values[1] = Int64GetDatum(state->path[idx]);
        values[2] = Float8GetDatum(state->widths[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_widest_path_width
 *
 * Return just the width (bottleneck value) of the widest path.
 *
 * Parameters:
 *   source_id, target_id: source and target vertices
 *
 * Returns:
 *   DOUBLE PRECISION - The bottleneck width, or NULL if no path exists.
 */
Datum
pdb_widest_path_width(PG_FUNCTION_ARGS)
{
    int64 source_id = PG_GETARG_INT64(0);
    int64 target_id = PG_GETARG_INT64(1);
    int64 *node_ids;
    int32 node_count;
    WPEdge *edges;
    int32 edge_count;
    float8 *bottleneck;
    bool *visited;
    int32 source_idx = -1, target_idx = -1;
    MemoryContext caller_ctx;
    int i, j, ret;

    caller_ctx = CurrentMemoryContext;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    {
        StringInfoData nq;
        int gid = get_current_graph_id();
        initStringInfo(&nq);
        appendStringInfoString(&nq,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&nq, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&nq,
            "ORDER BY n.node_id");
        ret = SPI_execute(nq.data, true, 0);
        pfree(nq.data);
    }
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "Failed to fetch nodes");

    node_count = SPI_processed;
    if (node_count == 0) {
        SPI_finish();
        PG_RETURN_NULL();
    }

    node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
        if (node_ids[i] == source_id) source_idx = i;
        if (node_ids[i] == target_id) target_idx = i;
    }

    if (source_idx < 0 || target_idx < 0) {
        SPI_finish();
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                        errmsg("source or target node not found")));
    }

    {
        StringInfoData eq;
        int gid = get_current_graph_id();
        initStringInfo(&eq);
        appendStringInfoString(&eq,
            "SELECT e.from_node, e.to_node, "
            "CAST(COALESCE(e.weight, 1.0) AS DOUBLE PRECISION) AS w "
            "FROM pdb_edges e ");
        pdb_scope_join(&eq, "e", PDB_SCOPE_EDGE, gid);
        ret = SPI_execute(eq.data, true, 0);
        pfree(eq.data);
    }

    edge_count = (ret == SPI_OK_SELECT) ? SPI_processed : 0;
    edges = (WPEdge *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(WPEdge), MCXT_ALLOC_HUGE);

    if (ret == SPI_OK_SELECT) {
        for (i = 0; i < edge_count; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            int64 to_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
            float8 weight = DatumGetFloat8(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 3, &isnull));
            CHECK_FOR_INTERRUPTS();

            edges[i].from_idx = -1;
            edges[i].to_idx = -1;
            edges[i].weight = isnull ? 1.0 : weight;

            for (j = 0; j < node_count; j++) {
                if (node_ids[j] == from_id) edges[i].from_idx = j;
                if (node_ids[j] == to_id) edges[i].to_idx = j;
            }
        }
    }

    SPI_finish();

    /* Modified Dijkstra for widest path */
    bottleneck = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);
    visited = (bool *) palloc_extended(node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    for (i = 0; i < node_count; i++)
        bottleneck[i] = -1.0;
    bottleneck[source_idx] = DBL_MAX;

    for (i = 0; i < node_count; i++) {
        int32 u = -1;
        float8 max_b = -1.0;
        CHECK_FOR_INTERRUPTS();

        for (j = 0; j < node_count; j++) {
            if (!visited[j] && bottleneck[j] > max_b) {
                max_b = bottleneck[j];
                u = j;
            }
        }

        if (u < 0 || max_b < 0) break;
        visited[u] = true;
        if (u == target_idx) break;

        for (j = 0; j < edge_count; j++) {
            int32 v = -1;
            float8 w = edges[j].weight;

            if (edges[j].from_idx == u)
                v = edges[j].to_idx;
            else if (edges[j].to_idx == u)
                v = edges[j].from_idx;

            if (v < 0 || visited[v]) continue;

            float8 new_b = (bottleneck[u] < w) ? bottleneck[u] : w;
            if (new_b > bottleneck[v])
                bottleneck[v] = new_b;
        }
    }

    {
        float8 result = bottleneck[target_idx];
        pfree(bottleneck);
        pfree(visited);
        pfree(edges);
        pfree(node_ids);

        if (result < 0)
            PG_RETURN_NULL();

        PG_RETURN_FLOAT8(result);
    }
}
