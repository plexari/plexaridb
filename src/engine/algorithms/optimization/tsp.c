/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Traveling Salesman Problem (TSP) Approximation
 * ================================================
 * Find an approximate solution to TSP using nearest-neighbor heuristic.
 *
 * Given a weighted graph, find the shortest Hamiltonian cycle (visiting
 * every node exactly once and returning to start). TSP is NP-hard, but
 * the nearest-neighbor heuristic gives reasonable results.
 *
 * Algorithm (Nearest Neighbor):
 * - Start at a given node
 * - At each step, visit the nearest unvisited node
 * - Return to the starting node
 * - Repeat from each starting node, keep the best tour
 *
 * Complexity: O(V^2) per starting node, O(V^3) for all starts
 *
 * Use Cases:
 * - Logistics and route optimization
 * - Circuit board drilling order
 * - Warehouse pick path optimization
 *
 * References:
 * - Rosenkrantz et al. (1977): nearest-neighbor heuristic analysis
 * - Cormen et al. (2009): Introduction to Algorithms, Chapter 35.2
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/memutils.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <float.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

/* Forward declarations */
PG_FUNCTION_INFO_V1(pdb_tsp_tour);
PG_FUNCTION_INFO_V1(pdb_tsp_cost);

/* State kept across calls of the set-returning function (SRF) */
typedef struct TSPState {
    int64 *tour;
    float8 *costs;
    int32 tour_len;
} TSPState;

/*
 * Build a weight matrix from edges.
 * weights[i * n + j] = weight of edge from node_ids[i] to node_ids[j]
 * DBL_MAX means no direct edge.
 * Allocates in result_ctx so it survives SPI_finish.
 */
static float8 *
build_weight_matrix(int64 *node_ids, int32 node_count, MemoryContext result_ctx)
{
    float8 *weights;
    int i, j, ret;

    weights = (float8 *) pdb_dense_alloc(result_ctx, node_count, sizeof(float8), false, "traveling salesman");

    for (i = 0; i < node_count * node_count; i++)
        weights[i] = DBL_MAX;

    for (i = 0; i < node_count; i++)
        weights[i * node_count + i] = 0.0;

    {
        int gid = get_current_graph_id();
        StringInfoData q;
        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node, "
            "CAST(COALESCE(e.weight, 1.0) AS DOUBLE PRECISION) AS w FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        ret = SPI_execute(q.data, true, 0);
        pfree(q.data);
    }

    if (ret == SPI_OK_SELECT) {
        for (i = 0; i < (int) SPI_processed; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            int64 to_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
            float8 weight = DatumGetFloat8(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 3, &isnull));
            int32 from_idx = -1, to_idx = -1;
            CHECK_FOR_INTERRUPTS();

            if (isnull) weight = 1.0;

            for (j = 0; j < node_count; j++) {
                if (node_ids[j] == from_id) from_idx = j;
                if (node_ids[j] == to_id) to_idx = j;
            }

            if (from_idx >= 0 && to_idx >= 0) {
                if (weight < weights[from_idx * node_count + to_idx])
                    weights[from_idx * node_count + to_idx] = weight;
                if (weight < weights[to_idx * node_count + from_idx])
                    weights[to_idx * node_count + from_idx] = weight;
            }
        }
    }

    return weights;
}

/*
 * Nearest-neighbor tour from a given starting node.
 * Returns total cost, fills tour array (length node_count + 1).
 */
static float8
nn_tour(float8 *weights, int32 node_count, int32 start_idx, int32 *tour)
{
    bool *visited = (bool *) palloc_extended(node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    float8 total_cost = 0.0;
    int32 current = start_idx;
    int step, j;

    tour[0] = start_idx;
    visited[start_idx] = true;

    for (step = 1; step < node_count; step++) {
        float8 best_dist = DBL_MAX;
        int32 best_next = -1;
        CHECK_FOR_INTERRUPTS();

        for (j = 0; j < node_count; j++) {
            if (!visited[j]) {
                float8 d = weights[current * node_count + j];
                if (d < best_dist) {
                    best_dist = d;
                    best_next = j;
                }
            }
        }

        if (best_next < 0 || best_dist >= DBL_MAX) {
            pfree(visited);
            return DBL_MAX;
        }

        tour[step] = best_next;
        visited[best_next] = true;
        total_cost += best_dist;
        current = best_next;
    }

    tour[node_count] = start_idx;

    pfree(visited);

    if (weights[current * node_count + start_idx] >= DBL_MAX)
        return DBL_MAX;

    total_cost += weights[current * node_count + start_idx];
    return total_cost;
}

/*
 * pdb_tsp_tour
 *
 * Find an approximate TSP tour using nearest-neighbor heuristic.
 * Tries all starting nodes and returns the best tour found.
 *
 * Parameters:
 *   start_id: Optional starting node (BIGINT, default: try all)
 *
 * Returns:
 *   SET OF (step INTEGER, node_id BIGINT, cost DOUBLE PRECISION)
 */
Datum
pdb_tsp_tour(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        MemoryContext caller_ctx;
        TupleDesc tupdesc;
        int64 start_id = PG_NARGS() > 0 && !PG_ARGISNULL(0) ? PG_GETARG_INT64(0) : -1;
        int64 *node_ids;
        int32 node_count;
        float8 *weights;
        int32 *best_tour;
        float8 best_cost = DBL_MAX;
        int32 *tour;
        int i, ret;
        TSPState *state;

        funcctx = SRF_FIRSTCALL_INIT();
        caller_ctx = CurrentMemoryContext;

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        {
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
        }
        if (ret != SPI_OK_SELECT)
            elog(ERROR, "Failed to fetch nodes");

        node_count = SPI_processed;
        if (node_count == 0) {
            SPI_finish();
            funcctx->max_calls = 0;
            SRF_RETURN_DONE(funcctx);
        }

        /* Allocate node_ids in caller context so it survives SPI_finish */
        node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < node_count; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
        }

        /* Build weight matrix in caller context */
        weights = build_weight_matrix(node_ids, node_count, caller_ctx);

        SPI_finish();

        /* Everything read above is in caller_ctx, so it outlives SPI_finish. */
        best_tour = (int32 *) palloc_extended((node_count + 1) * sizeof(int32), MCXT_ALLOC_HUGE);
        tour = (int32 *) palloc_extended((node_count + 1) * sizeof(int32), MCXT_ALLOC_HUGE);

        if (start_id >= 0) {
            int32 start_idx = -1;
            for (i = 0; i < node_count; i++) {
                if (node_ids[i] == start_id) {
                    start_idx = i;
                    break;
                }
            }
            if (start_idx >= 0) {
                best_cost = nn_tour(weights, node_count, start_idx, best_tour);
            }
        } else {
            for (i = 0; i < node_count; i++) {
                float8 cost = nn_tour(weights, node_count, i, tour);
                if (cost < best_cost) {
                    best_cost = cost;
                    memcpy(best_tour, tour, (node_count + 1) * sizeof(int32));
                }
                CHECK_FOR_INTERRUPTS();
            }
        }

        pfree(tour);

        if (best_cost >= DBL_MAX) {
            pfree(best_tour);
            pfree(node_ids);
            pfree(weights);
            funcctx->max_calls = 0;
            SRF_RETURN_DONE(funcctx);
        }

        /* Store results in multi_call context */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = (TSPState *) palloc(sizeof(TSPState));
        state->tour_len = node_count + 1;
        state->tour = (int64 *) palloc_extended(state->tour_len * sizeof(int64), MCXT_ALLOC_HUGE);
        state->costs = (float8 *) palloc_extended(state->tour_len * sizeof(float8), MCXT_ALLOC_HUGE);

        state->costs[0] = 0.0;
        state->tour[0] = node_ids[best_tour[0]];
        for (i = 1; i <= node_count; i++) {
            state->tour[i] = node_ids[best_tour[i]];
            state->costs[i] = weights[best_tour[i - 1] * node_count + best_tour[i]];
        }

        tupdesc = CreateTemplateTupleDesc(3);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "step", INT4OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "node_id", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 3, "cost", FLOAT8OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->user_fctx = state;
        funcctx->max_calls = state->tour_len;

        MemoryContextSwitchTo(oldcontext);

        pfree(best_tour);
        pfree(node_ids);
        pfree(weights);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        TSPState *state = (TSPState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int32GetDatum(idx);
        values[1] = Int64GetDatum(state->tour[idx]);
        values[2] = Float8GetDatum(state->costs[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_tsp_cost
 *
 * Return just the cost of the best TSP tour found.
 *
 * Returns:
 *   DOUBLE PRECISION - Total tour cost, or NULL if no Hamiltonian cycle exists.
 */
Datum
pdb_tsp_cost(PG_FUNCTION_ARGS)
{
    int64 *node_ids;
    int32 node_count;
    float8 *weights;
    int32 *tour;
    float8 best_cost = DBL_MAX;
    MemoryContext caller_ctx;
    int i, ret;

    caller_ctx = CurrentMemoryContext;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    {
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
    }
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "Failed to fetch nodes");

    node_count = SPI_processed;
    if (node_count == 0) {
        SPI_finish();
        PG_RETURN_NULL();
    }

    /* Allocate in caller context */
    node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
    }

    weights = build_weight_matrix(node_ids, node_count, caller_ctx);

    SPI_finish();

    /* Run a nearest-neighbor tour from each starting node. */
    tour = (int32 *) palloc_extended((node_count + 1) * sizeof(int32), MCXT_ALLOC_HUGE);

    for (i = 0; i < node_count; i++) {
        float8 cost = nn_tour(weights, node_count, i, tour);
        if (cost < best_cost)
            best_cost = cost;
        CHECK_FOR_INTERRUPTS();
    }

    pfree(tour);
    pfree(node_ids);
    pfree(weights);

    if (best_cost >= DBL_MAX)
        PG_RETURN_NULL();

    PG_RETURN_FLOAT8(best_cost);
}
