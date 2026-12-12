/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Bellman-Ford Shortest Path Algorithm
 * =====================================
 * Single-source shortest paths supporting negative edge weights.
 *
 * The Bellman-Ford algorithm (1958) computes shortest paths from a single
 * source vertex to all other vertices, even when edges have negative weights.
 * It can also detect negative-weight cycles.
 *
 * Edges are read in the direction the caller names: 'outgoing' follows
 * each edge from its from_node, 'incoming' against it, and 'both' reads
 * every edge both ways, as an undirected graph.  A NULL weight counts as
 * 1.0.  Read both ways, a negative edge is a negative cycle on its own
 * (there and back), so 'both' refuses a graph with a negative weight.
 *
 * Algorithm:
 * - Relaxes all edges V-1 times
 * - After V-1 iterations, checks for negative-weight cycles (V-th iteration)
 * - If any distance decreases on the V-th iteration, a negative cycle exists
 *
 * Complexity: O(V * E) - slower than Dijkstra but handles negative weights
 *
 * Use Cases:
 * - Currency exchange arbitrage detection (negative cycle = profit)
 * - Network routing with variable costs
 * - Financial modeling with losses
 * - Any graph with negative edge weights
 * - Detecting negative cycles in graphs
 *
 * References:
 * - Bellman (1958): "On a routing problem"
 * - Ford (1956): "Network flow theory"
 * - Cormen et al. (2009): Introduction to Algorithms, Chapter 24.1
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"
#include <float.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */

/* Forward declarations */
PG_FUNCTION_INFO_V1(pdb_bellman_ford);
PG_FUNCTION_INFO_V1(pdb_has_negative_cycle);

/* Edge representation */
typedef struct BFEdge {
    int32 from_idx;
    int32 to_idx;
    float8 weight;
} BFEdge;

/* SRF state */
typedef struct BFState {
    int64 *node_ids;
    float8 *distances;
    int64 *predecessors;
    int32 node_count;
} BFState;

/* Which way the edges are read; see the file header. */
typedef enum BFDirection {
    BF_OUTGOING,
    BF_INCOMING,
    BF_BOTH
} BFDirection;

static BFDirection
parse_direction(text *direction_text)
{
    char *direction = pdb_direction_text(direction_text, PDB_DIRECTION_WORDS_LONG);

    if (strcmp(direction, "outgoing") == 0)
        return BF_OUTGOING;
    if (strcmp(direction, "incoming") == 0)
        return BF_INCOMING;
    if (strcmp(direction, "both") == 0)
        return BF_BOTH;
    ereport(ERROR,
            (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
             errmsg("direction must be 'both', 'outgoing', or 'incoming'")));
    return BF_OUTGOING;     /* not reached */
}

/*
 * Load the current graph's edges as directed arcs between node indexes,
 * oriented by direction: one arc per edge for 'outgoing' and 'incoming',
 * two for 'both'.  An edge with an end outside node_ids keeps index -1 and
 * is skipped by the relaxation.
 */
static BFEdge *
load_edges(int64 *node_ids, int32 node_count, int32 *edge_count,
           BFDirection direction)
{
    BFEdge *edges;
    StringInfoData query;
    int ret, i, j;
    int32 row_count;
    Size arc_count;
    int gid = get_current_graph_id();

    initStringInfo(&query);
    appendStringInfoString(&query,
        "SELECT e.from_node, e.to_node, "
        "CAST(COALESCE(e.weight, 1.0) AS DOUBLE PRECISION) AS w "
        "FROM pdb_edges e ");
    pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);

    ret = SPI_execute(query.data, true, 0);
    pfree(query.data);

    if (ret != SPI_OK_SELECT) {
        *edge_count = 0;
        return NULL;
    }

    row_count = SPI_processed;
    *edge_count = 0;
    if (row_count == 0)
        return NULL;
    if (direction == BF_BOTH && row_count > INT_MAX / 2)
        ereport(ERROR,
                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                 errmsg("too many edges for Bellman-Ford read both ways")));

    arc_count = row_count;
    if (direction == BF_BOTH)
        arc_count += row_count;
    edges = (BFEdge *) palloc_extended(arc_count * sizeof(BFEdge), MCXT_ALLOC_HUGE);

    for (i = 0; i < row_count; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        int64 from_node = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
        int64 to_node = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
        float8 weight = DatumGetFloat8(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 3, &isnull));
        int32 from_idx = -1, to_idx = -1;
        CHECK_FOR_INTERRUPTS();

        if (isnull)
            weight = 1.0;
        if (direction == BF_BOTH && weight < 0)
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("a negative edge weight read in both directions is a negative cycle"),
                     errdetail("The edge from " INT64_FORMAT " to " INT64_FORMAT " has weight %g.",
                               from_node, to_node, weight),
                     errhint("Pass direction 'outgoing' or 'incoming'.")));

        for (j = 0; j < node_count; j++) {
            if (node_ids[j] == from_node) from_idx = j;
            if (node_ids[j] == to_node) to_idx = j;
        }

        if (direction == BF_INCOMING) {
            int32 swap = from_idx;
            from_idx = to_idx;
            to_idx = swap;
        }
        edges[*edge_count].from_idx = from_idx;
        edges[*edge_count].to_idx = to_idx;
        edges[*edge_count].weight = weight;
        (*edge_count)++;
        if (direction == BF_BOTH) {
            edges[*edge_count].from_idx = to_idx;
            edges[*edge_count].to_idx = from_idx;
            edges[*edge_count].weight = weight;
            (*edge_count)++;
        }
    }

    return edges;
}

/*
 * Core Bellman-Ford algorithm over directed arcs.
 *
 * With source_idx >= 0 the distances are from that node.  With
 * source_idx < 0 every node starts at distance 0, as if a virtual source
 * had a zero-weight arc to each: the check then finds a negative cycle
 * anywhere in the graph, not only one reachable from a chosen node.
 *
 * Returns true if no negative cycle, false if negative cycle detected.
 */
static bool
bellman_ford_core(int32 node_count, BFEdge *edges, int32 edge_count,
                  int32 source_idx, float8 *dist, int32 *pred)
{
    int i, j;

    /* Initialize distances */
    for (i = 0; i < node_count; i++) {
        dist[i] = (source_idx < 0) ? 0.0 : DBL_MAX;
        pred[i] = -1;
    }
    if (source_idx >= 0)
        dist[source_idx] = 0.0;

    /* Relax all edges V-1 times */
    for (i = 0; i < node_count - 1; i++) {
        bool changed = false;

        for (j = 0; j < edge_count; j++) {
            int32 u = edges[j].from_idx;
            int32 v = edges[j].to_idx;
            float8 w = edges[j].weight;

            if (u < 0 || v < 0) continue;

            if (dist[u] < DBL_MAX && dist[u] + w < dist[v]) {
                dist[v] = dist[u] + w;
                pred[v] = u;
                changed = true;
            }
        }

        /* Early termination: no changes means the result is final */
        if (!changed)
            break;

        CHECK_FOR_INTERRUPTS();
    }

    /* Check for negative-weight cycles (V-th iteration) */
    for (j = 0; j < edge_count; j++) {
        int32 u = edges[j].from_idx;
        int32 v = edges[j].to_idx;
        float8 w = edges[j].weight;

        if (u < 0 || v < 0) continue;

        if (dist[u] < DBL_MAX && dist[u] + w < dist[v])
            return false;  /* Negative cycle detected */
    }

    return true;  /* No negative cycle */
}

/*
 * pdb_bellman_ford
 *
 * Compute shortest paths from a source node using Bellman-Ford algorithm.
 * Supports negative edge weights.  When it finds a negative-weight cycle it
 * raises a WARNING and still returns the distances it reached.
 *
 * Parameters:
 *   source_id: Source vertex (BIGINT)
 *   direction: 'outgoing', 'incoming' or 'both' (TEXT)
 *
 * Returns:
 *   SET OF (node_id BIGINT, distance DOUBLE PRECISION, predecessor BIGINT)
 */
Datum
pdb_bellman_ford(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        int64 source_id = PG_GETARG_INT64(0);
        BFDirection direction = parse_direction(PG_GETARG_TEXT_PP(1));
        int64 *node_ids;
        int32 node_count;
        int32 source_idx = -1;
        BFEdge *edges;
        int32 edge_count;
        float8 *dist;
        int32 *pred;
        bool no_neg_cycle;
        int i, ret;
        BFState *state;

        funcctx = SRF_FIRSTCALL_INIT();

        /* Do SPI work in caller's context */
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

        /* node_ids, dist and pred are read after SPI_finish: in the
         * caller's context, not the connection's, which SPI_finish frees. */
        node_ids = (int64 *) pdb_spi_palloc_huge(node_count * sizeof(int64));
        for (i = 0; i < node_count; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            if (node_ids[i] == source_id) source_idx = i;
        }

        if (source_idx < 0) {
            SPI_finish();
            ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                            errmsg("source node " INT64_FORMAT " not found", source_id)));
        }

        /* Load edges */
        edges = load_edges(node_ids, node_count, &edge_count, direction);

        /* Run Bellman-Ford */
        dist = (float8 *) pdb_spi_palloc_huge(node_count * sizeof(float8));
        pred = (int32 *) pdb_spi_palloc_huge(node_count * sizeof(int32));

        no_neg_cycle = bellman_ford_core(node_count, edges, edge_count,
                                         source_idx, dist, pred);

        SPI_finish();

        if (!no_neg_cycle)
            ereport(WARNING, (errmsg("negative-weight cycle detected in graph")));

        /* Switch to multi_call context for persistent storage */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = (BFState *) palloc(sizeof(BFState));
        state->node_count = node_count;
        state->node_ids = (int64 *) palloc_extended(node_count * sizeof(int64), MCXT_ALLOC_HUGE);
        state->distances = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);
        state->predecessors = (int64 *) palloc_extended(node_count * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < node_count; i++) {
            state->node_ids[i] = node_ids[i];
            state->distances[i] = dist[i];
            state->predecessors[i] = pred[i] >= 0 ? node_ids[pred[i]] : -1;
        }

        /* Build tuple descriptor */
        tupdesc = CreateTemplateTupleDesc(3);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "distance", FLOAT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 3, "predecessor", INT8OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->user_fctx = state;
        funcctx->max_calls = node_count;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        BFState *state = (BFState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int64GetDatum(state->node_ids[idx]);

        if (state->distances[idx] >= DBL_MAX) {
            nulls[1] = true;
        } else {
            values[1] = Float8GetDatum(state->distances[idx]);
        }

        if (state->predecessors[idx] < 0) {
            nulls[2] = true;
        } else {
            values[2] = Int64GetDatum(state->predecessors[idx]);
        }

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_has_negative_cycle
 *
 * Check whether the current graph holds a negative-weight cycle anywhere,
 * in any component, reading edges in the given direction.  'outgoing' and
 * 'incoming' find the same cycles; 'both' refuses a negative weight (see
 * load_edges).
 *
 * Parameters:
 *   direction: 'outgoing', 'incoming' or 'both' (TEXT)
 *
 * Returns:
 *   BOOLEAN - true if a negative-weight cycle was found.
 */
Datum
pdb_has_negative_cycle(PG_FUNCTION_ARGS)
{
    int64 *node_ids;
    int32 node_count;
    BFEdge *edges;
    int32 edge_count;
    float8 *dist;
    int32 *pred;
    bool no_neg_cycle;
    int i, ret;
    BFDirection direction = parse_direction(PG_GETARG_TEXT_PP(0));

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
        PG_RETURN_BOOL(false);
    }

    node_ids = (int64 *) palloc_extended(node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
    }

    edges = load_edges(node_ids, node_count, &edge_count, direction);

    dist = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);
    pred = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

    /* A virtual source reaches every node, so every component is searched. */
    no_neg_cycle = bellman_ford_core(node_count, edges, edge_count, -1, dist, pred);

    pfree(dist);
    pfree(pred);
    if (edges) pfree(edges);
    pfree(node_ids);

    SPI_finish();

    PG_RETURN_BOOL(!no_neg_cycle);
}
