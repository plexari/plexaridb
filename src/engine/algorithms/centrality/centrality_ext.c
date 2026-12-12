/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Extended Centrality Measures
 * ============================
 * Additional centrality measures beyond the basics.
 *
 * Provides:
 * - Decay centrality: exponentially decaying influence by distance
 * - Load centrality: fraction of shortest paths through each node
 *
 * Use Cases:
 * - Influence modeling with distance decay
 * - Traffic load estimation in networks
 * - Information diffusion analysis
 *
 * References:
 * - Jackson (2008): "Social and Economic Networks" (decay centrality)
 * - Newman (2005): "A measure of betweenness centrality based on random walks"
 * - Brandes (2008): "On variants of shortest-path betweenness centrality"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <string.h>
#include <math.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_decay_centrality);
PG_FUNCTION_INFO_V1(pdb_load_centrality);

/*
 * pdb_decay_centrality
 *
 * Compute decay centrality for each node.
 * decay_centrality(v) = sum over all u: delta^d(u,v)
 * where delta is the decay parameter (0 < delta < 1)
 * and d(u,v) is the shortest path distance.
 *
 * Higher delta = more influence from distant nodes.
 *
 * Returns (node_id, decay_centrality, reachable_nodes).
 */
Datum
pdb_decay_centrality(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        float8 centrality;
        int32  reachable;
    } DCEntry;

    typedef struct {
        DCEntry *entries;
        int count;
        int call_idx;
    } DCState;

    DCState *dcstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        float8 delta = PG_GETARG_FLOAT8(0);
        int gid = get_current_graph_id();
        StringInfoData q;

        if (delta <= 0.0) delta = 0.5;
        if (delta >= 1.0) delta = 0.99;

        funcctx = SRF_FIRSTCALL_INIT();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&q,
            "ORDER BY n.node_id");
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "decay_cent: failed to load nodes");
        pfree(q.data);

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_decay_centrality");

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges_undirected e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "decay_cent: failed to load edges");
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
            if (fi >= 0 && ti >= 0) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
            }
        }

        SPI_finish();

        /* BFS from each node to compute distances, then sum delta^d */
        int *dist = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        DCEntry *results = palloc_extended(n * sizeof(DCEntry), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) dist[j] = -1;
            dist[i] = 0;
            int qh = 0, qt = 0;
            queue[qt++] = i;
            while (qh < qt) {
                int v = queue[qh++];
                CHECK_FOR_INTERRUPTS();
                for (j = 0; j < n; j++) {
                    if (adj[v * n + j] && dist[j] < 0) {
                        dist[j] = dist[v] + 1;
                        queue[qt++] = j;
                    }
                }
            }

            double centrality = 0;
            int reachable = 0;
            for (j = 0; j < n; j++) {
                if (j != i && dist[j] > 0) {
                    centrality += pow(delta, (double)dist[j]);
                    reachable++;
                }
            }

            results[i].node_id = node_ids[i];
            results[i].centrality = centrality;
            results[i].reachable = reachable;
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        dcstate = palloc(sizeof(DCState));
        dcstate->entries = palloc_extended(n * sizeof(DCEntry), MCXT_ALLOC_HUGE);
        dcstate->count = n;
        dcstate->call_idx = 0;
        memcpy(dcstate->entries, results, n * sizeof(DCEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = dcstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    dcstate = (DCState *) funcctx->user_fctx;

    if (dcstate->call_idx < dcstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = dcstate->call_idx++;

        values[0] = Int64GetDatum(dcstate->entries[idx].node_id);
        values[1] = Float8GetDatum(dcstate->entries[idx].centrality);
        values[2] = Int32GetDatum(dcstate->entries[idx].reachable);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_load_centrality
 *
 * Compute load centrality (Goh et al. 2001): from every source, each node
 * sends one unit of load back along its shortest paths, the load a node
 * holds being split evenly among its shortest-path predecessors.  A node's
 * load is what passes through it, summed over sources and divided by
 * (n - 1)(n - 2), as NetworkX load_centrality() computes it.  It differs
 * from betweenness, which splits in proportion to path counts.
 *
 * Returns (node_id, load_centrality, num_paths_through).
 */
Datum
pdb_load_centrality(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        float8 centrality;
        int64  paths_through;
    } LCEntry;

    typedef struct {
        LCEntry *entries;
        int count;
        int call_idx;
    } LCState;

    LCState *lcstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        int gid = get_current_graph_id();
        StringInfoData q;

        funcctx = SRF_FIRSTCALL_INIT();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&q,
            "ORDER BY n.node_id");
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "load_cent: failed to load nodes");
        pfree(q.data);

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_load_centrality");

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges_undirected e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "load_cent: failed to load edges");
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
            if (fi >= 0 && ti >= 0) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
            }
        }

        SPI_finish();

        /* Brandes algorithm for load centrality */
        double *load = palloc_extended(n * sizeof(double), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int64 *total_paths = palloc_extended(n * sizeof(int64), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        int *dist = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int64 *sigma = palloc_extended(n * sizeof(int64), MCXT_ALLOC_HUGE);
        double *delta = palloc_extended(n * sizeof(double), MCXT_ALLOC_HUGE);
        int *stack = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int **pred = palloc_extended(n * sizeof(int *), MCXT_ALLOC_HUGE);
        int *pred_count = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++)
            pred[i] = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);

        for (int s = 0; s < n; s++) {
            CHECK_FOR_INTERRUPTS();
            /* BFS from s */
            for (i = 0; i < n; i++) {
                dist[i] = -1;
                sigma[i] = 0;
                delta[i] = 0;
                pred_count[i] = 0;
            }
            dist[s] = 0;
            sigma[s] = 1;

            int stack_top = 0;
            int qh = 0, qt = 0;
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

            /* Back-propagation: every node sends one unit of load towards s
             * plus what it received, split evenly among its predecessors
             * (Goh et al.; NetworkX load_centrality).  Betweenness would
             * split it in proportion to the predecessors' path counts. */
            while (stack_top > 0) {
                int w = stack[--stack_top];
                CHECK_FOR_INTERRUPTS();
                for (i = 0; i < pred_count[w]; i++) {
                    int v = pred[w][i];
                    double c = (1.0 + delta[w]) / pred_count[w];
                    delta[v] += c;
                }
                if (w != s) {
                    load[w] += delta[w];
                    total_paths[w] += (int64)delta[w];
                }
            }
        }

        /* Normalize: divide by total number of pairs */
        double norm = (n > 2) ? 1.0 / ((double)(n - 1) * (n - 2)) : 1.0;

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        lcstate = palloc(sizeof(LCState));
        lcstate->entries = palloc_extended(n * sizeof(LCEntry), MCXT_ALLOC_HUGE);
        lcstate->count = n;
        lcstate->call_idx = 0;

        for (i = 0; i < n; i++) {
            lcstate->entries[i].node_id = node_ids[i];
            lcstate->entries[i].centrality = load[i] * norm;
            lcstate->entries[i].paths_through = total_paths[i];
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = lcstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    lcstate = (LCState *) funcctx->user_fctx;

    if (lcstate->call_idx < lcstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = lcstate->call_idx++;

        values[0] = Int64GetDatum(lcstate->entries[idx].node_id);
        values[1] = Float8GetDatum(lcstate->entries[idx].centrality);
        values[2] = Int64GetDatum(lcstate->entries[idx].paths_through);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
