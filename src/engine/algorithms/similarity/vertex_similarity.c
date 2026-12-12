/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Vertex Similarity Extended
 * ==========================
 * Advanced vertex similarity measures beyond Jaccard and cosine.
 *
 * Provides:
 * - Dice similarity: harmonic mean of overlap fractions
 * - Hub promoted similarity: overlap divided by the smaller degree
 *
 * These are important for link prediction and recommendation.
 *
 * Use Cases:
 * - Link prediction in social networks
 * - Recommendation systems
 * - Entity resolution
 *
 * References:
 * - Dice (1945): "Measures of the Amount of Ecologic Association"
 * - Ravasz et al. (2002): "Hierarchical Organization of Modularity"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <math.h>
#include <string.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_dice_similarity);
PG_FUNCTION_INFO_V1(pdb_hub_promoted_similarity);

/*
 * pdb_dice_similarity
 *
 * Compute Dice similarity between every pair of nodes, adjacent or not;
 * a pair in which neither node has a neighbor is left out.
 * Dice(u,v) = 2 * |N(u) ∩ N(v)| / (|N(u)| + |N(v)|)
 *
 * Parameters:
 *   threshold: minimum similarity to report (default 0.0)
 *
 * Returns (node_a, node_b, similarity).
 */
Datum
pdb_dice_similarity(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_a;
        int64  node_b;
        float8 similarity;
    } DSEntry;

    typedef struct {
        DSEntry *entries;
        int count;
        int call_idx;
    } DSState;

    DSState *dstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        float8 threshold = PG_NARGS() > 0 ? PG_GETARG_FLOAT8(0) : 0.0;
        int i, j, k;

        funcctx = SRF_FIRSTCALL_INIT();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        int gid = get_current_graph_id();
        StringInfoData nq, eq;

        initStringInfo(&nq);
        appendStringInfoString(&nq,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&nq, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&nq,
            "ORDER BY n.node_id");
        if (SPI_execute(nq.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "dice: failed to load nodes");
        pfree(nq.data);

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        int32 *degrees = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_dice_similarity");

        initStringInfo(&eq);
        appendStringInfoString(&eq,
            "SELECT e.from_node, e.to_node FROM pdb_edges_undirected e ");
        pdb_scope_join(&eq, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(eq.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "dice: failed to load edges");
        pfree(eq.data);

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
            if (fi >= 0 && ti >= 0 && !adj[fi * n + ti]) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
                degrees[fi]++;
                degrees[ti]++;
            }
        }

        SPI_finish();

        /* Compute Dice similarity for all pairs */
        DSEntry *results = pdb_dense_alloc(CurrentMemoryContext, n, sizeof(DSEntry), false, "pdb_dice_similarity");
        int result_count = 0;

        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = i + 1; j < n; j++) {
                int common = 0;
                float8 dice;
                CHECK_FOR_INTERRUPTS();

                for (k = 0; k < n; k++) {
                    if (adj[i * n + k] && adj[j * n + k])
                        common++;
                }

                if (degrees[i] + degrees[j] == 0) continue;
                dice = (2.0 * common) / (degrees[i] + degrees[j]);

                if (dice >= threshold) {
                    results[result_count].node_a = node_ids[i];
                    results[result_count].node_b = node_ids[j];
                    results[result_count].similarity = dice;
                    result_count++;
                }
            }
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        dstate = palloc(sizeof(DSState));
        dstate->entries = palloc_extended(result_count * sizeof(DSEntry), MCXT_ALLOC_HUGE);
        dstate->count = result_count;
        dstate->call_idx = 0;
        if (result_count > 0)
            memcpy(dstate->entries, results, result_count * sizeof(DSEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = dstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    dstate = (DSState *) funcctx->user_fctx;

    if (dstate->call_idx < dstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = dstate->call_idx++;

        values[0] = Int64GetDatum(dstate->entries[idx].node_a);
        values[1] = Int64GetDatum(dstate->entries[idx].node_b);
        values[2] = Float8GetDatum(dstate->entries[idx].similarity);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_hub_promoted_similarity
 *
 * Hub Promoted Index: |N(u) ∩ N(v)| / min(|N(u)|, |N(v)|)
 * This metric promotes connections through hubs.
 *
 * Parameters:
 *   threshold: minimum similarity to report (default 0.0)
 *
 * Returns (node_a, node_b, similarity).
 */
Datum
pdb_hub_promoted_similarity(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_a;
        int64  node_b;
        float8 similarity;
    } HPEntry;

    typedef struct {
        HPEntry *entries;
        int count;
        int call_idx;
    } HPState;

    HPState *hpstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        float8 threshold = PG_NARGS() > 0 ? PG_GETARG_FLOAT8(0) : 0.0;
        int i, j, k;

        funcctx = SRF_FIRSTCALL_INIT();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        int gid = get_current_graph_id();
        StringInfoData nq, eq;

        initStringInfo(&nq);
        appendStringInfoString(&nq,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&nq, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&nq,
            "ORDER BY n.node_id");
        if (SPI_execute(nq.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "hub_promoted: failed to load nodes");
        pfree(nq.data);

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        int32 *degrees = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_hub_promoted_similarity");

        initStringInfo(&eq);
        appendStringInfoString(&eq,
            "SELECT e.from_node, e.to_node FROM pdb_edges_undirected e ");
        pdb_scope_join(&eq, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(eq.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "hub_promoted: failed to load edges");
        pfree(eq.data);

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
            if (fi >= 0 && ti >= 0 && !adj[fi * n + ti]) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
                degrees[fi]++;
                degrees[ti]++;
            }
        }

        SPI_finish();

        HPEntry *results = pdb_dense_alloc(CurrentMemoryContext, n, sizeof(HPEntry), false, "pdb_hub_promoted_similarity");
        int result_count = 0;

        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = i + 1; j < n; j++) {
                int common = 0;
                int min_deg;
                float8 hpi;
                CHECK_FOR_INTERRUPTS();

                for (k = 0; k < n; k++) {
                    if (adj[i * n + k] && adj[j * n + k])
                        common++;
                }

                min_deg = (degrees[i] < degrees[j]) ? degrees[i] : degrees[j];
                if (min_deg == 0) continue;
                hpi = (float8)common / min_deg;

                if (hpi >= threshold) {
                    results[result_count].node_a = node_ids[i];
                    results[result_count].node_b = node_ids[j];
                    results[result_count].similarity = hpi;
                    result_count++;
                }
            }
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        hpstate = palloc(sizeof(HPState));
        hpstate->entries = palloc_extended(result_count * sizeof(HPEntry), MCXT_ALLOC_HUGE);
        hpstate->count = result_count;
        hpstate->call_idx = 0;
        if (result_count > 0)
            memcpy(hpstate->entries, results, result_count * sizeof(HPEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = hpstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    hpstate = (HPState *) funcctx->user_fctx;

    if (hpstate->call_idx < hpstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = hpstate->call_idx++;

        values[0] = Int64GetDatum(hpstate->entries[idx].node_a);
        values[1] = Int64GetDatum(hpstate->entries[idx].node_b);
        values[2] = Float8GetDatum(hpstate->entries[idx].similarity);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
