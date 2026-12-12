/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Network Flow Analysis
 * =====================
 * Analyze flow properties and bottlenecks in networks.
 *
 * Provides:
 * - Edge betweenness flow: flow centrality of each edge
 * - Bottleneck identification: find critical edges limiting network capacity
 *
 * These metrics help identify critical connections and capacity constraints.
 *
 * Use Cases:
 * - Traffic flow optimization
 * - Supply chain bottleneck detection
 * - Network capacity planning
 *
 * References:
 * - Freeman (1977): "A Set of Measures of Centrality Based on Betweenness"
 * - Girvan & Newman (2002): "Community structure in social and biological networks"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "lib/stringinfo.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <math.h>
#include <string.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_edge_betweenness);
PG_FUNCTION_INFO_V1(pdb_bottleneck_edges);

/*
 * pdb_edge_betweenness
 *
 * Compute edge betweenness centrality: for each edge, the sum over all
 * pairs of nodes of the fraction of the pair's shortest paths that pass
 * through the edge.  The sum is not divided by the number of pairs.
 *
 * Uses Brandes's algorithm, accumulating each dependency onto the edge.
 *
 * Returns (from_node, to_node, betweenness).
 */
Datum
pdb_edge_betweenness(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  from_node;
        int64  to_node;
        float8 betweenness;
    } EBEntry;

    typedef struct {
        EBEntry *entries;
        int count;
        int call_idx;
    } EBState;

    EBState *ebstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j, s;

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
                elog(ERROR, "edge_betweenness: failed to load nodes");
            pfree(q.data);
        }

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_edge_betweenness");

        {
            int gid = get_current_graph_id();
            StringInfoData q; initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "edge_betweenness: failed to load edges");
            pfree(q.data);
        }

        int num_edges = SPI_processed;

        /* Build edge list and adjacency */
        /* Read after SPI_finish: in the caller's context, as adj is. */
        int *edge_from = MemoryContextAllocExtended(caller_ctx, num_edges * sizeof(int), MCXT_ALLOC_HUGE);
        int *edge_to = MemoryContextAllocExtended(caller_ctx, num_edges * sizeof(int), MCXT_ALLOC_HUGE);
        int edge_count = 0;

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
            /* Undirected: an edge stored high-to-low is the same edge */
            if (fi > ti) { int t_ = fi; fi = ti; ti = t_; }
            if (fi >= 0 && fi != ti && !adj[fi * n + ti]) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
                edge_from[edge_count] = fi;
                edge_to[edge_count] = ti;
                edge_count++;
            }
        }

        SPI_finish();

        /* Edge betweenness via Brandes-adapted algorithm */
        float8 *eb = palloc_extended(edge_count * sizeof(float8), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int *dist = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        float8 *sigma = palloc_extended(n * sizeof(float8), MCXT_ALLOC_HUGE);
        float8 *delta = palloc_extended(n * sizeof(float8), MCXT_ALLOC_HUGE);
        int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *stack = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int **pred = palloc_extended(n * sizeof(int *), MCXT_ALLOC_HUGE);
        int *pred_count = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++)
            pred[i] = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);

        for (s = 0; s < n; s++) {
            int qh, qt, stack_top;

            /* BFS from source s */
            for (i = 0; i < n; i++) {
                dist[i] = -1;
                sigma[i] = 0;
                delta[i] = 0;
                pred_count[i] = 0;
            }
            dist[s] = 0;
            sigma[s] = 1;
            qh = 0;
            qt = 0;
            stack_top = 0;
            queue[qt++] = s;

            while (qh < qt) {
                int v = queue[qh++];
                CHECK_FOR_INTERRUPTS();
                stack[stack_top++] = v;

                for (j = 0; j < n; j++) {
                    if (!adj[v * n + j]) continue;

                    if (dist[j] < 0) {
                        dist[j] = dist[v] + 1;
                        queue[qt++] = j;
                    }

                    if (dist[j] == dist[v] + 1) {
                        sigma[j] += sigma[v];
                        pred[j][pred_count[j]++] = v;
                    }
                }
            }

            /* Back-propagation */
            while (stack_top > 0) {
                int w = stack[--stack_top];
                for (i = 0; i < pred_count[w]; i++) {
                    int v = pred[w][i];
                    float8 c = (sigma[v] / sigma[w]) * (1.0 + delta[w]);
                    CHECK_FOR_INTERRUPTS();
                    delta[v] += c;

                    /* Accumulate to edge */
                    for (j = 0; j < edge_count; j++) {
                        if ((edge_from[j] == v && edge_to[j] == w) ||
                            (edge_from[j] == w && edge_to[j] == v)) {
                            eb[j] += c;
                            break;
                        }
                    }
                }
            }

            CHECK_FOR_INTERRUPTS();
        }

        /* The graph is undirected, so each pair was counted once from each
         * end; halve the totals. */
        for (i = 0; i < edge_count; i++)
            eb[i] /= 2.0;

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        ebstate = palloc(sizeof(EBState));
        ebstate->entries = palloc_extended(edge_count * sizeof(EBEntry), MCXT_ALLOC_HUGE);
        ebstate->count = edge_count;
        ebstate->call_idx = 0;

        for (i = 0; i < edge_count; i++) {
            ebstate->entries[i].from_node = node_ids[edge_from[i]];
            ebstate->entries[i].to_node = node_ids[edge_to[i]];
            ebstate->entries[i].betweenness = eb[i];
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = ebstate;

        MemoryContextSwitchTo(oldcontext);

        for (i = 0; i < n; i++) pfree(pred[i]);
    }

    funcctx = SRF_PERCALL_SETUP();
    ebstate = (EBState *) funcctx->user_fctx;

    if (ebstate->call_idx < ebstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = ebstate->call_idx++;

        values[0] = Int64GetDatum(ebstate->entries[idx].from_node);
        values[1] = Int64GetDatum(ebstate->entries[idx].to_node);
        values[2] = Float8GetDatum(ebstate->entries[idx].betweenness);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_bottleneck_edges
 *
 * Identify bottleneck edges: edges whose removal most increases
 * the average shortest path length or disconnects the graph.
 *
 * Parameters:
 *   top_k: number of top bottleneck edges to return (default 5)
 *
 * Returns (from_node, to_node, impact_score, disconnects).
 */
Datum
pdb_bottleneck_edges(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  from_node;
        int64  to_node;
        float8 impact;
        bool   disconnects;
    } BNEntry;

    typedef struct {
        BNEntry *entries;
        int count;
        int call_idx;
    } BNState;

    BNState *bnstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int top_k = PG_NARGS() > 0 ? PG_GETARG_INT32(0) : 5;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

        if (top_k < 1) top_k = 1;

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
                elog(ERROR, "bottleneck: failed to load nodes");
            pfree(q.data);
        }

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_bottleneck_edges");

        {
            int gid = get_current_graph_id();
            StringInfoData q; initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "bottleneck: failed to load edges");
            pfree(q.data);
        }

        int num_edges = SPI_processed;
        /* Read after SPI_finish: in the caller's context, as adj is. */
        int *ef = MemoryContextAllocExtended(caller_ctx, num_edges * sizeof(int), MCXT_ALLOC_HUGE);
        int *et = MemoryContextAllocExtended(caller_ctx, num_edges * sizeof(int), MCXT_ALLOC_HUGE);
        int edge_count = 0;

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
            /* Undirected: an edge stored high-to-low is the same edge */
            if (fi > ti) { int t_ = fi; fi = ti; ti = t_; }
            if (fi >= 0 && fi != ti && !adj[fi * n + ti]) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
                ef[edge_count] = fi;
                et[edge_count] = ti;
                edge_count++;
            }
        }

        SPI_finish();

        /* Compute baseline avg shortest path */
        int *dist = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);

        float8 baseline_sum = 0;
        int baseline_pairs = 0;
        int64 baseline_unreached = 0;
        for (i = 0; i < n; i++) {
            int qh, qt;

            for (j = 0; j < n; j++) dist[j] = -1;
            dist[i] = 0;
            qh = 0; qt = 0;
            queue[qt++] = i;
            while (qh < qt) {
                int v = queue[qh++];
                int k;
                CHECK_FOR_INTERRUPTS();
                for (k = 0; k < n; k++) {
                    if (dist[k] < 0 && adj[v * n + k]) {
                        dist[k] = dist[v] + 1;
                        queue[qt++] = k;
                    }
                }
            }
            for (j = i + 1; j < n; j++) {
                if (dist[j] > 0) {
                    baseline_sum += dist[j];
                    baseline_pairs++;
                } else if (dist[j] < 0) {
                    baseline_unreached++;
                }
            }
        }
        float8 baseline_avg = (baseline_pairs > 0) ? baseline_sum / baseline_pairs : 0;

        /* Test each edge removal */
        float8 *impacts = palloc_extended(edge_count * sizeof(float8), MCXT_ALLOC_HUGE);
        bool *disc = palloc_extended(edge_count * sizeof(bool), MCXT_ALLOC_HUGE);

        for (int e = 0; e < edge_count; e++) {
            float8 removed_sum;
            int removed_pairs;
            int64 removed_unreached = 0;

            /* Temporarily remove edge */
            adj[ef[e] * n + et[e]] = false;
            adj[et[e] * n + ef[e]] = false;

            removed_sum = 0;
            removed_pairs = 0;
            disc[e] = false;

            for (i = 0; i < n; i++) {
                int qh, qt;

                for (j = 0; j < n; j++) dist[j] = -1;
                dist[i] = 0;
                qh = 0; qt = 0;
                queue[qt++] = i;
                while (qh < qt) {
                    int v = queue[qh++];
                    int k;
                    CHECK_FOR_INTERRUPTS();
                    for (k = 0; k < n; k++) {
                        if (dist[k] < 0 && adj[v * n + k]) {
                            dist[k] = dist[v] + 1;
                            queue[qt++] = k;
                        }
                    }
                }
                for (j = i + 1; j < n; j++) {
                    if (dist[j] > 0) {
                        removed_sum += dist[j];
                        removed_pairs++;
                    } else if (dist[j] < 0) {
                        removed_unreached++;
                    }
                }
            }

            /* Disconnects: a pair connected before the removal is not after
             * it (pairs in different components from the start do not count) */
            disc[e] = removed_unreached > baseline_unreached;

            float8 removed_avg = (removed_pairs > 0) ? removed_sum / removed_pairs : 0;
            impacts[e] = removed_avg - baseline_avg;
            if (disc[e]) impacts[e] += 100.0;  /* Disconnecting adds a fixed 100 */

            /* Restore edge */
            adj[ef[e] * n + et[e]] = true;
            adj[et[e] * n + ef[e]] = true;

            CHECK_FOR_INTERRUPTS();
        }

        /* Sort by impact descending and take top-k; equal impacts in
         * endpoint order (nodes are indexed by id), not load order */
        int *sorted = palloc_extended(edge_count * sizeof(int), MCXT_ALLOC_HUGE);
        for (i = 0; i < edge_count; i++) sorted[i] = i;
        for (i = 0; i < edge_count - 1; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = i + 1; j < edge_count; j++) {
                int a = sorted[i], b = sorted[j];

                if (impacts[b] > impacts[a] ||
                    (impacts[b] == impacts[a] &&
                     (ef[b] < ef[a] || (ef[b] == ef[a] && et[b] < et[a])))) {
                    int tmp = sorted[i];
                    sorted[i] = sorted[j];
                    sorted[j] = tmp;
                }
            }
        }

        int result_count = (top_k < edge_count) ? top_k : edge_count;

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        bnstate = palloc(sizeof(BNState));
        bnstate->entries = palloc_extended(result_count * sizeof(BNEntry), MCXT_ALLOC_HUGE);
        bnstate->count = result_count;
        bnstate->call_idx = 0;

        for (i = 0; i < result_count; i++) {
            int idx = sorted[i];
            bnstate->entries[i].from_node = node_ids[ef[idx]];
            bnstate->entries[i].to_node = node_ids[et[idx]];
            bnstate->entries[i].impact = impacts[idx];
            bnstate->entries[i].disconnects = disc[idx];
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = bnstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    bnstate = (BNState *) funcctx->user_fctx;

    if (bnstate->call_idx < bnstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = bnstate->call_idx++;

        values[0] = Int64GetDatum(bnstate->entries[idx].from_node);
        values[1] = Int64GetDatum(bnstate->entries[idx].to_node);
        values[2] = Float8GetDatum(bnstate->entries[idx].impact);
        values[3] = BoolGetDatum(bnstate->entries[idx].disconnects);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
