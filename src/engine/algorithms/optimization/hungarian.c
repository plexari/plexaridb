/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Hungarian Algorithm (Kuhn-Munkres)
 * ====================================
 * Solve the assignment problem: find a minimum-cost perfect matching
 * in a weighted bipartite graph.
 *
 * Given a bipartite graph with edge weights, finds the assignment of
 * partition A nodes to partition B nodes that minimizes total cost.
 *
 * Algorithm:
 * 1. Verify graph is bipartite by breadth-first search (BFS) 2-coloring
 * 2. Build cost matrix from edge weights (properties->'weight')
 * 3. Run Hungarian algorithm on cost matrix
 * 4. Return optimal assignment pairs with costs
 *
 * Complexity: O(n^3) where n = max(|A|, |B|)
 *
 * Use Cases:
 * - Job/task assignment (workers to tasks, minimize cost)
 * - Resource allocation (servers to workloads)
 * - Embedding-based recommendation (minimize distance)
 * - Transportation/logistics optimization
 *
 * References:
 * - Kuhn (1955): "The Hungarian method for the assignment problem"
 * - Munkres (1957): "Algorithms for assignment and transportation problems"
 * - Jonker & Volgenant (1987): "A shortest augmenting path algorithm"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/memutils.h"
#include "utils/jsonb.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_hungarian_matching);
PG_FUNCTION_INFO_V1(pdb_hungarian_cost);

#define HUNGARIAN_INF 1e18

typedef struct HungarianResult {
    int64   *from_ids;
    int64   *to_ids;
    float8  *costs;
    int32    count;
    float8   total_cost;
} HungarianResult;

/*
 * Core Hungarian algorithm on an n x n cost matrix.
 * Returns assignment[i] = column assigned to row i (-1 if unassigned).
 */
static void
hungarian_solve(float8 *cost, int n, int *assignment)
{
    /*
     * Each working array is its own allocation in the current memory
     * context; block_size, block and off are unused.
     */
    Size   block_size;
    char  *block;
    float8 *u, *v, *minv;
    int    *p, *way;
    bool   *used;
    int     i, j;
    Size    off;

    (void) block_size;
    (void) block;
    (void) off;

    u    = (float8 *) palloc_extended((n + 1) * sizeof(float8), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    v    = (float8 *) palloc_extended((n + 1) * sizeof(float8), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    minv = (float8 *) palloc_extended((n + 1) * sizeof(float8), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    p    = (int *)    palloc_extended((n + 1) * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    way  = (int *)    palloc_extended((n + 1) * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    used = (bool *)   palloc_extended((n + 1) * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    for (i = 1; i <= n; i++) {
        int j0, j1;

        CHECK_FOR_INTERRUPTS();

        /* Reset per-row state */
        for (j = 0; j <= n; j++) {
            minv[j] = HUNGARIAN_INF;
            used[j] = false;
        }

        p[0] = i;
        j0 = 0;

        do {
            float8 delta = HUNGARIAN_INF;
            int    row_idx;
            CHECK_FOR_INTERRUPTS();

            used[j0] = true;
            row_idx = p[j0];
            j1 = -1;

            for (j = 1; j <= n; j++) {
                float8 cur;
                if (used[j]) continue;

                cur = cost[(row_idx - 1) * n + (j - 1)] - u[row_idx] - v[j];

                if (cur < minv[j]) {
                    minv[j] = cur;
                    way[j] = j0;
                }

                if (minv[j] < delta) {
                    delta = minv[j];
                    j1 = j;
                }
            }

            if (j1 < 0)
                break;

            for (j = 0; j <= n; j++) {
                if (used[j]) {
                    u[p[j]] += delta;
                    v[j] -= delta;
                } else {
                    minv[j] -= delta;
                }
            }

            j0 = j1;
        } while (p[j0] != 0);

        /* Update assignment chain */
        do {
            int prev = way[j0];
            p[j0] = p[prev];
            j0 = prev;
        } while (j0 != 0);
    }

    /* Extract assignment: row i -> col p_inv[i] */
    for (i = 0; i < n; i++)
        assignment[i] = -1;

    for (j = 1; j <= n; j++) {
        if (p[j] > 0 && p[j] <= n)
            assignment[p[j] - 1] = j - 1;
    }

    pfree(u);
    pfree(v);
    pfree(minv);
    pfree(p);
    pfree(way);
    pfree(used);
}

/*
 * Bipartite two-coloring by BFS, as in
 * structure/bipartite_matching.c.
 * Returns true if bipartite; fills color[i] = 0 or 1.
 */
static bool
hungarian_bipartite_color(int32 node_count,
                          int32 *edge_from, int32 *edge_to, int32 edge_count,
                          int32 *color)
{
    int32 *queue;
    int32  qs, qe;
    int    i, j;

    for (i = 0; i < node_count; i++)
        color[i] = -1;

    queue = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

    for (i = 0; i < node_count; i++) {
        if (color[i] >= 0) continue;

        color[i] = 0;
        qs = 0; qe = 0;
        queue[qe++] = i;

        while (qs < qe) {
            int32 u = queue[qs++];

            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < edge_count; j++) {
                int32 v = -1;
                if (edge_from[j] == u) v = edge_to[j];
                else if (edge_to[j] == u) v = edge_from[j];
                if (v < 0) continue;

                if (color[v] == -1) {
                    color[v] = 1 - color[u];
                    queue[qe++] = v;
                } else if (color[v] == color[u]) {
                    pfree(queue);
                    return false;
                }
            }
        }
    }

    pfree(queue);
    return true;
}

/*
 * Load graph, verify bipartite, build cost matrix, solve.
 */
static HungarianResult *
hungarian_compute(MemoryContext result_ctx)
{
    HungarianResult *result;
    int64  *node_ids = NULL;
    int32   node_count = 0;
    int32  *edge_from_idx = NULL, *edge_to_idx = NULL;
    float8 *edge_weight = NULL;
    int32   edge_count = 0;
    int32  *color = NULL;
    int32  *a_nodes = NULL, *b_nodes = NULL;
    int32   a_count = 0, b_count = 0;
    float8 *cost_matrix = NULL;
    int    *assignment = NULL;
    int     i, j, ret;
    int     n;
    MemoryContext caller_ctx;

    caller_ctx = CurrentMemoryContext;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    int gid = get_current_graph_id();
    StringInfoData q;

    /* Fetch nodes */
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
    if (node_count == 0) {
        SPI_finish();
        result = (HungarianResult *) MemoryContextAlloc(result_ctx, sizeof(HungarianResult));
        result->count = 0;
        result->total_cost = 0;
        result->from_ids = NULL;
        result->to_ids = NULL;
        result->costs = NULL;
        return result;
    }

    /* Allocate in caller context so data survives SPI_finish() */
    node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
    }

    /* Fetch edges with weights */
    initStringInfo(&q);
    appendStringInfoString(&q,
        "SELECT e.from_node, e.to_node, "
        "COALESCE((e.properties->>'weight')::float8, 1.0) AS weight "
        "FROM pdb_edges e ");
    pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
    ret = SPI_execute(q.data, true, 0);
    pfree(q.data);

    edge_count = (ret == SPI_OK_SELECT) ? (int32) SPI_processed : 0;
    edge_from_idx = (int32 *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    edge_to_idx = (int32 *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    edge_weight = (float8 *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(float8), MCXT_ALLOC_HUGE);

    if (ret == SPI_OK_SELECT) {
        for (i = 0; i < edge_count; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];

            CHECK_FOR_INTERRUPTS();
            int64 fid = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            int64 tid = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
            float8 w  = DatumGetFloat8(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 3, &isnull));
            if (isnull) w = 1.0;

            edge_from_idx[i] = -1;
            edge_to_idx[i] = -1;
            edge_weight[i] = w;

            for (j = 0; j < node_count; j++) {
                if (node_ids[j] == fid) edge_from_idx[i] = j;
                if (node_ids[j] == tid) edge_to_idx[i] = j;
            }
        }
    }

    SPI_finish();

    /* Bipartite check */
    color = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    if (!hungarian_bipartite_color(node_count, edge_from_idx, edge_to_idx, edge_count, color)) {
        pfree(color);
        pfree(edge_from_idx);
        pfree(edge_to_idx);
        pfree(edge_weight);
        pfree(node_ids);
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                        errmsg("graph is not bipartite")));
    }

    /* Separate into partitions A (color=0) and B (color=1) */
    a_nodes = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    b_nodes = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++) {
        if (color[i] == 0)
            a_nodes[a_count++] = i;
        else
            b_nodes[b_count++] = i;
    }

    if (a_count == 0 || b_count == 0) {
        result = (HungarianResult *) MemoryContextAlloc(result_ctx, sizeof(HungarianResult));
        result->count = 0;
        result->total_cost = 0;
        result->from_ids = NULL;
        result->to_ids = NULL;
        result->costs = NULL;
        pfree(color); pfree(a_nodes); pfree(b_nodes);
        pfree(edge_from_idx); pfree(edge_to_idx); pfree(edge_weight); pfree(node_ids);
        return result;
    }

    /* Build n x n cost matrix (n = max(a_count, b_count)) */
    n = (a_count > b_count) ? a_count : b_count;
    cost_matrix = (float8 *) pdb_dense_alloc(CurrentMemoryContext, n, sizeof(float8), false, "Hungarian matching");

    /* Initialize with large cost (no edge = very expensive) */
    for (i = 0; i < n * n; i++)
        cost_matrix[i] = HUNGARIAN_INF;

    /* Fill actual edge costs */
    for (i = 0; i < edge_count; i++) {
        int32 fi = edge_from_idx[i];
        int32 ti = edge_to_idx[i];
        int   row = -1, col = -1;
        CHECK_FOR_INTERRUPTS();

        if (fi < 0 || ti < 0) continue;

        /* Find position in partition arrays */
        if (color[fi] == 0 && color[ti] == 1) {
            for (j = 0; j < a_count; j++)
                if (a_nodes[j] == fi) { row = j; break; }
            for (j = 0; j < b_count; j++)
                if (b_nodes[j] == ti) { col = j; break; }
        } else if (color[fi] == 1 && color[ti] == 0) {
            for (j = 0; j < a_count; j++)
                if (a_nodes[j] == ti) { row = j; break; }
            for (j = 0; j < b_count; j++)
                if (b_nodes[j] == fi) { col = j; break; }
        }

        if (row >= 0 && col >= 0) {
            /* Keep minimum weight if multiple edges */
            if (edge_weight[i] < cost_matrix[row * n + col])
                cost_matrix[row * n + col] = edge_weight[i];
        }
    }

    /* Solve */
    assignment = (int *) palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
    hungarian_solve(cost_matrix, n, assignment);

    /* Collect results — only real assignments (not dummy padding) */
    {
        int     match_count = 0;
        int64  *res_from, *res_to;
        float8 *res_cost;
        float8  total = 0;
        int     idx;

        for (i = 0; i < a_count; i++) {
            if (assignment[i] >= 0 && assignment[i] < b_count &&
                cost_matrix[i * n + assignment[i]] < HUNGARIAN_INF)
                match_count++;
        }

        result = (HungarianResult *) MemoryContextAlloc(result_ctx, sizeof(HungarianResult));
        res_from = (int64 *) MemoryContextAllocExtended(result_ctx, Max(match_count, 1) * sizeof(int64), MCXT_ALLOC_HUGE);
        res_to   = (int64 *) MemoryContextAllocExtended(result_ctx, Max(match_count, 1) * sizeof(int64), MCXT_ALLOC_HUGE);
        res_cost = (float8 *) MemoryContextAllocExtended(result_ctx, Max(match_count, 1) * sizeof(float8), MCXT_ALLOC_HUGE);

        idx = 0;
        for (i = 0; i < a_count; i++) {
            if (assignment[i] >= 0 && assignment[i] < b_count &&
                cost_matrix[i * n + assignment[i]] < HUNGARIAN_INF) {
                res_from[idx] = node_ids[a_nodes[i]];
                res_to[idx]   = node_ids[b_nodes[assignment[i]]];
                res_cost[idx] = cost_matrix[i * n + assignment[i]];
                total += res_cost[idx];
                idx++;
            }
        }

        result->from_ids = res_from;
        result->to_ids = res_to;
        result->costs = res_cost;
        result->count = match_count;
        result->total_cost = total;
    }

    /* The working arrays are not freed one by one: the caller's memory
     * context releases them. */

    return result;
}

/*
 * pdb_hungarian_matching
 *
 * Find minimum-cost assignment in a weighted bipartite graph.
 * Edge weights come from properties->>'weight' (default 1.0).
 *
 * Returns:
 *   SET OF (from_node BIGINT, to_node BIGINT, cost FLOAT8)
 */
Datum
pdb_hungarian_matching(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        HungarianResult *hr;

        funcctx = SRF_FIRSTCALL_INIT();
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        hr = hungarian_compute(funcctx->multi_call_memory_ctx);

        tupdesc = CreateTemplateTupleDesc(3);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "from_node", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "to_node", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 3, "cost", FLOAT8OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->user_fctx = hr;
        funcctx->max_calls = hr->count;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        HungarianResult *hr = (HungarianResult *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int64GetDatum(hr->from_ids[idx]);
        values[1] = Int64GetDatum(hr->to_ids[idx]);
        values[2] = Float8GetDatum(hr->costs[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_hungarian_cost
 *
 * Return the total minimum cost of the optimal assignment.
 * Edge weights from properties->>'weight' (default 1.0).
 *
 * Returns:
 *   FLOAT8 - Total cost of optimal assignment
 */
Datum
pdb_hungarian_cost(PG_FUNCTION_ARGS)
{
    HungarianResult *hr;

    hr = hungarian_compute(CurrentMemoryContext);
    PG_RETURN_FLOAT8(hr->total_cost);
}
