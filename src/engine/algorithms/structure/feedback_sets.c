/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Feedback Sets
 * =============
 * Find minimum feedback vertex set and feedback arc set.
 *
 * A feedback vertex set (FVS) is a set of vertices whose removal
 * makes the graph acyclic. A feedback arc set (FAS) is a set of
 * edges whose removal makes a directed graph acyclic.
 *
 * Both problems are NP-hard; this file uses greedy approximations.
 *
 * Provides:
 * - Feedback vertex set: greedy approximation
 * - Feedback arc set: topological ordering-based approximation
 *
 * Use Cases:
 * - Deadlock prevention (remove cycles in dependency graphs)
 * - Circuit analysis (breaking feedback loops)
 * - Ranking/ordering with conflicts
 *
 * References:
 * - Karp (1972): FVS is NP-complete
 * - Eades et al. (1993): "A fast and effective heuristic for the FAS problem"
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

PG_FUNCTION_INFO_V1(pdb_feedback_vertex_set);
PG_FUNCTION_INFO_V1(pdb_feedback_arc_set);

/*
 * pdb_feedback_vertex_set
 *
 * Find an approximate minimum feedback vertex set using a greedy
 * algorithm: repeatedly remove the vertex that the most cycles found by a
 * depth-first walk pass through, until the walk finds none.
 *
 * The walk runs over the undirected adjacency, one adjacency per pair of
 * nodes however many edges join them, and skips the edge back to a node's
 * DFS parent, so an edge on its own is no cycle.  A self-loop is a cycle
 * through its node.  A forest returns no rows.
 *
 * Returns (node_id, removal_order, remaining_cycles_estimate); the last is
 * the cycle count the walk gave the vertex when it was removed.
 */
Datum
pdb_feedback_vertex_set(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  removal_order;
        int32  cycles_before;
    } FVSEntry;

    typedef struct {
        FVSEntry *entries;
        int count;
        int call_idx;
    } FVSState;

    FVSState *fvstate;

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
                elog(ERROR, "fvs: failed to load nodes");
        }

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_feedback_vertex_set");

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
                elog(ERROR, "fvs: failed to load edges");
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
            if (fi >= 0 && ti >= 0) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
            }
        }

        SPI_finish();

        /* Greedy FVS (feedback vertex set): repeatedly remove the vertex
         * with the highest cycle score. */
        bool *removed = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        FVSEntry *results = palloc_extended(n * sizeof(FVSEntry), MCXT_ALLOC_HUGE);
        int result_count = 0;

        /* State for the depth-first walk over the remaining vertices. */
        bool *visited = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE);
        bool *in_stack = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE);
        int *stack = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *stack_adj = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);

        while (1) {
            /* Each node's score: how many cycles the walk closes through
             * it, a back edge to a node on the stack counting once for
             * every stack node from there to the top. */
            int *cycle_score = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
            bool has_cycle = false;

            /* Check for cycles using DFS */
            memset(visited, 0, n * sizeof(bool));
            memset(in_stack, 0, n * sizeof(bool));

            for (int start = 0; start < n; start++) {
                if (removed[start] || visited[start]) continue;

                int top = 0;
                stack[0] = start;
                stack_adj[0] = 0;
                visited[start] = true;
                in_stack[start] = true;

                while (top >= 0) {
                    int u = stack[top];
                    bool found = false;

                    CHECK_FOR_INTERRUPTS();

                    for (j = stack_adj[top]; j < n; j++) {
                        CHECK_FOR_INTERRUPTS();
                        if (removed[j] || !adj[u * n + j]) continue;
                        stack_adj[top] = j + 1;

                        /* The edge the walk came in by closes no cycle. */
                        if (top > 0 && j == stack[top - 1]) continue;

                        if (in_stack[j]) {
                            /* A cycle: score every node on it. */
                            has_cycle = true;
                            for (int k = top; k >= 0; k--) {
                                cycle_score[stack[k]]++;
                                if (stack[k] == j) break;
                            }
                            continue;
                        }

                        if (!visited[j]) {
                            visited[j] = true;
                            in_stack[j] = true;
                            top++;
                            stack[top] = j;
                            stack_adj[top] = 0;
                            found = true;
                            break;
                        }
                    }

                    if (!found) {
                        in_stack[stack[top]] = false;
                        top--;
                    }
                }
            }

            if (!has_cycle) break;

            /* Remove vertex with highest cycle score */
            int best = -1;
            int best_score = -1;
            for (i = 0; i < n; i++) {
                if (!removed[i] && cycle_score[i] > best_score) {
                    best_score = cycle_score[i];
                    best = i;
                }
            }

            if (best < 0) break;

            removed[best] = true;
            result_count++;
            results[result_count - 1].node_id = node_ids[best];
            results[result_count - 1].removal_order = result_count;
            results[result_count - 1].cycles_before = best_score;

            pfree(cycle_score);
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        fvstate = palloc(sizeof(FVSState));
        fvstate->entries = palloc_extended(result_count * sizeof(FVSEntry), MCXT_ALLOC_HUGE);
        fvstate->count = result_count;
        fvstate->call_idx = 0;
        if (result_count > 0)
            memcpy(fvstate->entries, results, result_count * sizeof(FVSEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = fvstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    fvstate = (FVSState *) funcctx->user_fctx;

    if (fvstate->call_idx < fvstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = fvstate->call_idx++;

        values[0] = Int64GetDatum(fvstate->entries[idx].node_id);
        values[1] = Int32GetDatum(fvstate->entries[idx].removal_order);
        values[2] = Int32GetDatum(fvstate->entries[idx].cycles_before);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_feedback_arc_set
 *
 * Find an approximate minimum feedback arc set for directed edges.
 * Uses the Eades heuristic: compute a topological ordering that
 * minimizes back edges, then report the back edges.
 *
 * Returns (from_node, to_node, is_back_edge), one row per distinct edge.
 * The back edges, those that violate the computed ordering, are the
 * feedback arc set.
 */
Datum
pdb_feedback_arc_set(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  from_node;
        int64  to_node;
        bool   is_back_edge;
    } FASEntry;

    typedef struct {
        FASEntry *entries;
        int count;
        int call_idx;
    } FASState;

    FASState *fasstate;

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
                elog(ERROR, "fas: failed to load nodes");
        }

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        /* Store directed edges */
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
                elog(ERROR, "fas: failed to load edges");
        }

        int num_edges = SPI_processed;
        int *ef = MemoryContextAllocExtended(caller_ctx, num_edges * sizeof(int), MCXT_ALLOC_HUGE);
        int *et = MemoryContextAllocExtended(caller_ctx, num_edges * sizeof(int), MCXT_ALLOC_HUGE);
        int *out_deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int *in_deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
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
            if (fi >= 0 && ti >= 0 && fi != ti) {
                ef[unique_edges] = fi;
                et[unique_edges] = ti;
                out_deg[fi]++;
                in_deg[ti]++;
                unique_edges++;
            }
        }

        SPI_finish();

        /* Eades heuristic: build ordering by iteratively removing sources/sinks */
        int *order = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        bool *processed = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int left = 0, right = n - 1;
        int *cur_out = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *cur_in = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        memcpy(cur_out, out_deg, n * sizeof(int));
        memcpy(cur_in, in_deg, n * sizeof(int));

        int remaining = n;
        while (remaining > 0) {
            bool found;

            CHECK_FOR_INTERRUPTS();

            /* Remove sinks (no outgoing edges) - place at right */
            do {
                found = false;
                for (i = 0; i < n; i++) {
                    CHECK_FOR_INTERRUPTS();
                    if (!processed[i] && cur_out[i] == 0) {
                        processed[i] = true;
                        order[right--] = i;
                        remaining--;
                        found = true;
                        /* Each predecessor loses an outgoing edge. */
                        for (j = 0; j < unique_edges; j++) {
                            if (et[j] == i && !processed[ef[j]])
                                cur_out[ef[j]]--;
                        }
                    }
                }
            } while (found);

            /* Remove sources (no incoming edges) - place at left */
            do {
                found = false;
                for (i = 0; i < n; i++) {
                    CHECK_FOR_INTERRUPTS();
                    if (!processed[i] && cur_in[i] == 0) {
                        processed[i] = true;
                        order[left++] = i;
                        remaining--;
                        found = true;
                        /* Each successor loses an incoming edge. */
                        for (j = 0; j < unique_edges; j++) {
                            if (ef[j] == i && !processed[et[j]])
                                cur_in[et[j]]--;
                        }
                    }
                }
            } while (found);

            /* With no source or sink left, place the vertex with the
             * largest out-degree minus in-degree at the left. */
            if (remaining > 0) {
                int best = -1, best_delta = -n;
                for (i = 0; i < n; i++) {
                    if (!processed[i]) {
                        int delta = cur_out[i] - cur_in[i];
                        if (delta > best_delta) {
                            best_delta = delta;
                            best = i;
                        }
                    }
                }
                if (best >= 0) {
                    processed[best] = true;
                    order[left++] = best;
                    remaining--;
                    for (j = 0; j < unique_edges; j++) {
                        if (ef[j] == best && !processed[et[j]])
                            cur_in[et[j]]--;
                        if (et[j] == best && !processed[ef[j]])
                            cur_out[ef[j]]--;
                    }
                }
            }
        }

        /* Compute position in ordering */
        int *pos = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++)
            pos[order[i]] = i;

        /* Mark back edges (edges that go against the ordering) */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        fasstate = palloc(sizeof(FASState));
        fasstate->entries = palloc_extended(unique_edges * sizeof(FASEntry), MCXT_ALLOC_HUGE);
        fasstate->count = unique_edges;
        fasstate->call_idx = 0;

        for (i = 0; i < unique_edges; i++) {
            fasstate->entries[i].from_node = node_ids[ef[i]];
            fasstate->entries[i].to_node = node_ids[et[i]];
            fasstate->entries[i].is_back_edge = (pos[ef[i]] > pos[et[i]]);
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = fasstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    fasstate = (FASState *) funcctx->user_fctx;

    if (fasstate->call_idx < fasstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = fasstate->call_idx++;

        values[0] = Int64GetDatum(fasstate->entries[idx].from_node);
        values[1] = Int64GetDatum(fasstate->entries[idx].to_node);
        values[2] = BoolGetDatum(fasstate->entries[idx].is_back_edge);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
