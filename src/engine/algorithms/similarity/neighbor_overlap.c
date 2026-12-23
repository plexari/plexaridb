/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Neighbor Overlap Coefficient
 * ============================
 * Compute the overlap coefficient between node neighborhoods.
 *
 * Overlap coefficient = |N(u) ∩ N(v)| / min(|N(u)|, |N(v)|)
 *
 * Unlike Jaccard (which divides by union), overlap coefficient is
 * sensitive to subset relationships: if all of u's neighbors are
 * also v's neighbors, overlap = 1 regardless of v's degree.
 *
 * Also provides:
 * - Dice coefficient: 2*|N(u)∩N(v)| / (|N(u)| + |N(v)|)
 * - Hub promoted index: |N(u)∩N(v)| / min(degree(u), degree(v))
 * - Hub depressed index: |N(u)∩N(v)| / max(degree(u), degree(v))
 *
 * Use Cases:
 * - Link prediction
 * - Detecting hierarchical relationships
 * - Measuring neighborhood similarity
 *
 * References:
 * - Dice (1945): "Measures of the Amount of Ecologic Association"
 * - Ravasz et al. (2002): "Hierarchical organization of modularity"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <string.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */

PG_FUNCTION_INFO_V1(pdb_overlap_coefficient);
PG_FUNCTION_INFO_V1(pdb_dice_coefficient);
PG_FUNCTION_INFO_V1(pdb_neighborhood_similarity);

/*
 * Helper: load neighbors for a given node.
 */
static int64 *
load_neighbors(int64 node_id, int64 *from_arr, int64 *to_arr, int num_edges,
               int *out_count)
{
    int64 *neighbors = palloc_extended(num_edges * 2 * sizeof(int64), MCXT_ALLOC_HUGE);
    int count = 0;
    int i;

    for (i = 0; i < num_edges; i++) {
        if (from_arr[i] == node_id)
            neighbors[count++] = to_arr[i];
        else if (to_arr[i] == node_id)
            neighbors[count++] = from_arr[i];
    }

    /* Remove duplicates (simple sort + unique) */
    /* Insertion sort */
    int j;
    for (i = 1; i < count; i++) {
        int64 key = neighbors[i];
        CHECK_FOR_INTERRUPTS();
        j = i - 1;
        while (j >= 0 && neighbors[j] > key) {
            neighbors[j + 1] = neighbors[j];
            j--;
        }
        neighbors[j + 1] = key;
    }
    /* Unique */
    if (count > 1) {
        int write = 1;
        for (i = 1; i < count; i++) {
            if (neighbors[i] != neighbors[write - 1])
                neighbors[write++] = neighbors[i];
        }
        count = write;
    }

    *out_count = count;
    return neighbors;
}

/*
 * Helper: count intersection of two sorted arrays.
 */
static int
sorted_intersection_count(int64 *a, int na, int64 *b, int nb)
{
    int i = 0, j = 0, count = 0;
    while (i < na && j < nb) {
        if (a[i] < b[j]) i++;
        else if (a[i] > b[j]) j++;
        else { count++; i++; j++; }
    }
    return count;
}

/*
 * Get one node's neighbors, sorted and without duplicates: from the graph
 * store through GraphView when there is one, otherwise from the edge
 * arrays the caller loaded through SPI.
 */
static int64 *
get_neighbors_for_pair(int64 node_id, int *out_count,
                       int64 *from_arr, int64 *to_arr, int num_edges)
{
    {
    GraphView *gv = graphview_default();
    if (gv != NULL)
    {
        int32 nc = 0;
        int64 *nb = graphview_get_neighbors(gv, node_id, &nc);
        int64 *result;
        int    i, j;

        if (!nb || nc == 0) { *out_count = 0; return NULL; }

        result = (int64 *) palloc_extended(nc * sizeof(int64), MCXT_ALLOC_HUGE);
        memcpy(result, nb, nc * sizeof(int64));

        /* Sort + dedupe — required by sorted_intersection_count */
        for (i = 1; i < nc; i++) {
            int64 key = result[i];
            CHECK_FOR_INTERRUPTS();
            j = i - 1;
            while (j >= 0 && result[j] > key) {
                result[j + 1] = result[j];
                j--;
            }
            result[j + 1] = key;
        }
        if (nc > 1) {
            int write = 1;
            for (i = 1; i < nc; i++) {
                if (result[i] != result[write - 1])
                    result[write++] = result[i];
            }
            nc = write;
        }
        *out_count = nc;
        return result;
    }
    }  /* end GraphView gv scope */
    return load_neighbors(node_id, from_arr, to_arr, num_edges, out_count);
}

/*
 * pdb_overlap_coefficient
 *
 * Compute overlap coefficient between two nodes' neighborhoods.
 * overlap = |N(u) ∩ N(v)| / min(|N(u)|, |N(v)|)
 *
 * Returns DOUBLE PRECISION, or NULL if either node has no neighbors.
 */
Datum
pdb_overlap_coefficient(PG_FUNCTION_ARGS)
{
    int64 u = PG_GETARG_INT64(0);
    int64 v = PG_GETARG_INT64(1);
    MemoryContext caller_ctx = CurrentMemoryContext;
    int64 *from_arr = NULL, *to_arr = NULL;
    int    num_edges = 0;

    /* Without a GraphView (no graph store for the current graph), load
     * every undirected edge through SPI, and get_neighbors_for_pair reads
     * neighbors from those arrays.  With one, the neighbors come from the
     * graph store and no SQL runs. */
    if (graphview_default() == NULL)
    {
        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        {
            int gid = get_current_graph_id();
            StringInfoData q;
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node FROM pdb_edges_undirected e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "overlap: failed to load edges");
            pfree(q.data);
        }

        num_edges = SPI_processed;
        from_arr = MemoryContextAllocExtended(caller_ctx, num_edges * sizeof(int64), MCXT_ALLOC_HUGE);
        to_arr   = MemoryContextAllocExtended(caller_ctx, num_edges * sizeof(int64), MCXT_ALLOC_HUGE);
        {
            int i;
            for (i = 0; i < num_edges; i++) {
                bool isnull;
                from_arr[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                            SPI_tuptable->tupdesc, 1, &isnull));
                to_arr[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                          SPI_tuptable->tupdesc, 2, &isnull));
            }
        }
        SPI_finish();
    }

    int nu_count, nv_count;
    int64 *nu = get_neighbors_for_pair(u, &nu_count, from_arr, to_arr, num_edges);
    int64 *nv = get_neighbors_for_pair(v, &nv_count, from_arr, to_arr, num_edges);

    int min_deg = (nu_count < nv_count) ? nu_count : nv_count;
    if (min_deg == 0) {
        if (nu) pfree(nu);
        if (nv) pfree(nv);
        PG_RETURN_NULL();
    }

    int intersection = sorted_intersection_count(nu, nu_count, nv, nv_count);
    if (nu)
        pfree(nu);
    if (nv)
        pfree(nv);

    PG_RETURN_FLOAT8((float8)intersection / min_deg);
}

/*
 * pdb_dice_coefficient
 *
 * Compute Dice coefficient between two nodes' neighborhoods.
 * dice = 2 * |N(u) ∩ N(v)| / (|N(u)| + |N(v)|)
 */
Datum
pdb_dice_coefficient(PG_FUNCTION_ARGS)
{
    int64 u = PG_GETARG_INT64(0);
    int64 v = PG_GETARG_INT64(1);
    MemoryContext caller_ctx = CurrentMemoryContext;
    int64 *from_arr = NULL, *to_arr = NULL;
    int    num_edges = 0;

    /* Without a GraphView (no graph store for the current graph), load
     * every undirected edge through SPI, and get_neighbors_for_pair reads
     * neighbors from those arrays.  With one, the neighbors come from the
     * graph store and no SQL runs. */
    if (graphview_default() == NULL)
    {
        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        {
            int gid = get_current_graph_id();
            StringInfoData q;
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node FROM pdb_edges_undirected e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "dice: failed to load edges");
            pfree(q.data);
        }

        num_edges = SPI_processed;
        from_arr = MemoryContextAllocExtended(caller_ctx, num_edges * sizeof(int64), MCXT_ALLOC_HUGE);
        to_arr   = MemoryContextAllocExtended(caller_ctx, num_edges * sizeof(int64), MCXT_ALLOC_HUGE);
        {
            int i;
            for (i = 0; i < num_edges; i++) {
                bool isnull;
                from_arr[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                            SPI_tuptable->tupdesc, 1, &isnull));
                to_arr[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                          SPI_tuptable->tupdesc, 2, &isnull));
            }
        }
        SPI_finish();
    }

    int nu_count, nv_count;
    int64 *nu = get_neighbors_for_pair(u, &nu_count, from_arr, to_arr, num_edges);
    int64 *nv = get_neighbors_for_pair(v, &nv_count, from_arr, to_arr, num_edges);

    if (nu_count + nv_count == 0) {
        if (nu) pfree(nu);
        if (nv) pfree(nv);
        PG_RETURN_NULL();
    }

    int intersection = sorted_intersection_count(nu, nu_count, nv, nv_count);
    if (nu)
        pfree(nu);
    if (nv)
        pfree(nv);

    PG_RETURN_FLOAT8((2.0 * intersection) / (nu_count + nv_count));
}

/*
 * pdb_neighborhood_similarity
 *
 * Compare the two ends of every relationship (each adjacent pair of nodes
 * once) using multiple similarity metrics.
 * Returns (node_u, node_v, overlap, dice, hub_promoted, hub_depressed)
 */
Datum
pdb_neighborhood_similarity(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  *u_ids;
        int64  *v_ids;
        float8 *overlap;
        float8 *dice;
        float8 *hub_promoted;
        float8 *hub_depressed;
        int     count;
        int     call_idx;
    } SimState;

    SimState *state;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;

        funcctx = SRF_FIRSTCALL_INIT();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        {
            int gid = get_current_graph_id();
            StringInfoData q;
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node FROM pdb_edges_undirected e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "neighborhood_similarity: failed to load edges");
            pfree(q.data);
        }

        int num_edges = SPI_processed;

        if (num_edges == 0) {
            SPI_finish();
            oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
            state = palloc0(sizeof(SimState));
            state->count = 0;
            state->call_idx = 0;
            if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
                elog(ERROR, "return type must be a row type");
            funcctx->tuple_desc = BlessTupleDesc(tupdesc);
            funcctx->user_fctx = state;
            MemoryContextSwitchTo(oldcontext);
            SRF_RETURN_DONE(funcctx);
        }

        int64 *from_arr = MemoryContextAllocExtended(caller_ctx, num_edges * sizeof(int64), MCXT_ALLOC_HUGE);
        int64 *to_arr = MemoryContextAllocExtended(caller_ctx, num_edges * sizeof(int64), MCXT_ALLOC_HUGE);
        int i;
        for (i = 0; i < num_edges; i++) {
            bool isnull;
            from_arr[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
            to_arr[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                      SPI_tuptable->tupdesc, 2, &isnull));
        }
        SPI_finish();

        /* Collect unique undirected edges */
        typedef struct { int64 u; int64 v; } Edge;
        Edge *edges = palloc_extended(num_edges * sizeof(Edge), MCXT_ALLOC_HUGE);
        int edge_count = 0;

        for (i = 0; i < num_edges; i++) {
            int64 u = from_arr[i] < to_arr[i] ? from_arr[i] : to_arr[i];
            int64 v = from_arr[i] < to_arr[i] ? to_arr[i] : from_arr[i];
            /* Check for duplicates */
            bool dup = false;
            int j;
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < edge_count; j++) {
                if (edges[j].u == u && edges[j].v == v) { dup = true; break; }
            }
            if (!dup) {
                edges[edge_count].u = u;
                edges[edge_count].v = v;
                edge_count++;
            }
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = palloc(sizeof(SimState));
        state->u_ids = palloc_extended(edge_count * sizeof(int64), MCXT_ALLOC_HUGE);
        state->v_ids = palloc_extended(edge_count * sizeof(int64), MCXT_ALLOC_HUGE);
        state->overlap = palloc_extended(edge_count * sizeof(float8), MCXT_ALLOC_HUGE);
        state->dice = palloc_extended(edge_count * sizeof(float8), MCXT_ALLOC_HUGE);
        state->hub_promoted = palloc_extended(edge_count * sizeof(float8), MCXT_ALLOC_HUGE);
        state->hub_depressed = palloc_extended(edge_count * sizeof(float8), MCXT_ALLOC_HUGE);
        state->count = edge_count;
        state->call_idx = 0;

        MemoryContextSwitchTo(oldcontext);

        for (i = 0; i < edge_count; i++) {
            int nu_count, nv_count;
            int64 *nu = load_neighbors(edges[i].u, from_arr, to_arr, num_edges, &nu_count);
            int64 *nv = load_neighbors(edges[i].v, from_arr, to_arr, num_edges, &nv_count);
            int intersection = sorted_intersection_count(nu, nu_count, nv, nv_count);

            state->u_ids[i] = edges[i].u;
            state->v_ids[i] = edges[i].v;

            int min_deg = (nu_count < nv_count) ? nu_count : nv_count;
            int max_deg = (nu_count > nv_count) ? nu_count : nv_count;

            state->overlap[i] = (min_deg > 0) ? (float8)intersection / min_deg : 0.0;
            state->dice[i] = (nu_count + nv_count > 0) ? (2.0 * intersection) / (nu_count + nv_count) : 0.0;
            state->hub_promoted[i] = (min_deg > 0) ? (float8)intersection / min_deg : 0.0;
            state->hub_depressed[i] = (max_deg > 0) ? (float8)intersection / max_deg : 0.0;

            if (nu)
                pfree(nu);
            if (nv)
                pfree(nv);
            if (i % 100 == 0) CHECK_FOR_INTERRUPTS();
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = state;
        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    state = (SimState *) funcctx->user_fctx;

    if (state->call_idx < state->count) {
        Datum values[6];
        bool nulls[6] = {false, false, false, false, false, false};
        HeapTuple tuple;
        int idx = state->call_idx++;

        values[0] = Int64GetDatum(state->u_ids[idx]);
        values[1] = Int64GetDatum(state->v_ids[idx]);
        values[2] = Float8GetDatum(state->overlap[idx]);
        values[3] = Float8GetDatum(state->dice[idx]);
        values[4] = Float8GetDatum(state->hub_promoted[idx]);
        values[5] = Float8GetDatum(state->hub_depressed[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
