/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Network Hierarchy Analysis
 * ==========================
 * Detect and quantify hierarchical structure in networks.
 *
 * Provides:
 * - Hierarchy level: assign nodes to hierarchy levels via degree-based ordering
 * - Hierarchy metrics: global hierarchy measures
 *
 * Use Cases:
 * - Organizational network analysis
 * - Influence chain detection
 * - Network stratification
 *
 * References:
 * - Luo & Magee (2011): "Detecting evolving patterns of self-organizing networks"
 * - Mones et al. (2012): "Hierarchy measure for complex networks"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "lib/stringinfo.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <string.h>
#include <math.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_hierarchy_levels);
PG_FUNCTION_INFO_V1(pdb_hierarchy_metrics);

/*
 * pdb_hierarchy_levels
 *
 * Assign hierarchy levels to nodes based on iterative leaf removal.
 * Level 0 = leaves (degree 1), Level 1 = next layer after removing leaves, etc.
 * This peeling process reveals the hierarchical core structure.
 *
 * Returns (node_id, hierarchy_level, degree, is_core).
 */
Datum
pdb_hierarchy_levels(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  level;
        int32  degree;
        int32  is_core;
    } HLEntry;

    typedef struct {
        HLEntry *entries;
        int count;
        int call_idx;
    } HLState;

    HLState *hlstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        {
            int gid = get_current_graph_id();
            StringInfoData q; initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
            appendStringInfoString(&q,
                "ORDER BY n.node_id");
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "hierarchy: failed to load nodes");
            pfree(q.data);
        }

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_hierarchy_levels");
        int *deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        {
            int gid = get_current_graph_id();
            StringInfoData q; initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "hierarchy: failed to load edges");
            pfree(q.data);
        }

        int num_edges = SPI_processed;
        for (i = 0; i < num_edges; i++) {
            CHECK_FOR_INTERRUPTS();
            bool isnull;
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
            if (fi >= 0 && ti >= 0 && !adj[fi * n + ti]) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
                deg[fi]++;
                deg[ti]++;
            }
        }

        SPI_finish();

        /* Iterative leaf removal to determine hierarchy levels */
        int *level = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *orig_deg = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        bool *removed = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int *cur_deg = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        memcpy(cur_deg, deg, n * sizeof(int));
        memcpy(orig_deg, deg, n * sizeof(int));

        for (i = 0; i < n; i++) level[i] = -1;

        int current_level = 0;
        int remaining = n;

        while (remaining > 0) {
            CHECK_FOR_INTERRUPTS();
            /* Find nodes with degree <= 1 in remaining graph */
            bool found_any = false;
            for (i = 0; i < n; i++) {
                if (!removed[i] && cur_deg[i] <= 1) {
                    level[i] = current_level;
                    removed[i] = true;
                    remaining--;
                    found_any = true;
                }
            }

            if (!found_any) {
                /* All remaining nodes have degree >= 2 -- they form the core */
                for (i = 0; i < n; i++) {
                    if (!removed[i]) {
                        level[i] = current_level;
                        removed[i] = true;
                        remaining--;
                    }
                }
                break;
            }

            /* Update degrees after removal */
            for (i = 0; i < n; i++) {
                CHECK_FOR_INTERRUPTS();
                if (removed[i] && level[i] == current_level) {
                    for (j = 0; j < n; j++) {
                        if (adj[i * n + j] && !removed[j])
                            cur_deg[j]--;
                    }
                }
            }
            current_level++;
        }

        int max_level = 0;
        for (i = 0; i < n; i++)
            if (level[i] > max_level) max_level = level[i];

        /* Build results */
        HLEntry *results = palloc_extended(n * sizeof(HLEntry), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            results[i].node_id = node_ids[i];
            results[i].level = level[i];
            results[i].degree = orig_deg[i];
            results[i].is_core = (level[i] == max_level) ? 1 : 0;
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        hlstate = palloc(sizeof(HLState));
        hlstate->entries = palloc_extended(n * sizeof(HLEntry), MCXT_ALLOC_HUGE);
        hlstate->count = n;
        hlstate->call_idx = 0;
        memcpy(hlstate->entries, results, n * sizeof(HLEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = hlstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    hlstate = (HLState *) funcctx->user_fctx;

    if (hlstate->call_idx < hlstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = hlstate->call_idx++;

        values[0] = Int64GetDatum(hlstate->entries[idx].node_id);
        values[1] = Int32GetDatum(hlstate->entries[idx].level);
        values[2] = Int32GetDatum(hlstate->entries[idx].degree);
        values[3] = Int32GetDatum(hlstate->entries[idx].is_core);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_hierarchy_metrics
 *
 * Compute global hierarchy metrics for the graph.
 * - num_levels: number of hierarchy levels from leaf peeling
 * - hierarchy_index: normalized depth (num_levels / (n - 1))
 * - degree_variance: variance of degree distribution
 * - gini_coefficient: Gini of degree distribution (measures inequality)
 *
 * Returns single row (num_levels, hierarchy_index, degree_variance, gini_coefficient).
 */
Datum
pdb_hierarchy_metrics(PG_FUNCTION_ARGS)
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
        int gid = get_current_graph_id();
        StringInfoData q; initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&q,
            "ORDER BY n.node_id");
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "hierarchy_metrics: failed to load nodes");
        pfree(q.data);
    }

    int n = SPI_processed;
    int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

    for (i = 0; i < n; i++) {
        bool isnull;
        node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
    }

    bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_hierarchy_metrics");
    int *deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    {
        int gid = get_current_graph_id();
        StringInfoData q; initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "hierarchy_metrics: failed to load edges");
        pfree(q.data);
    }

    int num_edges = SPI_processed;
    for (i = 0; i < num_edges; i++) {
        CHECK_FOR_INTERRUPTS();
        bool isnull;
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
        if (fi >= 0 && ti >= 0 && !adj[fi * n + ti]) {
            adj[fi * n + ti] = true;
            adj[ti * n + fi] = true;
            deg[fi]++;
            deg[ti]++;
        }
    }

    SPI_finish();

    /* Iterative leaf removal for hierarchy depth */
    bool *removed = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    int *cur_deg = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
    memcpy(cur_deg, deg, n * sizeof(int));

    int num_levels = 0;
    int remaining = n;

    /*
     * Each round removes every node of degree 0 or 1, then lowers the
     * degree of the survivors next to the nodes removed in that round
     * only: a node removed in an earlier round already lowered its
     * neighbours' degrees once.
     */
    int *round_removed = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
    while (remaining > 0) {
        CHECK_FOR_INTERRUPTS();
        int n_round = 0;
        for (i = 0; i < n; i++) {
            if (!removed[i] && cur_deg[i] <= 1)
                round_removed[n_round++] = i;
        }
        if (n_round == 0)
            break;
        for (i = 0; i < n_round; i++) {
            removed[round_removed[i]] = true;
            remaining--;
        }
        /* Update degrees */
        for (i = 0; i < n_round; i++) {
            int r = round_removed[i];
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) {
                if (adj[r * n + j] && !removed[j])
                    cur_deg[j]--;
            }
        }
        num_levels++;
    }

    double hierarchy_index = (n > 1) ? (double)num_levels / (n - 1) : 0;

    /* Degree variance */
    double mean_deg = 0;
    for (i = 0; i < n; i++) mean_deg += deg[i];
    mean_deg = (n > 0) ? mean_deg / n : 0;

    double variance = 0;
    for (i = 0; i < n; i++) {
        double diff = deg[i] - mean_deg;
        variance += diff * diff;
    }
    variance = (n > 0) ? variance / n : 0;

    /* Gini coefficient of degree distribution */
    /* Sort degrees for Gini computation */
    int *sorted_deg = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
    memcpy(sorted_deg, deg, n * sizeof(int));
    for (i = 0; i < n - 1; i++) {
        CHECK_FOR_INTERRUPTS();
        for (j = i + 1; j < n; j++) {
            if (sorted_deg[j] < sorted_deg[i]) {
                int tmp = sorted_deg[i];
                sorted_deg[i] = sorted_deg[j];
                sorted_deg[j] = tmp;
            }
        }
    }

    double gini = 0;
    double sum_deg = 0;
    for (i = 0; i < n; i++) sum_deg += sorted_deg[i];

    if (sum_deg > 0 && n > 1) {
        double sum_abs_diff = 0;
        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) {
                sum_abs_diff += abs(sorted_deg[i] - sorted_deg[j]);
            }
        }
        gini = sum_abs_diff / (2.0 * n * sum_deg);
    }

    if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
        elog(ERROR, "return type must be a row type");
    tupdesc = BlessTupleDesc(tupdesc);

    values[0] = Int32GetDatum(num_levels);
    values[1] = Float8GetDatum(hierarchy_index);
    values[2] = Float8GetDatum(variance);
    values[3] = Float8GetDatum(gini);

    tuple = heap_form_tuple(tupdesc, values, nulls);
    PG_RETURN_DATUM(HeapTupleGetDatum(tuple));
}
