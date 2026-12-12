/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Edge Coloring
 * =============
 * Assign colors to edges such that no two adjacent edges share a color.
 *
 * By Vizing's theorem, every simple graph can be edge-colored with
 * at most max_degree + 1 colors.  This file colours greedily, edge by
 * edge, which does not reach that bound in general: greedy may need up to
 * 2 * max_degree - 1 colors.
 *
 * Provides:
 * - Edge coloring: greedy color assignment
 * - Chromatic index: the greedy coloring's color count, an upper bound
 *
 * Use Cases:
 * - Scheduling (parallel non-conflicting tasks)
 * - Network channel assignment
 * - Register allocation in compilers
 *
 * References:
 * - Vizing (1964): "On an estimate of the chromatic class of a p-graph"
 * - Misra & Gries (1992): "A constructive proof of Vizing's theorem"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "lib/stringinfo.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */
#include <string.h>

PG_FUNCTION_INFO_V1(pdb_edge_coloring);
PG_FUNCTION_INFO_V1(pdb_chromatic_index);

/*
 * pdb_edge_coloring
 *
 * Assign colors to edges using a greedy algorithm.
 * Adjacent edges (sharing a vertex) get different colors.
 *
 * Returns (from_node, to_node, color).
 */
Datum
pdb_edge_coloring(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  from_node;
        int64  to_node;
        int32  color;
    } ECEntry;

    typedef struct {
        ECEntry *entries;
        int count;
        int call_idx;
    } ECState;

    ECState *ecstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        {
            int _gid = get_current_graph_id();
            StringInfoData _nq;
            initStringInfo(&_nq);
            appendStringInfoString(&_nq,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&_nq, "n", PDB_SCOPE_NODE, _gid);
            appendStringInfoString(&_nq,
                "ORDER BY n.node_id");
            int _ret = SPI_execute(_nq.data, true, 0);
            pfree(_nq.data);
            if (_ret != SPI_OK_SELECT)
                elog(ERROR, "edge_color: failed to load nodes");
        }

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        {
            int _gid = get_current_graph_id();
            StringInfoData _eq;
            initStringInfo(&_eq);
            appendStringInfoString(&_eq,
                "SELECT e.from_node, e.to_node FROM pdb_edges e ");
            pdb_scope_join(&_eq, "e", PDB_SCOPE_EDGE, _gid);
            int _ret = SPI_execute(_eq.data, true, 0);
            pfree(_eq.data);
            if (_ret != SPI_OK_SELECT)
                elog(ERROR, "edge_color: failed to load edges");
        }

        int num_edges = SPI_processed;
        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_edge_coloring");
        int *ef = MemoryContextAllocExtended(caller_ctx, num_edges * sizeof(int), MCXT_ALLOC_HUGE);
        int *et = MemoryContextAllocExtended(caller_ctx, num_edges * sizeof(int), MCXT_ALLOC_HUGE);
        int unique_edges = 0;

        for (i = 0; i < num_edges; i++) {
            bool isnull;
            CHECK_FOR_INTERRUPTS();
            int64 fn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
            int64 tn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 2, &isnull));
            int fi = -1, ti = -1;
            for (j = 0; j < n; j++) {
                if (node_ids[j] == fn) fi = j;
                if (node_ids[j] == tn) ti = j;
                if (fi >= 0 && ti >= 0) break;
            }
            if (fi >= 0 && ti >= 0 && fi != ti && !adj[fi * n + ti]) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
                ef[unique_edges] = fi;
                et[unique_edges] = ti;
                unique_edges++;
            }
        }

        SPI_finish();

        /*
         * Greedy edge coloring.  An edge meets at most 2 * (n - 2) others at
         * its two endpoints, so one of the colors 1 .. 2n - 3 is always free
         * and the search below stops inside each node's row of max_colors
         * entries.
         */
        int max_colors = 2 * n;
        int *edge_color = palloc_extended(unique_edges * sizeof(int), MCXT_ALLOC_HUGE);
        bool *node_used_colors = palloc0((Size) n * max_colors * sizeof(bool));

        for (i = 0; i < unique_edges; i++) {
            int u = ef[i], v = et[i];
            /* Find smallest color not used by any edge incident to u or v */
            int c;
            CHECK_FOR_INTERRUPTS();
            for (c = 1; c < max_colors; c++) {
                if (!node_used_colors[(Size) u * max_colors + c] &&
                    !node_used_colors[(Size) v * max_colors + c])
                    break;
            }
            edge_color[i] = c;
            node_used_colors[(Size) u * max_colors + c] = true;
            node_used_colors[(Size) v * max_colors + c] = true;
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        ecstate = palloc(sizeof(ECState));
        ecstate->entries = palloc_extended(unique_edges * sizeof(ECEntry), MCXT_ALLOC_HUGE);
        ecstate->count = unique_edges;
        ecstate->call_idx = 0;

        for (i = 0; i < unique_edges; i++) {
            ecstate->entries[i].from_node = node_ids[ef[i]];
            ecstate->entries[i].to_node = node_ids[et[i]];
            ecstate->entries[i].color = edge_color[i];
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = ecstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    ecstate = (ECState *) funcctx->user_fctx;

    if (ecstate->call_idx < ecstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = ecstate->call_idx++;

        values[0] = Int64GetDatum(ecstate->entries[idx].from_node);
        values[1] = Int64GetDatum(ecstate->entries[idx].to_node);
        values[2] = Int32GetDatum(ecstate->entries[idx].color);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_chromatic_index
 *
 * Estimate the chromatic index (edge chromatic number) of the graph by
 * greedy edge coloring.  The count is an upper bound on the true index.
 * Returns (chromatic_index, max_degree, num_edges, is_class_one).
 *
 * Class 1: chromatic_index = max_degree
 * Class 2: chromatic_index = max_degree + 1
 * is_class_one is true when the greedy count is at most max_degree, so a
 * class 1 graph that greedy colors with more is reported false.
 */
Datum
pdb_chromatic_index(PG_FUNCTION_ARGS)
{
    TupleDesc tupdesc;
    Datum values[4];
    bool nulls[4] = {false, false, false, false};
    HeapTuple tuple;
    MemoryContext caller_ctx = CurrentMemoryContext;
    int i, j;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    {
        int _gid = get_current_graph_id();
        StringInfoData _nq;
        initStringInfo(&_nq);
        appendStringInfoString(&_nq,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&_nq, "n", PDB_SCOPE_NODE, _gid);
        appendStringInfoString(&_nq,
            "ORDER BY n.node_id");
        int _ret = SPI_execute(_nq.data, true, 0);
        pfree(_nq.data);
        if (_ret != SPI_OK_SELECT)
            elog(ERROR, "chrom_idx: failed to load nodes");
    }

    int n = SPI_processed;
    int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
    int *deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    for (i = 0; i < n; i++) {
        bool isnull;
        node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
    }

    bool *adj_mat = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_chromatic_index");
    int *ef = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_chromatic_index");
    int *et = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_chromatic_index");
    int unique_edges = 0;

    {
        int _gid = get_current_graph_id();
        StringInfoData _eq;
        initStringInfo(&_eq);
        appendStringInfoString(&_eq,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&_eq, "e", PDB_SCOPE_EDGE, _gid);
        int _ret = SPI_execute(_eq.data, true, 0);
        pfree(_eq.data);
        if (_ret != SPI_OK_SELECT)
            elog(ERROR, "chrom_idx: failed to load edges");
    }

    int num_edges = SPI_processed;
    for (i = 0; i < num_edges; i++) {
        bool isnull;
        CHECK_FOR_INTERRUPTS();
        int64 fn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                SPI_tuptable->tupdesc, 1, &isnull));
        int64 tn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                SPI_tuptable->tupdesc, 2, &isnull));
        int fi = -1, ti = -1;
        for (j = 0; j < n; j++) {
            if (node_ids[j] == fn) fi = j;
            if (node_ids[j] == tn) ti = j;
            if (fi >= 0 && ti >= 0) break;
        }
        if (fi >= 0 && ti >= 0 && fi != ti && !adj_mat[fi * n + ti]) {
            adj_mat[fi * n + ti] = true;
            adj_mat[ti * n + fi] = true;
            ef[unique_edges] = fi;
            et[unique_edges] = ti;
            deg[fi]++;
            deg[ti]++;
            unique_edges++;
        }
    }

    SPI_finish();

    (void)node_ids;

    int max_deg = 0;
    for (i = 0; i < n; i++) {
        if (deg[i] > max_deg) max_deg = deg[i];
    }

    /*
     * Greedy edge coloring; its color count is the estimate.  An edge meets
     * at most 2 * (max_deg - 1) others at its two endpoints, so one of the
     * colors 1 .. 2 * max_deg - 1 is always free and the search below stops
     * inside each node's row of max_colors entries.
     */
    int max_colors = 2 * max_deg + 1;
    bool *node_used = palloc0((Size) n * max_colors * sizeof(bool));
    int colors_used = 0;

    for (i = 0; i < unique_edges; i++) {
        int u = ef[i], v = et[i];
        int c;
        CHECK_FOR_INTERRUPTS();
        for (c = 1; c < max_colors; c++) {
            if (!node_used[(Size) u * max_colors + c] &&
                !node_used[(Size) v * max_colors + c])
                break;
        }
        node_used[(Size) u * max_colors + c] = true;
        node_used[(Size) v * max_colors + c] = true;
        if (c > colors_used) colors_used = c;
    }

    bool is_class_one = (colors_used <= max_deg);

    if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
        elog(ERROR, "return type must be a row type");
    tupdesc = BlessTupleDesc(tupdesc);

    values[0] = Int32GetDatum(colors_used);
    values[1] = Int32GetDatum(max_deg);
    values[2] = Int32GetDatum(unique_edges);
    values[3] = BoolGetDatum(is_class_one);

    tuple = heap_form_tuple(tupdesc, values, nulls);
    PG_RETURN_DATUM(HeapTupleGetDatum(tuple));
}
