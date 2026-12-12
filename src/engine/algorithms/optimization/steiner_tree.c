/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Steiner Tree Approximation
 * ===========================
 * Find a minimum-weight tree connecting a set of terminal nodes.
 *
 * Given a weighted graph and a subset of terminal vertices, the Steiner
 * tree problem asks for the minimum weight subgraph that connects all
 * terminals. This is NP-hard; this file uses the shortest-path heuristic.
 *
 * Algorithm (Shortest Path Heuristic):
 * 1. Start with the first terminal
 * 2. Repeat until all terminals are connected:
 *    a. Find the nearest unconnected terminal to the current tree
 *    b. Add the shortest path to the tree
 *
 * Approximation ratio: 2 * (1 - 1/L) where L = number of leaves in optimal
 *
 * Use Cases:
 * - Network design (connecting offices with minimum cable)
 * - VLSI circuit routing
 * - Multicast routing in networks
 * - Pipeline/infrastructure planning
 *
 * References:
 * - Kou, Markowsky & Berman (1981): "A fast algorithm for Steiner trees"
 * - Takahashi & Matsuyama (1980): "An approximate solution for the
 *   Steiner problem in graphs"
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
#include <float.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */

PG_FUNCTION_INFO_V1(pdb_steiner_tree);
PG_FUNCTION_INFO_V1(pdb_steiner_tree_cost);

typedef struct STEdge {
    int32 from_idx;
    int32 to_idx;
    float8 weight;
} STEdge;

typedef struct STResultEdge {
    int64 from_id;
    int64 to_id;
    float8 weight;
} STResultEdge;

typedef struct STState {
    STResultEdge *edges;
    int32 edge_count;
} STState;

/*
 * Dijkstra from source, returning distances and predecessors.
 * Treats graph as undirected.
 */
static __attribute__((unused)) void
dijkstra(int32 source_idx, int32 node_count,
         STEdge *edges, int32 edge_count,
         float8 *dist, int32 *pred)
{
    bool *visited;
    int i, j;

    visited = (bool *) palloc_extended(node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    for (i = 0; i < node_count; i++) {
        dist[i] = DBL_MAX;
        pred[i] = -1;
    }
    dist[source_idx] = 0.0;

    for (i = 0; i < node_count; i++) {
        int32 u = -1;
        float8 min_d = DBL_MAX;
        CHECK_FOR_INTERRUPTS();

        for (j = 0; j < node_count; j++) {
            if (!visited[j] && dist[j] < min_d) {
                min_d = dist[j];
                u = j;
            }
        }

        if (u < 0) break;
        visited[u] = true;

        for (j = 0; j < edge_count; j++) {
            int32 v = -1;
            float8 w = edges[j].weight;

            if (edges[j].from_idx == u)
                v = edges[j].to_idx;
            else if (edges[j].to_idx == u)
                v = edges[j].from_idx;

            if (v < 0 || visited[v]) continue;

            if (dist[u] + w < dist[v]) {
                dist[v] = dist[u] + w;
                pred[v] = u;
            }
        }
    }

    pfree(visited);
}

/*
 * Compute Steiner tree connecting terminal nodes.
 * Returns edges in the tree with their weights.
 */
static int32
compute_steiner_tree(int64 *node_ids, int32 node_count,
                     STEdge *edges, int32 edge_count,
                     int32 *terminal_idxs, int32 terminal_count,
                     STResultEdge **result_out, MemoryContext result_ctx)
{
    bool *in_tree;       /* nodes in current tree */
    bool *terminal_added; /* terminals connected */
    int32 terminals_left;
    STResultEdge *result;
    int32 result_count = 0;
    int32 result_cap;
    float8 *dist;
    int32 *pred;
    int i;

    if (terminal_count <= 1) {
        *result_out = (STResultEdge *) MemoryContextAlloc(result_ctx, sizeof(STResultEdge));
        return 0;
    }

    in_tree = (bool *) palloc_extended(node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    terminal_added = (bool *) palloc_extended(terminal_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    dist = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);
    pred = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

    /* Worst case: each terminal connection adds at most node_count-1 edges */
    result_cap = terminal_count * node_count;
    result = (STResultEdge *) palloc(result_cap * sizeof(STResultEdge));

    /* Start with first terminal */
    in_tree[terminal_idxs[0]] = true;
    terminal_added[0] = true;
    terminals_left = terminal_count - 1;

    while (terminals_left > 0) {
        float8 best_dist = DBL_MAX;
        int32 best_terminal = -1;
        int32 best_terminal_idx_in_list = -1;

        CHECK_FOR_INTERRUPTS();

        /* Find the terminal nearest the tree with one multi-source
         * Dijkstra search in which every tree node starts at distance 0. */
        for (i = 0; i < node_count; i++) {
            dist[i] = DBL_MAX;
            pred[i] = -1;
        }

        /* Multi-source Dijkstra: all tree nodes are sources */
        {
            bool *visited = (bool *) palloc_extended(node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
            int j;

            for (i = 0; i < node_count; i++) {
                if (in_tree[i])
                    dist[i] = 0.0;
            }

            for (i = 0; i < node_count; i++) {
                int32 u = -1;
                float8 min_d = DBL_MAX;
                CHECK_FOR_INTERRUPTS();

                for (j = 0; j < node_count; j++) {
                    if (!visited[j] && dist[j] < min_d) {
                        min_d = dist[j];
                        u = j;
                    }
                }

                if (u < 0) break;
                visited[u] = true;

                for (j = 0; j < edge_count; j++) {
                    int32 v = -1;
                    float8 w = edges[j].weight;

                    if (edges[j].from_idx == u)
                        v = edges[j].to_idx;
                    else if (edges[j].to_idx == u)
                        v = edges[j].from_idx;

                    if (v < 0 || visited[v]) continue;

                    if (dist[u] + w < dist[v]) {
                        dist[v] = dist[u] + w;
                        pred[v] = u;
                    }
                }
            }

            pfree(visited);
        }

        /* Find nearest unconnected terminal */
        for (i = 0; i < terminal_count; i++) {
            if (!terminal_added[i]) {
                int32 tidx = terminal_idxs[i];
                if (dist[tidx] < best_dist) {
                    best_dist = dist[tidx];
                    best_terminal = tidx;
                    best_terminal_idx_in_list = i;
                }
            }
        }

        if (best_terminal < 0 || best_dist >= DBL_MAX)
            break; /* Cannot connect remaining terminals */

        /* Trace path from best_terminal back to tree, add edges */
        {
            int32 curr = best_terminal;
            while (curr >= 0 && !in_tree[curr]) {
                int32 p = pred[curr];
                CHECK_FOR_INTERRUPTS();
                if (p < 0) break;

                /* Find the edge weight between p and curr */
                float8 edge_w = 1.0;
                int j;
                for (j = 0; j < edge_count; j++) {
                    if ((edges[j].from_idx == p && edges[j].to_idx == curr) ||
                        (edges[j].to_idx == p && edges[j].from_idx == curr)) {
                        edge_w = edges[j].weight;
                        break;
                    }
                }

                if (result_count < result_cap) {
                    result[result_count].from_id = node_ids[p];
                    result[result_count].to_id = node_ids[curr];
                    result[result_count].weight = edge_w;
                    result_count++;
                }

                in_tree[curr] = true;
                curr = p;
            }
        }

        terminal_added[best_terminal_idx_in_list] = true;
        terminals_left--;
    }

    /* Copy to result context */
    *result_out = (STResultEdge *) MemoryContextAllocExtended(result_ctx, Max(result_count, 1) * sizeof(STResultEdge), MCXT_ALLOC_HUGE);
    memcpy(*result_out, result, result_count * sizeof(STResultEdge));

    pfree(result);
    pfree(in_tree);
    pfree(terminal_added);
    pfree(dist);
    pfree(pred);

    return result_count;
}

/*
 * pdb_steiner_tree
 *
 * Find a Steiner tree connecting the given terminal nodes.
 *
 * Parameters:
 *   terminal_ids: BIGINT[] - array of terminal node IDs to connect
 *
 * Returns:
 *   SET OF (from_node BIGINT, to_node BIGINT, weight DOUBLE PRECISION)
 */
Datum
pdb_steiner_tree(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        MemoryContext caller_ctx;
        TupleDesc tupdesc;
        ArrayType *terminal_arr;
        int64 *terminal_ids;
        int32 terminal_count;
        int64 *node_ids;
        int32 node_count;
        STEdge *edges;
        int32 edge_count;
        int32 *terminal_idxs;
        STResultEdge *result_edges;
        int32 result_count;
        int i, j, ret;
        STState *state;
        int16 elmlen;
        bool elmbyval;
        char elmalign;
        Datum *elems;
        bool *nulls;
        int nelems;

        funcctx = SRF_FIRSTCALL_INIT();
        caller_ctx = CurrentMemoryContext;

        /* Parse terminal IDs array */
        terminal_arr = PG_GETARG_ARRAYTYPE_P(0);
        get_typlenbyvalalign(INT8OID, &elmlen, &elmbyval, &elmalign);
        deconstruct_array(terminal_arr, INT8OID, elmlen, elmbyval, elmalign,
                          &elems, &nulls, &nelems);

        terminal_count = nelems;
        terminal_ids = (int64 *) palloc_extended(terminal_count * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < terminal_count; i++)
            terminal_ids[i] = DatumGetInt64(elems[i]);

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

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
        }

        /* Map terminal IDs to indices */
        /* Read after SPI_finish: in the caller's context, as node_ids is. */
        terminal_idxs = (int32 *) MemoryContextAllocExtended(caller_ctx, terminal_count * sizeof(int32), MCXT_ALLOC_HUGE);
        for (i = 0; i < terminal_count; i++) {
            CHECK_FOR_INTERRUPTS();
            terminal_idxs[i] = -1;
            for (j = 0; j < node_count; j++) {
                if (node_ids[j] == terminal_ids[i]) {
                    terminal_idxs[i] = j;
                    break;
                }
            }
            if (terminal_idxs[i] < 0) {
                SPI_finish();
                ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                                errmsg("terminal node " INT64_FORMAT " not found", terminal_ids[i])));
            }
        }

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node, "
            "CAST(COALESCE(e.weight, 1.0) AS DOUBLE PRECISION) AS w FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        ret = SPI_execute(q.data, true, 0);
        pfree(q.data);

        edge_count = (ret == SPI_OK_SELECT) ? SPI_processed : 0;
        edges = (STEdge *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(STEdge), MCXT_ALLOC_HUGE);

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

        result_count = compute_steiner_tree(node_ids, node_count, edges, edge_count,
                                             terminal_idxs, terminal_count,
                                             &result_edges, caller_ctx);

        /* Store in multi_call context */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = (STState *) palloc(sizeof(STState));
        state->edge_count = result_count;
        state->edges = (STResultEdge *) palloc_extended(Max(result_count, 1) * sizeof(STResultEdge), MCXT_ALLOC_HUGE);
        memcpy(state->edges, result_edges, result_count * sizeof(STResultEdge));

        tupdesc = CreateTemplateTupleDesc(3);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "from_node", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "to_node", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 3, "weight", FLOAT8OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->user_fctx = state;
        funcctx->max_calls = result_count;

        MemoryContextSwitchTo(oldcontext);

        pfree(result_edges);
        pfree(terminal_idxs);
        pfree(terminal_ids);
        pfree(edges);
        pfree(node_ids);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        STState *state = (STState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int64GetDatum(state->edges[idx].from_id);
        values[1] = Int64GetDatum(state->edges[idx].to_id);
        values[2] = Float8GetDatum(state->edges[idx].weight);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_steiner_tree_cost
 *
 * Return the total cost of the Steiner tree connecting terminals.
 *
 * Parameters:
 *   terminal_ids: BIGINT[] - array of terminal node IDs
 *
 * Returns:
 *   DOUBLE PRECISION - Total weight of Steiner tree edges.
 */
Datum
pdb_steiner_tree_cost(PG_FUNCTION_ARGS)
{
    MemoryContext caller_ctx;
    ArrayType *terminal_arr;
    int64 *terminal_ids;
    int32 terminal_count;
    int64 *node_ids;
    int32 node_count;
    STEdge *edges;
    int32 edge_count;
    int32 *terminal_idxs;
    STResultEdge *result_edges;
    int32 result_count;
    float8 total_cost = 0.0;
    int i, j, ret;
    int16 elmlen;
    bool elmbyval;
    char elmalign;
    Datum *elems;
    int nelems;

    caller_ctx = CurrentMemoryContext;

    terminal_arr = PG_GETARG_ARRAYTYPE_P(0);
    get_typlenbyvalalign(INT8OID, &elmlen, &elmbyval, &elmalign);
    deconstruct_array(terminal_arr, INT8OID, elmlen, elmbyval, elmalign,
                      &elems, NULL, &nelems);

    terminal_count = nelems;
    terminal_ids = (int64 *) palloc_extended(terminal_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < terminal_count; i++)
        terminal_ids[i] = DatumGetInt64(elems[i]);

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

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
    if (node_count == 0) {
        SPI_finish();
        PG_RETURN_FLOAT8(0.0);
    }

    node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
    }

    /* Read after SPI_finish: in the caller's context, as node_ids is. */
    terminal_idxs = (int32 *) MemoryContextAllocExtended(caller_ctx, terminal_count * sizeof(int32), MCXT_ALLOC_HUGE);
    for (i = 0; i < terminal_count; i++) {
        CHECK_FOR_INTERRUPTS();
        terminal_idxs[i] = -1;
        for (j = 0; j < node_count; j++) {
            if (node_ids[j] == terminal_ids[i]) {
                terminal_idxs[i] = j;
                break;
            }
        }
        if (terminal_idxs[i] < 0) {
            SPI_finish();
            ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                            errmsg("terminal node " INT64_FORMAT " not found", terminal_ids[i])));
        }
    }

    initStringInfo(&q);
    appendStringInfoString(&q,
        "SELECT e.from_node, e.to_node, "
        "CAST(COALESCE(e.weight, 1.0) AS DOUBLE PRECISION) AS w FROM pdb_edges e ");
    pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
    ret = SPI_execute(q.data, true, 0);
    pfree(q.data);

    edge_count = (ret == SPI_OK_SELECT) ? SPI_processed : 0;
    edges = (STEdge *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(STEdge), MCXT_ALLOC_HUGE);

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

    result_count = compute_steiner_tree(node_ids, node_count, edges, edge_count,
                                         terminal_idxs, terminal_count,
                                         &result_edges, caller_ctx);

    for (i = 0; i < result_count; i++)
        total_cost += result_edges[i].weight;

    pfree(result_edges);
    pfree(terminal_idxs);
    pfree(terminal_ids);
    pfree(edges);
    pfree(node_ids);

    PG_RETURN_FLOAT8(total_cost);
}
