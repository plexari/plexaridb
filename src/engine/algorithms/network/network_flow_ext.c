/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Network Flow Extensions
 * =======================
 * Extended network flow algorithms beyond basic max-flow.
 *
 * Provides:
 * - Successive shortest paths (min-cost max-flow)
 * - Flow decomposition into paths
 *
 * Both give every edge a capacity of one.
 *
 * Note: The basic max_flow (Edmonds-Karp) is in max_flow.c.
 * These are additional specialized flow algorithms.
 *
 * Use Cases:
 * - Transportation and logistics optimization
 * - Network capacity planning
 * - Cost-optimal routing
 *
 * References:
 * - Ahuja, Magnanti & Orlin (1993): "Network Flows"
 * - Goldberg & Tarjan (1988): "A new approach to the maximum-flow problem"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "lib/stringinfo.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <math.h>
#include <string.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_min_cost_flow);
PG_FUNCTION_INFO_V1(pdb_flow_decomposition);

/*
 * pdb_min_cost_flow
 *
 * Compute minimum cost maximum flow from source to sink.
 * Uses successive shortest paths (Bellman-Ford for finding augmenting paths).
 *
 * Every edge has capacity 1.  An edge's weight is its cost; a NULL, zero or
 * negative weight costs 1.
 *
 * Parameters:
 *   source_id: source node
 *   sink_id: sink node
 *
 * Returns (total_flow, total_cost).
 */
Datum
pdb_min_cost_flow(PG_FUNCTION_ARGS)
{
    int64 source_id = PG_GETARG_INT64(0);
    int64 sink_id = PG_GETARG_INT64(1);
    MemoryContext caller_ctx = CurrentMemoryContext;
    int i, j;
    TupleDesc tupdesc;
    Datum values[2];
    bool nulls[2] = {false, false};
    HeapTuple tuple;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    {
        int gid = get_current_graph_id();
        StringInfoData q; initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&q,
            "ORDER BY n.node_id");
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "min_cost_flow: failed to load nodes");
        pfree(q.data);
    }

    int n = SPI_processed;
    int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
    int src_idx = -1, snk_idx = -1;

    for (i = 0; i < n; i++) {
        bool isnull;
        node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
        if (node_ids[i] == source_id) src_idx = i;
        if (node_ids[i] == sink_id) snk_idx = i;
    }

    if (src_idx < 0 || snk_idx < 0) {
        SPI_finish();
        elog(ERROR, "min_cost_flow: source or sink not found");
    }

    /* Build capacity and cost matrices */
    int32 *capacity = pdb_dense_alloc(caller_ctx, n, sizeof(int32), true, "pdb_min_cost_flow");
    float8 *cost = pdb_dense_alloc(caller_ctx, n, sizeof(float8), true, "pdb_min_cost_flow");

    {
        int gid = get_current_graph_id();
        StringInfoData q; initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node, e.weight FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "min_cost_flow: failed to load edges");
        pfree(q.data);
    }

    int num_edges = SPI_processed;
    for (i = 0; i < num_edges; i++) {
        bool isnull;
        int64 fn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                SPI_tuptable->tupdesc, 1, &isnull));
        int64 tn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                SPI_tuptable->tupdesc, 2, &isnull));
        float8 w = DatumGetFloat4(SPI_getbinval(SPI_tuptable->vals[i],
                                                  SPI_tuptable->tupdesc, 3, &isnull));
        int fi = -1, ti = -1;
        CHECK_FOR_INTERRUPTS();
        for (j = 0; j < n; j++) {
            if (node_ids[j] == fn) fi = j;
            if (node_ids[j] == tn) ti = j;
            if (fi >= 0 && ti >= 0) break;
        }
        if (fi >= 0 && ti >= 0) {
            capacity[fi * n + ti] = 1;  /* Unit capacity */
            cost[fi * n + ti] = (w > 0) ? w : 1.0;
        }
    }

    SPI_finish();

    /* Successive shortest paths using Bellman-Ford */
    int32 *flow = pdb_dense_alloc(CurrentMemoryContext, n, sizeof(int32), true, "pdb_min_cost_flow");
    float8 *dist = palloc_extended(n * sizeof(float8), MCXT_ALLOC_HUGE);
    int *parent = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
    int32 total_flow = 0;
    float8 total_cost = 0;
    int max_iters = n * n;  /* A bound on augmenting rounds */
    int iter;

    for (iter = 0; iter < max_iters; iter++) {
        /* Bellman-Ford to find shortest path in residual graph */
        for (i = 0; i < n; i++) {
            dist[i] = 1e18;
            parent[i] = -1;
        }
        dist[src_idx] = 0;

        {
            int changed = 1;
            int round;
            for (round = 0; round < n && changed; round++) {
                changed = 0;
                for (i = 0; i < n; i++) {
                    CHECK_FOR_INTERRUPTS();
                    if (dist[i] >= 1e17) continue;
                    for (j = 0; j < n; j++) {
                        int32 res_cap = capacity[i * n + j] - flow[i * n + j] + flow[j * n + i];
                        float8 edge_cost;
                        if (res_cap <= 0) continue;

                        /* Forward edge has positive cost, backward has negative */
                        if (capacity[i * n + j] - flow[i * n + j] > 0)
                            edge_cost = cost[i * n + j];
                        else
                            edge_cost = -cost[j * n + i];

                        if (dist[i] + edge_cost < dist[j] - 1e-10) {
                            dist[j] = dist[i] + edge_cost;
                            parent[j] = i;
                            changed = 1;
                        }
                    }
                }
            }
        }

        if (parent[snk_idx] < 0) break;  /* No augmenting path */

        /* Find bottleneck capacity along path */
        {
            int32 path_flow = INT32_MAX;
            int v = snk_idx;
            while (v != src_idx) {
                int u = parent[v];
                int32 res_cap = capacity[u * n + v] - flow[u * n + v] + flow[v * n + u];
                if (res_cap < path_flow) path_flow = res_cap;
                v = u;
            }

            /* Augment flow along path */
            v = snk_idx;
            while (v != src_idx) {
                int u = parent[v];
                int32 fwd_avail = capacity[u * n + v] - flow[u * n + v];
                if (fwd_avail >= path_flow) {
                    flow[u * n + v] += path_flow;
                    total_cost += path_flow * cost[u * n + v];
                } else {
                    /* Use forward edge first, then reverse edge */
                    flow[u * n + v] += fwd_avail;
                    total_cost += fwd_avail * cost[u * n + v];
                    flow[v * n + u] -= (path_flow - fwd_avail);
                    total_cost -= (path_flow - fwd_avail) * cost[v * n + u];
                }
                v = u;
            }

            total_flow += path_flow;
        }

        CHECK_FOR_INTERRUPTS();
    }

    /* Build result tuple */
    if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
        elog(ERROR, "return type must be a row type");
    tupdesc = BlessTupleDesc(tupdesc);

    values[0] = Int32GetDatum(total_flow);
    values[1] = Float8GetDatum(total_cost);

    tuple = heap_form_tuple(tupdesc, values, nulls);
    PG_RETURN_DATUM(HeapTupleGetDatum(tuple));
}

/*
 * pdb_flow_decomposition
 *
 * Decompose a max-flow into individual source-to-sink paths.
 * First computes max-flow using Edmonds-Karp, with every edge's capacity
 * 1, then extracts paths.
 *
 * Parameters:
 *   source_id: source node
 *   sink_id: sink node
 *
 * Returns (path_id, flow_amount, path_length) for each path.
 */
Datum
pdb_flow_decomposition(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int32   path_id;
        int32   flow_amount;
        int32   path_length;
    } PathEntry;

    typedef struct {
        PathEntry *entries;
        int count;
        int call_idx;
    } FlowState;

    FlowState *fstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int64 source_id = PG_GETARG_INT64(0);
        int64 sink_id = PG_GETARG_INT64(1);
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        {
            int gid = get_current_graph_id();
            StringInfoData q; initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
            appendStringInfoString(&q,
                "ORDER BY n.node_id");
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "flow_decomp: failed to load nodes");
            pfree(q.data);
        }

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        int src_idx = -1, snk_idx = -1;

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
            if (node_ids[i] == source_id) src_idx = i;
            if (node_ids[i] == sink_id) snk_idx = i;
        }

        if (src_idx < 0 || snk_idx < 0) {
            SPI_finish();
            elog(ERROR, "flow_decomp: source or sink not found");
        }

        /* Build capacity matrix */
        int32 *cap = pdb_dense_alloc(caller_ctx, n, sizeof(int32), true, "pdb_flow_decomposition");

        {
            int gid = get_current_graph_id();
            StringInfoData q; initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "flow_decomp: failed to load edges");
            pfree(q.data);
        }

        int num_edges = SPI_processed;
        for (i = 0; i < num_edges; i++) {
            bool isnull;
            int64 fn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
            int64 tn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 2, &isnull));
            int fi = -1, ti = -1;
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) {
                if (node_ids[j] == fn) fi = j;
                if (node_ids[j] == tn) ti = j;
                if (fi >= 0 && ti >= 0) break;
            }
            if (fi >= 0 && ti >= 0) {
                cap[fi * n + ti] = 1;
            }
        }

        SPI_finish();

        /* Compute max-flow using Edmonds-Karp (BFS augmenting paths) */
        int32 *fl = pdb_dense_alloc(CurrentMemoryContext, n, sizeof(int32), true, "pdb_flow_decomposition");
        int *parent = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);

        int max_flow_val = 0;
        int augment_count = 0;
        int max_augments = n * n;

        /* A node sends no flow to itself: no augmenting path, no paths. */
        while (src_idx != snk_idx && augment_count < max_augments) {
            /* BFS to find augmenting path */
            int qh = 0, qt = 0;
            memset(parent, -1, n * sizeof(int));
            parent[src_idx] = src_idx;
            queue[qt++] = src_idx;

            while (qh < qt && parent[snk_idx] < 0) {
                int u = queue[qh++];
                CHECK_FOR_INTERRUPTS();
                for (j = 0; j < n; j++) {
                    if (parent[j] >= 0) continue;
                    if (cap[u * n + j] - fl[u * n + j] + fl[j * n + u] > 0) {
                        parent[j] = u;
                        queue[qt++] = j;
                    }
                }
            }

            if (parent[snk_idx] < 0) break;

            /* Find bottleneck */
            {
                int32 bottleneck = INT32_MAX;
                int v = snk_idx;
                while (v != src_idx) {
                    int u = parent[v];
                    int32 res = cap[u * n + v] - fl[u * n + v] + fl[v * n + u];
                    if (res < bottleneck) bottleneck = res;
                    v = u;
                }

                /* Augment */
                v = snk_idx;
                while (v != src_idx) {
                    int u = parent[v];
                    int32 fwd = cap[u * n + v] - fl[u * n + v];
                    if (fwd >= bottleneck) {
                        fl[u * n + v] += bottleneck;
                    } else {
                        fl[u * n + v] += fwd;
                        fl[v * n + u] -= (bottleneck - fwd);
                    }
                    v = u;
                }

                max_flow_val += bottleneck;
            }

            augment_count++;
            CHECK_FOR_INTERRUPTS();
        }

        /* Decompose flow into paths */
        /* Each path: follow positive flow from source to sink */
        PathEntry *paths = palloc_extended(max_flow_val * sizeof(PathEntry), MCXT_ALLOC_HUGE);
        int path_count = 0;
        int32 *flow_copy = pdb_dense_alloc(CurrentMemoryContext, n, sizeof(int32), false, "pdb_flow_decomposition");
        memcpy(flow_copy, fl, pdb_dense_bytes(n, sizeof(int32), "pdb_flow_decomposition"));

        while (path_count < max_flow_val) {
            /* DFS from source following flow > 0 */
            int *path = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
            bool *visited = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
            int path_len = 0;
            int curr = src_idx;
            bool found = false;

            path[path_len++] = curr;
            visited[curr] = true;

            while (curr != snk_idx && !found) {
                bool moved = false;
                CHECK_FOR_INTERRUPTS();
                for (j = 0; j < n; j++) {
                    if (!visited[j] && flow_copy[curr * n + j] > 0) {
                        path[path_len++] = j;
                        visited[j] = true;
                        curr = j;
                        moved = true;
                        if (curr == snk_idx) found = true;
                        break;
                    }
                }
                if (!moved) break;
            }

            if (!found) {
                pfree(path);
                pfree(visited);
                break;
            }

            /* Find min flow along this path */
            {
                int32 min_flow = INT32_MAX;
                int k;
                for (k = 0; k < path_len - 1; k++) {
                    if (flow_copy[path[k] * n + path[k + 1]] < min_flow)
                        min_flow = flow_copy[path[k] * n + path[k + 1]];
                }

                /* Subtract flow */
                for (k = 0; k < path_len - 1; k++) {
                    flow_copy[path[k] * n + path[k + 1]] -= min_flow;
                }

                paths[path_count].path_id = path_count + 1;
                paths[path_count].flow_amount = min_flow;
                paths[path_count].path_length = path_len;
                path_count++;
            }

            pfree(path);
            pfree(visited);
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        fstate = palloc(sizeof(FlowState));
        fstate->entries = palloc_extended(path_count * sizeof(PathEntry), MCXT_ALLOC_HUGE);
        fstate->count = path_count;
        fstate->call_idx = 0;
        memcpy(fstate->entries, paths, path_count * sizeof(PathEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = fstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    fstate = (FlowState *) funcctx->user_fctx;

    if (fstate->call_idx < fstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = fstate->call_idx++;

        values[0] = Int32GetDatum(fstate->entries[idx].path_id);
        values[1] = Int32GetDatum(fstate->entries[idx].flow_amount);
        values[2] = Int32GetDatum(fstate->entries[idx].path_length);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
