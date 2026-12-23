/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * DAG Analysis
 * ============
 * Analysis algorithms specific to Directed Acyclic Graphs (DAGs).
 *
 * Provides:
 * - Longest path in DAG: critical path from source using topological order
 * - DAG levels: assign hierarchical levels to nodes
 *
 * DAGs are fundamental in scheduling, dependency management, and
 * workflow analysis. These functions assume the graph is a DAG
 * (use pdb_is_dag() to verify first).
 *
 * Use Cases:
 * - Critical path analysis in project management
 * - Dependency chain analysis in build systems
 * - Hierarchical visualization of workflows
 * - Pipeline stage assignment
 *
 * References:
 * - Cormen et al. (2009): "Introduction to Algorithms" (DAG shortest/longest paths)
 * - Coffman & Graham (1972): "Optimal Scheduling for Two-Processor Systems"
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

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_longest_path_dag);
PG_FUNCTION_INFO_V1(pdb_dag_levels);

/* Whether the first count entries of an adjacency row hold node index v. */
static bool
dag_row_has(const int *row, int count, int v)
{
    int k;

    for (k = 0; k < count; k++)
        if (row[k] == v)
            return true;
    return false;
}

/*
 * pdb_longest_path_dag
 *
 * Find the longest path from a source node in a DAG.
 * Uses topological sort + dynamic programming.
 *
 * Parameters:
 *   source_node: starting node for longest path computation
 *
 * Returns (node_id, longest_distance, predecessor).
 * longest_distance = -1 means unreachable from source.
 */
Datum
pdb_longest_path_dag(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  longest_dist;
        int64  predecessor;
    } LPEntry;

    typedef struct {
        LPEntry *entries;
        int count;
        int call_idx;
    } LPState;

    LPState *lpstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int64 source = PG_GETARG_INT64(0);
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
            elog(ERROR, "longest_path_dag: failed to load nodes");
        pfree(q.data);

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        int source_idx = -1;

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
            if (node_ids[i] == source) source_idx = i;
        }

        /* Build directed adjacency (forward edges only) */
        int *out_list = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_longest_path_dag");
        int *out_count = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int *in_degree = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "longest_path_dag: failed to load edges");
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
            /* A row of out_list has room for each other node once, so a
             * second relationship between the same two nodes adds nothing. */
            if (fi >= 0 && ti >= 0 && fi != ti &&
                !dag_row_has(&out_list[fi * n], out_count[fi], ti))
            {
                out_list[fi * n + out_count[fi]++] = ti;
                in_degree[ti]++;
            }
        }

        SPI_finish();

        /* Topological sort using Kahn's algorithm */
        int *topo_order = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *in_deg_copy = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int qh = 0, qt = 0, topo_idx = 0;

        memcpy(in_deg_copy, in_degree, n * sizeof(int));
        for (i = 0; i < n; i++) {
            if (in_deg_copy[i] == 0)
                queue[qt++] = i;
        }

        while (qh < qt) {
            int u = queue[qh++];
            CHECK_FOR_INTERRUPTS();
            topo_order[topo_idx++] = u;
            for (j = 0; j < out_count[u]; j++) {
                int v = out_list[u * n + j];
                in_deg_copy[v]--;
                if (in_deg_copy[v] == 0)
                    queue[qt++] = v;
            }
        }

        /* topo_idx < n means the graph has a cycle.  The walk goes on over
         * the partial order: only nodes in that order extend a path, so a
         * node reached only through a cycle node's edges stays at -1. */

        /* DP for longest path from source */
        int32 *dist = palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE);
        int32 *pred = palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            dist[i] = -1;
            pred[i] = -1;
        }

        if (source_idx >= 0) {
            dist[source_idx] = 0;

            /* Process in topological order */
            for (i = 0; i < topo_idx; i++) {
                int u = topo_order[i];
                CHECK_FOR_INTERRUPTS();
                if (dist[u] < 0) continue;

                for (j = 0; j < out_count[u]; j++) {
                    int v = out_list[u * n + j];
                    if (dist[u] + 1 > dist[v]) {
                        dist[v] = dist[u] + 1;
                        pred[v] = u;
                    }
                }
            }
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        lpstate = palloc(sizeof(LPState));
        lpstate->entries = palloc_extended(n * sizeof(LPEntry), MCXT_ALLOC_HUGE);
        lpstate->count = n;
        lpstate->call_idx = 0;

        for (i = 0; i < n; i++) {
            lpstate->entries[i].node_id = node_ids[i];
            lpstate->entries[i].longest_dist = dist[i];
            lpstate->entries[i].predecessor = (pred[i] >= 0) ? node_ids[pred[i]] : -1;
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = lpstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    lpstate = (LPState *) funcctx->user_fctx;

    if (lpstate->call_idx < lpstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = lpstate->call_idx++;

        values[0] = Int64GetDatum(lpstate->entries[idx].node_id);
        values[1] = Int32GetDatum(lpstate->entries[idx].longest_dist);
        values[2] = Int64GetDatum(lpstate->entries[idx].predecessor);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_dag_levels
 *
 * Assign hierarchical levels to nodes in a DAG.
 * Level 0 = nodes with no incoming edges (sources).
 * Level k = max(levels of predecessors) + 1.
 *
 * This is useful for layered graph drawing and pipeline analysis.
 *
 * Returns (node_id, dag_level, num_predecessors, num_successors).
 */
Datum
pdb_dag_levels(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  dag_level;
        int32  num_predecessors;
        int32  num_successors;
    } DLEntry;

    typedef struct {
        DLEntry *entries;
        int count;
        int call_idx;
    } DLState;

    DLState *dlstate;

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
            elog(ERROR, "dag_levels: failed to load nodes");
        pfree(q.data);

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        /* Build directed adjacency */
        int *out_list = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_dag_levels");
        int *out_count = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int *in_list = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_dag_levels");
        int *in_count = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "dag_levels: failed to load edges");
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
            /* Each row has room for each other node once (see
             * pdb_longest_path_dag). */
            if (fi >= 0 && ti >= 0 && fi != ti &&
                !dag_row_has(&out_list[fi * n], out_count[fi], ti))
            {
                out_list[fi * n + out_count[fi]++] = ti;
                in_list[ti * n + in_count[ti]++] = fi;
            }
        }

        SPI_finish();

        /* Compute levels using topological sort (Kahn's) */
        int32 *levels = palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE);
        int *in_deg = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int qh = 0, qt = 0;

        for (i = 0; i < n; i++) {
            in_deg[i] = in_count[i];
            levels[i] = 0;
        }

        /* Sources start at level 0 */
        for (i = 0; i < n; i++) {
            if (in_deg[i] == 0)
                queue[qt++] = i;
        }

        while (qh < qt) {
            int u = queue[qh++];
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < out_count[u]; j++) {
                int v = out_list[u * n + j];
                /* Level of v = max(level of predecessors) + 1 */
                if (levels[u] + 1 > levels[v])
                    levels[v] = levels[u] + 1;
                in_deg[v]--;
                if (in_deg[v] == 0)
                    queue[qt++] = v;
            }
        }

        /* Each node's count of reachable successors, by a BFS from it.  The
         * rows below report direct counts, so this result is not used. */
        int32 *num_succ = palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        for (i = 0; i < n; i++) {
            bool *visited = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
            CHECK_FOR_INTERRUPTS();
            int q2h = 0, q2t = 0;
            int *q2 = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);

            visited[i] = true;
            q2[q2t++] = i;
            while (q2h < q2t) {
                int u = q2[q2h++];
                CHECK_FOR_INTERRUPTS();
                for (j = 0; j < out_count[u]; j++) {
                    int v = out_list[u * n + j];
                    if (!visited[v]) {
                        visited[v] = true;
                        q2[q2t++] = v;
                        num_succ[i]++;
                    }
                }
            }

            pfree(visited);
            pfree(q2);
        }

        /* The rows report each node's direct predecessor and successor
         * counts. */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        dlstate = palloc(sizeof(DLState));
        dlstate->entries = palloc_extended(n * sizeof(DLEntry), MCXT_ALLOC_HUGE);
        dlstate->count = n;
        dlstate->call_idx = 0;

        for (i = 0; i < n; i++) {
            dlstate->entries[i].node_id = node_ids[i];
            dlstate->entries[i].dag_level = levels[i];
            dlstate->entries[i].num_predecessors = in_count[i];
            dlstate->entries[i].num_successors = out_count[i];
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = dlstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    dlstate = (DLState *) funcctx->user_fctx;

    if (dlstate->call_idx < dlstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = dlstate->call_idx++;

        values[0] = Int64GetDatum(dlstate->entries[idx].node_id);
        values[1] = Int32GetDatum(dlstate->entries[idx].dag_level);
        values[2] = Int32GetDatum(dlstate->entries[idx].num_predecessors);
        values[3] = Int32GetDatum(dlstate->entries[idx].num_successors);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
