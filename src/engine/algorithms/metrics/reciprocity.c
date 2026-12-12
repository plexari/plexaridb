/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Reciprocity
 * =================
 * Measure the tendency of directed edges to be reciprocated.
 *
 * Reciprocity r = number of reciprocated edges / total directed edges
 *
 * Also provides:
 * - Per-node reciprocity: fraction of node's edges that are reciprocated
 * - Dyad census: count of mutual, asymmetric, and null dyads
 *
 * Use Cases:
 * - Social network analysis (who follows back?)
 * - Web link analysis (do pages cross-link?)
 * - Communication network analysis
 * - Trust network characterization
 *
 * References:
 * - Garlaschelli & Loffredo (2004): "Patterns of link reciprocity in directed networks"
 * - Wasserman & Faust (1994): "Social Network Analysis"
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

PG_FUNCTION_INFO_V1(pdb_reciprocity);
PG_FUNCTION_INFO_V1(pdb_node_reciprocity);
PG_FUNCTION_INFO_V1(pdb_dyad_census);

/*
 * pdb_reciprocity
 *
 * Compute the global reciprocity of the directed graph.
 * r = (number of reciprocated edge pairs * 2) / total directed edges
 *
 * Returns:
 *   DOUBLE PRECISION - reciprocity (0 to 1), or NULL if no edges
 */
Datum
pdb_reciprocity(PG_FUNCTION_ARGS)
{
    int32 total_edges = 0;
    int32 reciprocated = 0;
    int i, j;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    if (({
        StringInfoData __q; int __r;
        initStringInfo(&__q);
        appendStringInfoString(&__q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&__q, "e", PDB_SCOPE_EDGE, get_current_graph_id());
        __r = SPI_execute(__q.data, true, 0);
        pfree(__q.data);
        __r;
    }) != SPI_OK_SELECT)
        elog(ERROR, "reciprocity: failed to load edges");

    total_edges = SPI_processed;
    if (total_edges == 0) {
        SPI_finish();
        PG_RETURN_NULL();
    }

    /* Read after SPI_finish: in the caller's context, not the
     * connection's, which SPI_finish frees. */
    int64 *from_arr = pdb_spi_palloc_huge(total_edges * sizeof(int64));
    int64 *to_arr = pdb_spi_palloc_huge(total_edges * sizeof(int64));

    for (i = 0; i < total_edges; i++) {
        bool isnull;
        from_arr[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
        to_arr[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                  SPI_tuptable->tupdesc, 2, &isnull));
    }

    SPI_finish();

    /* Count reciprocated edges */
    for (i = 0; i < total_edges; i++) {
        CHECK_FOR_INTERRUPTS();
        for (j = 0; j < total_edges; j++) {
            if (i != j && from_arr[i] == to_arr[j] && to_arr[i] == from_arr[j]) {
                reciprocated++;
                break; /* Count each direction once */
            }
        }
    }

    float8 r = (float8)reciprocated / (float8)total_edges;

    PG_RETURN_FLOAT8(r);
}

/*
 * pdb_node_reciprocity
 *
 * Compute per-node reciprocity: fraction of each node's edges that are reciprocated.
 *
 * Returns (node_id, out_edges, reciprocated_edges, reciprocity)
 */
Datum
pdb_node_reciprocity(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  *node_ids;
        int32  *out_edges;
        int32  *recip_edges;
        float8 *reciprocity;
        int     count;
        int     call_idx;
    } NodeRecipState;

    NodeRecipState *state;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;

        funcctx = SRF_FIRSTCALL_INIT();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        /* Load nodes */
        if (({
        StringInfoData __q; int __r;
        initStringInfo(&__q);
        appendStringInfoString(&__q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&__q, "n", PDB_SCOPE_NODE, get_current_graph_id());
        appendStringInfoString(&__q,
            "ORDER BY n.node_id");
        __r = SPI_execute(__q.data, true, 0);
        pfree(__q.data);
        __r;
    }) != SPI_OK_SELECT)
            elog(ERROR, "reciprocity: failed to load nodes");

        int n = SPI_processed;

        if (n == 0) {
            SPI_finish();
            oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
            state = palloc0(sizeof(NodeRecipState));
            state->count = 0;
            state->call_idx = 0;
            if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
                elog(ERROR, "return type must be a row type");
            funcctx->tuple_desc = BlessTupleDesc(tupdesc);
            funcctx->user_fctx = state;
            MemoryContextSwitchTo(oldcontext);
            SRF_RETURN_DONE(funcctx);
        }

        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        int i;
        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        /* Load edges */
        if (({
        StringInfoData __q; int __r;
        initStringInfo(&__q);
        appendStringInfoString(&__q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&__q, "e", PDB_SCOPE_EDGE, get_current_graph_id());
        __r = SPI_execute(__q.data, true, 0);
        pfree(__q.data);
        __r;
    }) != SPI_OK_SELECT)
            elog(ERROR, "reciprocity: failed to load edges");

        int num_edges = SPI_processed;
        int64 *from_arr = MemoryContextAllocExtended(caller_ctx, num_edges * sizeof(int64), MCXT_ALLOC_HUGE);
        int64 *to_arr = MemoryContextAllocExtended(caller_ctx, num_edges * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < num_edges; i++) {
            bool isnull;
            from_arr[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
            to_arr[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                      SPI_tuptable->tupdesc, 2, &isnull));
        }

        SPI_finish();

        /* Compute per-node reciprocity */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = palloc(sizeof(NodeRecipState));
        state->node_ids = palloc_extended(n * sizeof(int64), MCXT_ALLOC_HUGE);
        state->out_edges = palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE);
        state->recip_edges = palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE);
        state->reciprocity = palloc_extended(n * sizeof(float8), MCXT_ALLOC_HUGE);
        state->count = n;
        state->call_idx = 0;

        MemoryContextSwitchTo(oldcontext);

        for (i = 0; i < n; i++) {
            int64 nid = node_ids[i];
            int32 out = 0, recip = 0;
            int e, e2;

            state->node_ids[i] = nid;

            /* Count out-edges and reciprocated edges */
            for (e = 0; e < num_edges; e++) {
                CHECK_FOR_INTERRUPTS();
                if (from_arr[e] == nid) {
                    out++;
                    /* Check if reverse edge exists */
                    for (e2 = 0; e2 < num_edges; e2++) {
                        if (from_arr[e2] == to_arr[e] && to_arr[e2] == nid) {
                            recip++;
                            break;
                        }
                    }
                }
            }

            state->out_edges[i] = out;
            state->recip_edges[i] = recip;
            state->reciprocity[i] = (out > 0) ? (float8)recip / out : 0.0;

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
    state = (NodeRecipState *) funcctx->user_fctx;

    if (state->call_idx < state->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = state->call_idx++;

        values[0] = Int64GetDatum(state->node_ids[idx]);
        values[1] = Int32GetDatum(state->out_edges[idx]);
        values[2] = Int32GetDatum(state->recip_edges[idx]);
        values[3] = Float8GetDatum(state->reciprocity[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_dyad_census
 *
 * Count the three types of dyads in a directed graph:
 * - Mutual: both (i->j) and (j->i) exist
 * - Asymmetric: only one direction exists
 * - Null: no edge between i and j
 *
 * Returns (mutual, asymmetric, null_dyads)
 */
Datum
pdb_dyad_census(PG_FUNCTION_ARGS)
{
    TupleDesc tupdesc;
    Datum values[3];
    bool nulls[3] = {false, false, false};
    HeapTuple tuple;
    int i, j;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Load nodes */
    if (({
        StringInfoData __q; int __r;
        initStringInfo(&__q);
        appendStringInfoString(&__q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&__q, "n", PDB_SCOPE_NODE, get_current_graph_id());
        appendStringInfoString(&__q,
            "ORDER BY n.node_id");
        __r = SPI_execute(__q.data, true, 0);
        pfree(__q.data);
        __r;
    }) != SPI_OK_SELECT)
        elog(ERROR, "dyad_census: failed to load nodes");

    int n = SPI_processed;
    /* Read after SPI_finish: in the caller's context. */
    int64 *node_ids = pdb_spi_palloc_huge(n * sizeof(int64));
    for (i = 0; i < n; i++) {
        bool isnull;
        node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
    }

    /* Load edges into a quick lookup structure */
    if (({
        StringInfoData __q; int __r;
        initStringInfo(&__q);
        appendStringInfoString(&__q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&__q, "e", PDB_SCOPE_EDGE, get_current_graph_id());
        __r = SPI_execute(__q.data, true, 0);
        pfree(__q.data);
        __r;
    }) != SPI_OK_SELECT)
        elog(ERROR, "dyad_census: failed to load edges");

    int num_edges = SPI_processed;
    int64 *from_arr = pdb_spi_palloc_huge(num_edges * sizeof(int64));
    int64 *to_arr = pdb_spi_palloc_huge(num_edges * sizeof(int64));
    for (i = 0; i < num_edges; i++) {
        bool isnull;
        from_arr[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
        to_arr[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                  SPI_tuptable->tupdesc, 2, &isnull));
    }

    SPI_finish();

    int32 mutual = 0, asymmetric = 0;
    int64 total_dyads = (int64)n * (n - 1) / 2;

    /* For each unordered pair (i,j), check edge directions */
    for (i = 0; i < n; i++) {
        for (j = i + 1; j < n; j++) {
            bool ij_exists = false, ji_exists = false;
            int e;
            CHECK_FOR_INTERRUPTS();

            for (e = 0; e < num_edges; e++) {
                if (from_arr[e] == node_ids[i] && to_arr[e] == node_ids[j])
                    ij_exists = true;
                if (from_arr[e] == node_ids[j] && to_arr[e] == node_ids[i])
                    ji_exists = true;
                if (ij_exists && ji_exists) break;
            }

            if (ij_exists && ji_exists)
                mutual++;
            else if (ij_exists || ji_exists)
                asymmetric++;
        }
        if (i % 100 == 0) CHECK_FOR_INTERRUPTS();
    }

    int64 null_dyads = total_dyads - mutual - asymmetric;

    if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
        elog(ERROR, "return type must be a row type");
    tupdesc = BlessTupleDesc(tupdesc);

    values[0] = Int32GetDatum(mutual);
    values[1] = Int32GetDatum(asymmetric);
    values[2] = Int64GetDatum(null_dyads);

    tuple = heap_form_tuple(tupdesc, values, nulls);

    PG_RETURN_DATUM(HeapTupleGetDatum(tuple));
}
