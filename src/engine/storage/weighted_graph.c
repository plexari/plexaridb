/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Weighted Graph Utilities
 * ========================
 * Utilities for working with weighted graphs.
 *
 * Provides:
 * - Node strength: sum of edge weights incident to each node
 * - Weighted clustering coefficient: uses edge weights in triangle counting
 *
 * Node strength is the weighted analog of degree. It captures how
 * strongly connected a node is, not just how many connections it has.
 *
 * Use Cases:
 * - Social network influence (total interaction weight)
 * - Traffic network analysis (total flow capacity)
 * - Weighted community detection preprocessing
 *
 * References:
 * - Barrat et al. (2004): "The architecture of complex weighted networks"
 * - Opsahl et al. (2010): "Node centrality in weighted networks"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include "lib/stringinfo.h"
#include <math.h>
#include <string.h>

#include "plexaridb.h"   /* get_current_graph_id() for scoping reads */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_node_strength);
PG_FUNCTION_INFO_V1(pdb_weighted_clustering);

/*
 * pdb_node_strength
 *
 * Compute the strength (sum of edge weights) for each node.
 * Also reports the weighted degree and average weight.
 *
 * Returns (node_id, degree, strength, avg_weight).
 */
Datum
pdb_node_strength(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  degree;
        float8 strength;
        float8 avg_weight;
    } NSEntry;

    typedef struct {
        NSEntry *entries;
        int count;
        int call_idx;
    } NSState;

    NSState *nsstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        {
            StringInfoData q;
            int gid = get_current_graph_id();
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
            appendStringInfoString(&q,
                "ORDER BY n.node_id");
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "strength: failed to load nodes");
            pfree(q.data);
        }

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        int32 *degrees = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        float8 *strengths = MemoryContextAllocExtended(caller_ctx, n * sizeof(float8), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        /* Load edges with weights */
        {
            StringInfoData q;
            int gid = get_current_graph_id();
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node, COALESCE(e.weight, 1.0) as w FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "strength: failed to load edges");
            pfree(q.data);
        }

        int num_edges = SPI_processed;
        bool *counted = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_node_strength");

        for (i = 0; i < num_edges; i++) {
            bool isnull;
            int64 fn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
            int64 tn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 2, &isnull));
            float8 w = DatumGetFloat4(SPI_getbinval(SPI_tuptable->vals[i],
                                                     SPI_tuptable->tupdesc, 3, &isnull));
            CHECK_FOR_INTERRUPTS();
            if (isnull) w = 1.0;

            int fi = -1, ti = -1;
            for (j = 0; j < n; j++) {
                if (node_ids[j] == fn) fi = j;
                if (node_ids[j] == tn) ti = j;
                if (fi >= 0 && ti >= 0) break;
            }
            if (fi >= 0 && ti >= 0 && !counted[fi * n + ti]) {
                counted[fi * n + ti] = true;
                counted[ti * n + fi] = true;
                degrees[fi]++;
                degrees[ti]++;
                strengths[fi] += w;
                strengths[ti] += w;
            }
        }

        SPI_finish();

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        nsstate = palloc(sizeof(NSState));
        nsstate->entries = palloc_extended(n * sizeof(NSEntry), MCXT_ALLOC_HUGE);
        nsstate->count = n;
        nsstate->call_idx = 0;

        for (i = 0; i < n; i++) {
            nsstate->entries[i].node_id = node_ids[i];
            nsstate->entries[i].degree = degrees[i];
            nsstate->entries[i].strength = strengths[i];
            nsstate->entries[i].avg_weight = (degrees[i] > 0) ?
                strengths[i] / degrees[i] : 0;
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = nsstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    nsstate = (NSState *) funcctx->user_fctx;

    if (nsstate->call_idx < nsstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = nsstate->call_idx++;

        values[0] = Int64GetDatum(nsstate->entries[idx].node_id);
        values[1] = Int32GetDatum(nsstate->entries[idx].degree);
        values[2] = Float8GetDatum(nsstate->entries[idx].strength);
        values[3] = Float8GetDatum(nsstate->entries[idx].avg_weight);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_weighted_clustering
 *
 * Weighted clustering coefficient (Barrat et al. 2004):
 * C_w(i) = (1 / (s_i * (k_i - 1))) * sum over triangles containing i of (w_ij + w_ik) / 2
 *
 * This extends the standard clustering coefficient to account for edge weights.
 *
 * Returns (node_id, weighted_cc, unweighted_cc, strength).
 */
Datum
pdb_weighted_clustering(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        float8 weighted_cc;
        float8 unweighted_cc;
        float8 strength;
    } WCEntry;

    typedef struct {
        WCEntry *entries;
        int count;
        int call_idx;
    } WCState;

    WCState *wcstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j, k;

        funcctx = SRF_FIRSTCALL_INIT();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        {
            StringInfoData q;
            int gid = get_current_graph_id();
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
            appendStringInfoString(&q,
                "ORDER BY n.node_id");
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "weighted_cc: failed to load nodes");
            pfree(q.data);
        }

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_weighted_clustering");
        float8 *weights = pdb_dense_alloc(caller_ctx, n, sizeof(float8), true, "pdb_weighted_clustering");
        int *deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        float8 *strength = MemoryContextAllocExtended(caller_ctx, n * sizeof(float8), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        {
            StringInfoData q;
            int gid = get_current_graph_id();
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node, COALESCE(e.weight, 1.0) as w FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "weighted_cc: failed to load edges");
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
            CHECK_FOR_INTERRUPTS();
            if (isnull) w = 1.0;

            int fi = -1, ti = -1;
            for (j = 0; j < n; j++) {
                if (node_ids[j] == fn) fi = j;
                if (node_ids[j] == tn) ti = j;
                if (fi >= 0 && ti >= 0) break;
            }
            if (fi >= 0 && ti >= 0 && !adj[fi * n + ti]) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
                weights[fi * n + ti] = w;
                weights[ti * n + fi] = w;
                deg[fi]++;
                deg[ti]++;
                strength[fi] += w;
                strength[ti] += w;
            }
        }

        SPI_finish();

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        wcstate = palloc(sizeof(WCState));
        wcstate->entries = palloc_extended(n * sizeof(WCEntry), MCXT_ALLOC_HUGE);
        wcstate->count = n;
        wcstate->call_idx = 0;

        for (i = 0; i < n; i++) {
            float8 wcc = 0;
            float8 ucc = 0;
            int triangles = 0;
            float8 weighted_tri_sum = 0;
            int possible_triangles = deg[i] * (deg[i] - 1) / 2;

            if (deg[i] >= 2) {
                for (j = 0; j < n; j++) {
                    CHECK_FOR_INTERRUPTS();
                    if (!adj[i * n + j]) continue;
                    for (k = j + 1; k < n; k++) {
                        if (!adj[i * n + k] || !adj[j * n + k]) continue;
                        triangles++;
                        weighted_tri_sum += (weights[i * n + j] + weights[i * n + k]) / 2.0;
                    }
                }

                ucc = (possible_triangles > 0) ?
                    (float8)triangles / possible_triangles : 0;

                /* Barrat weighted CC */
                if (strength[i] > 0 && deg[i] > 1) {
                    wcc = weighted_tri_sum / (strength[i] * (deg[i] - 1));
                }
            }

            wcstate->entries[i].node_id = node_ids[i];
            wcstate->entries[i].weighted_cc = wcc;
            wcstate->entries[i].unweighted_cc = ucc;
            wcstate->entries[i].strength = strength[i];
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = wcstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    wcstate = (WCState *) funcctx->user_fctx;

    if (wcstate->call_idx < wcstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = wcstate->call_idx++;

        values[0] = Int64GetDatum(wcstate->entries[idx].node_id);
        values[1] = Float8GetDatum(wcstate->entries[idx].weighted_cc);
        values[2] = Float8GetDatum(wcstate->entries[idx].unweighted_cc);
        values[3] = Float8GetDatum(wcstate->entries[idx].strength);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
