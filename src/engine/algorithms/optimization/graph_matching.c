/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Matching (General)
 * ========================
 * Maximum matching for general (non-bipartite) graphs.
 *
 * A matching is a set of edges with no shared vertices.
 * The maximum matching has the most edges possible.
 *
 * Uses a greedy approximation (guaranteed 1/2-optimal)
 * which is efficient for large graphs.
 *
 * Provides:
 * - Maximum matching: greedy edge-disjoint matching
 * - Matching statistics: size, coverage, is_perfect
 *
 * Use Cases:
 * - Resource assignment (pair items optimally)
 * - Scheduling (pair tasks with resources)
 * - Network flow preprocessing
 *
 * References:
 * - Edmonds (1965): "Paths, trees, and flowers" (exact algorithm)
 * - Drake & Hougardy (2003): "A simple approximation algorithm"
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
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_max_matching);
PG_FUNCTION_INFO_V1(pdb_matching_stats);

/*
 * pdb_max_matching
 *
 * Find an approximate maximum matching using greedy algorithm.
 * Processes edges in ascending order of their smaller endpoint degree,
 * so low-degree vertices are matched first.  No augmenting paths are
 * searched: the result is maximal, at least half the maximum size.
 *
 * Returns (from_node, to_node, matching_order).
 */
Datum
pdb_max_matching(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  from_node;
        int64  to_node;
        int32  match_order;
    } MMEntry;

    typedef struct {
        MMEntry *entries;
        int count;
        int call_idx;
    } MMState;

    MMState *mmstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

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
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "matching: failed to load nodes");
        pfree(q.data);

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        int *deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        /* Collect edges */
        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        /* A fixed edge order: the greedy pass breaks ties in it. */
        appendStringInfoString(&q, "ORDER BY e.from_node, e.to_node");
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "matching: failed to load edges");
        pfree(q.data);

        int num_edges = SPI_processed;
        int *ef = MemoryContextAllocExtended(caller_ctx, num_edges * sizeof(int), MCXT_ALLOC_HUGE);
        int *et = MemoryContextAllocExtended(caller_ctx, num_edges * sizeof(int), MCXT_ALLOC_HUGE);
        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_max_matching");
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
                deg[fi]++;
                deg[ti]++;
                unique_edges++;
            }
        }

        SPI_finish();

        /* Sort edges by the smaller degree of their endpoints. */
        int *edge_order = palloc_extended(unique_edges * sizeof(int), MCXT_ALLOC_HUGE);
        for (i = 0; i < unique_edges; i++) edge_order[i] = i;

        for (i = 0; i < unique_edges - 1; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = i + 1; j < unique_edges; j++) {
                int min_i = (deg[ef[edge_order[i]]] < deg[et[edge_order[i]]]) ?
                    deg[ef[edge_order[i]]] : deg[et[edge_order[i]]];
                int min_j = (deg[ef[edge_order[j]]] < deg[et[edge_order[j]]]) ?
                    deg[ef[edge_order[j]]] : deg[et[edge_order[j]]];
                if (min_j < min_i) {
                    int tmp = edge_order[i];
                    edge_order[i] = edge_order[j];
                    edge_order[j] = tmp;
                }
            }
        }

        /* Greedy matching */
        bool *matched = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int match_count = 0;

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        mmstate = palloc(sizeof(MMState));
        /* A matching holds at most one edge per two nodes, and never more
         * edges than there are. */
        mmstate->entries = palloc_extended((Min(unique_edges, n / 2) + 1) * sizeof(MMEntry),
                                           MCXT_ALLOC_HUGE);
        mmstate->call_idx = 0;

        for (i = 0; i < unique_edges; i++) {
            int e = edge_order[i];
            int u = ef[e], v = et[e];
            if (!matched[u] && !matched[v]) {
                matched[u] = true;
                matched[v] = true;
                match_count++;
                mmstate->entries[match_count - 1].from_node = node_ids[u];
                mmstate->entries[match_count - 1].to_node = node_ids[v];
                mmstate->entries[match_count - 1].match_order = match_count;
            }
        }

        mmstate->count = match_count;

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = mmstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    mmstate = (MMState *) funcctx->user_fctx;

    if (mmstate->call_idx < mmstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = mmstate->call_idx++;

        values[0] = Int64GetDatum(mmstate->entries[idx].from_node);
        values[1] = Int64GetDatum(mmstate->entries[idx].to_node);
        values[2] = Int32GetDatum(mmstate->entries[idx].match_order);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_matching_stats
 *
 * Compute statistics about the maximum matching.
 *
 * Returns (matching_size, num_nodes, coverage, is_perfect).
 */
Datum
pdb_matching_stats(PG_FUNCTION_ARGS)
{
    TupleDesc tupdesc;
    Datum values[4];
    bool nulls[4] = {false, false, false, false};
    HeapTuple tuple;
    MemoryContext caller_ctx = CurrentMemoryContext;
    int i, j;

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
    if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
        elog(ERROR, "matching_stats: failed to load nodes");
    pfree(q.data);

    int n = SPI_processed;
    int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
    int *deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    for (i = 0; i < n; i++) {
        bool isnull;
        node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
    }

    bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_matching_stats");
    int *ef = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_matching_stats");
    int *et = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_matching_stats");
    int unique_edges = 0;

    initStringInfo(&q);
    appendStringInfoString(&q,
        "SELECT e.from_node, e.to_node FROM pdb_edges e ");
    pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
    appendStringInfoString(&q, "ORDER BY e.from_node, e.to_node");
    if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
        elog(ERROR, "matching_stats: failed to load edges");
    pfree(q.data);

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
        if (fi >= 0 && ti >= 0 && fi != ti && !adj[fi * n + ti]) {
            adj[fi * n + ti] = true;
            adj[ti * n + fi] = true;
            ef[unique_edges] = fi;
            et[unique_edges] = ti;
            deg[fi]++;
            deg[ti]++;
            unique_edges++;
        }
    }

    SPI_finish();

    (void)node_ids;

    /* Greedy matching (same as pdb_max_matching) */
    bool *matched = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    int match_count = 0;

    /* Sort by min-degree */
    int *edge_order = palloc_extended(unique_edges * sizeof(int), MCXT_ALLOC_HUGE);
    for (i = 0; i < unique_edges; i++) edge_order[i] = i;

    for (i = 0; i < unique_edges - 1; i++) {
        CHECK_FOR_INTERRUPTS();
        for (j = i + 1; j < unique_edges; j++) {
            int min_i = (deg[ef[edge_order[i]]] < deg[et[edge_order[i]]]) ?
                deg[ef[edge_order[i]]] : deg[et[edge_order[i]]];
            int min_j = (deg[ef[edge_order[j]]] < deg[et[edge_order[j]]]) ?
                deg[ef[edge_order[j]]] : deg[et[edge_order[j]]];
            if (min_j < min_i) {
                int tmp = edge_order[i]; edge_order[i] = edge_order[j]; edge_order[j] = tmp;
            }
        }
    }

    for (i = 0; i < unique_edges; i++) {
        int e = edge_order[i];
        if (!matched[ef[e]] && !matched[et[e]]) {
            matched[ef[e]] = true;
            matched[et[e]] = true;
            match_count++;
        }
    }

    float8 coverage = (n > 0) ? (float8)(2 * match_count) / n : 0;
    bool is_perfect = (2 * match_count == n);

    if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
        elog(ERROR, "return type must be a row type");
    tupdesc = BlessTupleDesc(tupdesc);

    values[0] = Int32GetDatum(match_count);
    values[1] = Int32GetDatum(n);
    values[2] = Float8GetDatum(coverage);
    values[3] = BoolGetDatum(is_perfect);

    tuple = heap_form_tuple(tupdesc, values, nulls);
    PG_RETURN_DATUM(HeapTupleGetDatum(tuple));
}
