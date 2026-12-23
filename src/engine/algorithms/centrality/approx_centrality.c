/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Approximate Centrality — Scalable CSR Implementation
 * =====================================================
 * Fast approximate centrality measures for large graphs.
 * The graph is held in compressed sparse row (CSR) arrays built here from
 * SQL, so memory grows with O(V+E) rather than the O(V²) of an adjacency
 * matrix, and graphs with millions of nodes fit.
 *
 * Provides:
 * - Approximate betweenness: sample-based estimation (Brandes)
 * - Approximate closeness: BFS from random sample of nodes
 *
 * References:
 * - Brandes & Pich (2007): "Centrality Estimation in Large Networks"
 * - Eppstein & Wang (2004): "Fast Approximation of Centrality"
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

PG_FUNCTION_INFO_V1(pdb_approx_betweenness);
PG_FUNCTION_INFO_V1(pdb_approx_closeness);

/* Simple RNG for sampling */
static uint32_t ac_rng = 54321;
static uint32_t ac_rand(void)
{
    ac_rng ^= ac_rng << 13;
    ac_rng ^= ac_rng >> 17;
    ac_rng ^= ac_rng << 5;
    return ac_rng;
}

/*
 * The graph as CSR arrays, local to this file:
 *   offsets[n+1]: where each node's neighbors start in targets
 *   targets[]:    neighbor indices
 *   node_ids[n]:  original node IDs, ascending
 *
 * build_csr_graph() reads pdb_edges_undirected, which already lists every
 * edge in both directions, and then enters each row at both endpoints, so
 * targets holds four entries per edge.  Brandes' counts are unchanged by
 * the uniform repetition: path counts and predecessor entries scale alike.
 *
 * Node ids map to indices by binary search over the sorted node_ids, so
 * the lookup is independent of how large the ids are.
 */
typedef struct CSRGraph {
    int      n;           /* number of nodes */
    int     *offsets;     /* offsets[i] = start of node i's neighbors in targets */
    int     *targets;     /* flat array of neighbor indices */
    int64   *node_ids;    /* node_ids[i] = original node_id for index i, ascending */
} CSRGraph;

/* Index of node_id in the sorted node_ids, or -1. */
static int
csr_idx_of(const CSRGraph *g, int64 node_id)
{
    int lo = 0, hi = g->n - 1;

    while (lo <= hi) {
        int mid = lo + (hi - lo) / 2;

        if (g->node_ids[mid] == node_id)
            return mid;
        if (g->node_ids[mid] < node_id)
            lo = mid + 1;
        else
            hi = mid - 1;
    }
    return -1;
}

/*
 * Build CSR graph from database. O(V + E) memory.
 * Caller must pfree the returned struct and its arrays.
 */
static CSRGraph *
build_csr_graph(MemoryContext ctx)
{
    CSRGraph *g;
    int i, ret;
    int gid = get_current_graph_id();
    StringInfoData q;

    /* Load nodes */
    initStringInfo(&q);
    appendStringInfoString(&q,
        "SELECT n.node_id FROM pdb_nodes n ");
    pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
    appendStringInfoString(&q,
        "ORDER BY n.node_id");
    if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
        elog(ERROR, "approx_centrality: failed to load nodes");
    pfree(q.data);

    int n = SPI_processed;
    if (n == 0)
        elog(ERROR, "approx_centrality: no nodes in graph");

    g = MemoryContextAllocZero(ctx, sizeof(CSRGraph));
    g->n = n;
    g->node_ids = MemoryContextAllocExtended(ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

    for (i = 0; i < n; i++) {
        bool isnull;
        g->node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                       SPI_tuptable->tupdesc, 1, &isnull));
    }

    /* Load edges */
    initStringInfo(&q);
    appendStringInfoString(&q,
        "SELECT e.from_node, e.to_node FROM pdb_edges_undirected e ");
    pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
    ret = SPI_execute(q.data, true, 0);
    pfree(q.data);
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "approx_centrality: failed to load edges");

    int num_edges = SPI_processed;

    /* Pass 1: count each row at both of its endpoints */
    g->offsets = MemoryContextAllocExtended(ctx, (n + 1) * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    for (i = 0; i < num_edges; i++) {
        bool isnull;
        int64 fn;

        CHECK_FOR_INTERRUPTS();
        fn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                         SPI_tuptable->tupdesc, 1, &isnull));
        int64 tn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                SPI_tuptable->tupdesc, 2, &isnull));
        int fi = csr_idx_of(g, fn);
        int ti = csr_idx_of(g, tn);

        /* Counted on the same condition the fill pass places it on: a row
         * with one endpoint outside the graph is placed nowhere, and a slot
         * counted for it would stay unwritten. */
        if (fi >= 0 && ti >= 0)
        {
            g->offsets[fi]++;
            g->offsets[ti]++;
        }
    }

    /* Convert counts to cumulative offsets */
    {
        int cumul = 0;
        for (i = 0; i < n; i++) {
            int deg = g->offsets[i];
            g->offsets[i] = cumul;
            cumul += deg;
        }
        g->offsets[n] = cumul;
    }

    /* Pass 2: fill targets (using cursors to track fill position) */
    int total_slots = g->offsets[n];
    g->targets = MemoryContextAllocExtended(ctx, total_slots * sizeof(int), MCXT_ALLOC_HUGE);
    int *cursors = MemoryContextAllocExtended(ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    for (i = 0; i < num_edges; i++) {
        bool isnull;
        int64 fn;

        CHECK_FOR_INTERRUPTS();
        fn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                         SPI_tuptable->tupdesc, 1, &isnull));
        int64 tn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                SPI_tuptable->tupdesc, 2, &isnull));
        int fi = csr_idx_of(g, fn);
        int ti = csr_idx_of(g, tn);

        if (fi >= 0 && ti >= 0) {
            g->targets[g->offsets[fi] + cursors[fi]++] = ti;
            g->targets[g->offsets[ti] + cursors[ti]++] = fi;
        }
    }

    pfree(cursors);
    return g;
}

/*
 * pdb_approx_betweenness
 *
 * Approximate betweenness centrality by running Brandes' algorithm
 * from a random sample of source nodes instead of all nodes.
 * Uses CSR format for O(V+E) memory.
 *
 * Parameters:
 *   num_samples: number of source nodes to sample (default 10)
 *   seed: random seed (default 42)
 *
 * Returns (node_id, approx_betweenness, sample_size).
 */
Datum
pdb_approx_betweenness(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        float8 betweenness;
        int32  samples;
    } ABEntry;

    typedef struct {
        ABEntry *entries;
        int count;
        int call_idx;
    } ABState;

    ABState *abstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int num_samples = PG_NARGS() > 0 ? PG_GETARG_INT32(0) : 10;
        int seed = PG_NARGS() > 1 ? PG_GETARG_INT32(1) : 42;
        int i, j, n;
        CSRGraph *g;

        funcctx = SRF_FIRSTCALL_INIT();

        if (num_samples < 1) num_samples = 1;
        ac_rng = (uint32_t)seed;

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        g = build_csr_graph(caller_ctx);
        n = g->n;

        SPI_finish();

        /* Limit samples to graph size */
        if (num_samples > n) num_samples = n;

        /* Select random sample of source nodes */
        bool *sampled = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int actual_samples = 0;

        if (num_samples >= n) {
            for (i = 0; i < n; i++) sampled[i] = true;
            actual_samples = n;
        } else {
            while (actual_samples < num_samples) {
                int idx = ac_rand() % n;
                if (!sampled[idx]) {
                    sampled[idx] = true;
                    actual_samples++;
                }
            }
        }

        /* Brandes algorithm from sampled sources only */
        float8 *bc = palloc_extended(n * sizeof(float8), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int *dist = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        float8 *sigma = palloc_extended(n * sizeof(float8), MCXT_ALLOC_HUGE);
        float8 *delta = palloc_extended(n * sizeof(float8), MCXT_ALLOC_HUGE);
        int *stack = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);

        /*
         * Predecessor lists: use per-node dynamic arrays instead of N×N matrix.
         * Each node tracks its BFS predecessors in a small resizable array.
         * Max predecessors per node per BFS = degree, so total across all nodes = O(E).
         */
        int *pred_count = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);

        /* Pre-allocate pred arrays sized to each node's degree (upper bound) */
        int **pred = palloc_extended(n * sizeof(int *), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            int deg = g->offsets[i + 1] - g->offsets[i];
            if (deg > 0)
                pred[i] = palloc_extended(deg * sizeof(int), MCXT_ALLOC_HUGE);
            else
                pred[i] = NULL;
        }

        for (int s = 0; s < n; s++) {
            CHECK_FOR_INTERRUPTS();
            if (!sampled[s]) continue;

            /* BFS from source s */
            int stack_top = 0;
            for (i = 0; i < n; i++) {
                dist[i] = -1;
                sigma[i] = 0;
                delta[i] = 0;
                pred_count[i] = 0;
            }

            dist[s] = 0;
            sigma[s] = 1;
            int qh = 0, qt = 0;
            queue[qt++] = s;

            while (qh < qt) {
                int v = queue[qh++];
                CHECK_FOR_INTERRUPTS();
                stack[stack_top++] = v;

                /* Iterate neighbors from CSR */
                int start = g->offsets[v];
                int end = g->offsets[v + 1];
                for (j = start; j < end; j++) {
                    int w = g->targets[j];
                    if (dist[w] < 0) {
                        dist[w] = dist[v] + 1;
                        queue[qt++] = w;
                    }
                    if (dist[w] == dist[v] + 1) {
                        sigma[w] += sigma[v];
                        /* Add v as predecessor of w */
                        if (pred[w])
                            pred[w][pred_count[w]++] = v;
                    }
                }
            }

            /* Accumulation */
            while (stack_top > 0) {
                int w = stack[--stack_top];
                CHECK_FOR_INTERRUPTS();
                for (j = 0; j < pred_count[w]; j++) {
                    int v = pred[w][j];
                    delta[v] += (sigma[v] / sigma[w]) * (1.0 + delta[w]);
                }
                if (w != s)
                    bc[w] += delta[w];
            }
        }

        /* Free pred arrays */
        for (i = 0; i < n; i++) {
            if (pred[i]) pfree(pred[i]);
        }
        pfree(pred);

        /* Scale: multiply by n/actual_samples to estimate full betweenness */
        float8 scale = (actual_samples > 0) ? (float8)n / actual_samples : 1.0;
        for (i = 0; i < n; i++)
            bc[i] *= scale / 2.0; /* /2 for undirected */

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        abstate = palloc(sizeof(ABState));
        abstate->entries = palloc_extended(n * sizeof(ABEntry), MCXT_ALLOC_HUGE);
        abstate->count = n;
        abstate->call_idx = 0;

        for (i = 0; i < n; i++) {
            abstate->entries[i].node_id = g->node_ids[i];
            abstate->entries[i].betweenness = bc[i];
            abstate->entries[i].samples = actual_samples;
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = abstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    abstate = (ABState *) funcctx->user_fctx;

    if (abstate->call_idx < abstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = abstate->call_idx++;

        values[0] = Int64GetDatum(abstate->entries[idx].node_id);
        values[1] = Float8GetDatum(abstate->entries[idx].betweenness);
        values[2] = Int32GetDatum(abstate->entries[idx].samples);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_approx_closeness
 *
 * Approximate closeness centrality by BFS from a random sample.
 * Uses CSR format for O(V+E) memory.
 *
 * Parameters:
 *   num_samples: number of source nodes to sample (default 10)
 *   seed: random seed (default 42)
 *
 * Returns (node_id, approx_closeness, avg_distance, sample_size).
 */
Datum
pdb_approx_closeness(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        float8 closeness;
        float8 avg_dist;
        int32  samples;
    } ACEntry;

    typedef struct {
        ACEntry *entries;
        int count;
        int call_idx;
    } ACState;

    ACState *acstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int num_samples = PG_NARGS() > 0 ? PG_GETARG_INT32(0) : 10;
        int seed = PG_NARGS() > 1 ? PG_GETARG_INT32(1) : 42;
        int i, j, n;
        CSRGraph *g;

        funcctx = SRF_FIRSTCALL_INIT();

        if (num_samples < 1) num_samples = 1;
        ac_rng = (uint32_t)seed;

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        g = build_csr_graph(caller_ctx);
        n = g->n;

        SPI_finish();

        if (num_samples > n) num_samples = n;

        /* Select random sample */
        bool *sampled = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int actual_samples = 0;

        if (num_samples >= n) {
            for (i = 0; i < n; i++) sampled[i] = true;
            actual_samples = n;
        } else {
            while (actual_samples < num_samples) {
                int idx = ac_rand() % n;
                if (!sampled[idx]) {
                    sampled[idx] = true;
                    actual_samples++;
                }
            }
        }

        /* BFS from each sampled node, accumulate distances */
        float8 *total_dist = palloc_extended(n * sizeof(float8), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int *reachable_count = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int *dist = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);

        for (int s = 0; s < n; s++) {
            CHECK_FOR_INTERRUPTS();
            if (!sampled[s]) continue;

            for (i = 0; i < n; i++) dist[i] = -1;
            dist[s] = 0;
            int qh = 0, qt = 0;
            queue[qt++] = s;

            while (qh < qt) {
                int v = queue[qh++];
                /* Iterate neighbors from CSR */
                int start = g->offsets[v];
                int end = g->offsets[v + 1];
                CHECK_FOR_INTERRUPTS();
                for (j = start; j < end; j++) {
                    int u = g->targets[j];
                    if (dist[u] < 0) {
                        dist[u] = dist[v] + 1;
                        queue[qt++] = u;
                    }
                }
            }

            for (i = 0; i < n; i++) {
                if (i != s && dist[i] >= 0) {
                    total_dist[i] += dist[i];
                    reachable_count[i]++;
                }
            }
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        acstate = palloc(sizeof(ACState));
        acstate->entries = palloc_extended(n * sizeof(ACEntry), MCXT_ALLOC_HUGE);
        acstate->count = n;
        acstate->call_idx = 0;

        for (i = 0; i < n; i++) {
            float8 avg_d = (reachable_count[i] > 0) ?
                total_dist[i] / reachable_count[i] : 0;
            float8 closeness = (avg_d > 0) ? 1.0 / avg_d : 0;

            acstate->entries[i].node_id = g->node_ids[i];
            acstate->entries[i].closeness = closeness;
            acstate->entries[i].avg_dist = avg_d;
            acstate->entries[i].samples = actual_samples;
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = acstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    acstate = (ACState *) funcctx->user_fctx;

    if (acstate->call_idx < acstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = acstate->call_idx++;

        values[0] = Int64GetDatum(acstate->entries[idx].node_id);
        values[1] = Float8GetDatum(acstate->entries[idx].closeness);
        values[2] = Float8GetDatum(acstate->entries[idx].avg_dist);
        values[3] = Int32GetDatum(acstate->entries[idx].samples);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
