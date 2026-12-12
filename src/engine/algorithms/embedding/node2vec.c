/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Node2Vec Random Walks
 * =====================
 * Biased random walks for graph embedding (Node2Vec algorithm).
 *
 * Node2Vec uses two parameters p and q to control the walk behavior:
 * - p (return parameter): controls likelihood of returning to previous node
 *   - Low p → local/BFS-like exploration
 *   - High p → avoid returning, explore further
 * - q (in-out parameter): controls search to differentiate inward vs outward
 *   - Low q → biased toward nodes far from source (DFS-like)
 *   - High q → biased toward nodes close to source (BFS-like)
 *
 * Provides:
 * - Node2Vec walks: generate biased random walks
 * - Node2Vec co-occurrence: count how often nodes co-occur in walks
 *
 * Use Cases:
 * - Graph ML feature generation
 * - Node classification
 * - Link prediction via embeddings
 * - Community detection via walk patterns
 *
 * References:
 * - Grover & Leskovec (2016): "node2vec: Scalable Feature Learning for Networks"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/hsearch.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include "lib/stringinfo.h"
#include <math.h>
#include <string.h>
#include <stdlib.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_node2vec_walks);
PG_FUNCTION_INFO_V1(pdb_node2vec_cooccurrence);

/* Simple pseudo-random number generator (xorshift32) */
static uint32_t n2v_rng_state = 12345;

static uint32_t n2v_rand(void)
{
    n2v_rng_state ^= n2v_rng_state << 13;
    n2v_rng_state ^= n2v_rng_state >> 17;
    n2v_rng_state ^= n2v_rng_state << 5;
    return n2v_rng_state;
}

static float8 n2v_rand_float(void)
{
    return (float8)(n2v_rand() & 0x7FFFFFFF) / 0x7FFFFFFF;
}

/*
 * The graph both walk functions read, the same from the store and through
 * SQL: nodes in ascending id order, an n-by-n adjacency, and each node's
 * neighbours as ascending indexes, a relationship repeated or reciprocated
 * listed once and a self-loop once in its node's own list (so no list holds
 * more than n entries, the row the adjacency has for it).  A walk's next
 * step is drawn over the list in that order, so the same order on both
 * paths gives the same walks.  gv is the view the caller took, NULL for
 * the SQL path.
 */
static void
n2v_load(GraphView *gv, const char *name, MemoryContext caller_ctx, int *n_out,
         int64 **node_ids_out, bool **adj_matrix_out, int **adj_list_out,
         int **adj_count_out)
{
    MemoryContext old = MemoryContextSwitchTo(caller_ctx);
    GraphPair  *pairs;
    int32       n = 0;
    int32       npairs = 0;
    int64      *node_ids;
    bool       *adj_matrix;
    int        *adj_list;
    int        *adj_count;
    int32       k;

    node_ids = graphview_sorted_nodes(gv, &n);
    pairs = graphview_undirected_pairs(gv, node_ids, n, true, &npairs);
    adj_matrix = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, name);
    adj_list = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, name);
    adj_count = palloc_extended((Size) Max(n, 1) * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    for (k = 0; k < npairs; k++)
    {
        int a = pairs[k].a;
        int b = pairs[k].b;

        adj_matrix[(Size) a * n + b] = true;
        adj_matrix[(Size) b * n + a] = true;
        adj_list[(Size) a * n + adj_count[a]++] = b;
        if (b != a)
            adj_list[(Size) b * n + adj_count[b]++] = a;
    }
    pfree(pairs);
    MemoryContextSwitchTo(old);

    *n_out = n;
    *node_ids_out = node_ids;
    *adj_matrix_out = adj_matrix;
    *adj_list_out = adj_list;
    *adj_count_out = adj_count;
}

/*
 * pdb_node2vec_walks
 *
 * Generate Node2Vec biased random walks from all nodes.
 *
 * Parameters:
 *   p: return parameter (default 1.0)
 *   q: in-out parameter (default 1.0)
 *   walk_length: length of each walk (default 10)
 *   num_walks: number of walks per node (default 5)
 *   seed: random seed (default 42)
 *
 * Returns (walk_id, step, node_id).
 */
Datum
pdb_node2vec_walks(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int32  walk_id;
        int32  step;
        int64  node_id;
    } WalkEntry;

    typedef struct {
        WalkEntry *entries;
        int count;
        int call_idx;
    } WalkState;

    WalkState *wstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        float8 p = PG_NARGS() > 0 ? PG_GETARG_FLOAT8(0) : 1.0;
        float8 q = PG_NARGS() > 1 ? PG_GETARG_FLOAT8(1) : 1.0;
        int walk_length = PG_NARGS() > 2 ? PG_GETARG_INT32(2) : 10;
        int num_walks = PG_NARGS() > 3 ? PG_GETARG_INT32(3) : 5;
        int seed = PG_NARGS() > 4 ? PG_GETARG_INT32(4) : 42;
        int j;

        funcctx = SRF_FIRSTCALL_INIT();

        if (walk_length < 2) walk_length = 2;
        if (walk_length > 100) walk_length = 100;
        if (num_walks < 1) num_walks = 1;
        if (num_walks > 50) num_walks = 50;
        if (p <= 0) p = 1.0;
        if (q <= 0) q = 1.0;

        n2v_rng_state = (uint32_t)seed;

        int n = 0;
        int64 *node_ids = NULL;
        bool *adj_matrix = NULL;
        int *adj_list = NULL;
        int *adj_count = NULL;

        {
            static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
            GraphView  *gv = graphview_default();

            /* for a caller row security restricts, the masked view of what
             * its policies admit; NULL reads through SQL */
            if (gv == NULL)
                gv = algo_view_under_row_security("node2vec_walks", reads, lengthof(reads));
            n2v_load(gv, "pdb_node2vec_walks", caller_ctx, &n, &node_ids, &adj_matrix, &adj_list,
                     &adj_count);
        }

        /* Generate walks */
        int total_entries = n * num_walks * walk_length;
        if (total_entries > 500000) total_entries = 500000;

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        wstate = palloc(sizeof(WalkState));
        wstate->entries = palloc(total_entries * sizeof(WalkEntry));
        wstate->call_idx = 0;

        int entry_idx = 0;
        int walk_id = 0;

        for (int w = 0; w < num_walks && entry_idx < total_entries; w++) {
            for (int start = 0; start < n && entry_idx < total_entries; start++) {
                CHECK_FOR_INTERRUPTS();

                walk_id++;

                /* Record starting node */
                wstate->entries[entry_idx].walk_id = walk_id;
                wstate->entries[entry_idx].step = 0;
                wstate->entries[entry_idx].node_id = node_ids[start];
                entry_idx++;

                int prev = -1;
                int curr = start;

                for (int step = 1; step < walk_length && entry_idx < total_entries; step++) {
                    CHECK_FOR_INTERRUPTS();
                    if (adj_count[curr] == 0) break;

                    /* Compute biased transition probabilities */
                    float8 *weights = palloc_extended(adj_count[curr] * sizeof(float8), MCXT_ALLOC_HUGE);
                    float8 total_weight = 0;

                    for (j = 0; j < adj_count[curr]; j++) {
                        int next = adj_list[curr * n + j];

                        if (prev < 0) {
                            /* First step: uniform */
                            weights[j] = 1.0;
                        } else if (next == prev) {
                            /* Return to previous: weight = 1/p */
                            weights[j] = 1.0 / p;
                        } else if (adj_matrix[prev * n + next]) {
                            /* Neighbor of both prev and curr: weight = 1 */
                            weights[j] = 1.0;
                        } else {
                            /* Not neighbor of prev: weight = 1/q */
                            weights[j] = 1.0 / q;
                        }
                        total_weight += weights[j];
                    }

                    /* Sample next node */
                    float8 r = n2v_rand_float() * total_weight;
                    float8 cumulative = 0;
                    int next_node = adj_list[curr * n + 0]; /* if rounding overshoots */

                    for (j = 0; j < adj_count[curr]; j++) {
                        cumulative += weights[j];
                        if (r <= cumulative) {
                            next_node = adj_list[curr * n + j];
                            break;
                        }
                    }

                    pfree(weights);

                    wstate->entries[entry_idx].walk_id = walk_id;
                    wstate->entries[entry_idx].step = step;
                    wstate->entries[entry_idx].node_id = node_ids[next_node];
                    entry_idx++;

                    prev = curr;
                    curr = next_node;
                }
            }
        }

        wstate->count = entry_idx;

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = wstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    wstate = (WalkState *) funcctx->user_fctx;

    if (wstate->call_idx < wstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = wstate->call_idx++;

        values[0] = Int32GetDatum(wstate->entries[idx].walk_id);
        values[1] = Int32GetDatum(wstate->entries[idx].step);
        values[2] = Int64GetDatum(wstate->entries[idx].node_id);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_node2vec_cooccurrence
 *
 * Count co-occurrence of node pairs within a sliding window
 * over Node2Vec random walks. Higher co-occurrence indicates
 * structural similarity.
 *
 * Parameters:
 *   p: return parameter (default 1.0)
 *   q: in-out parameter (default 1.0)
 *   window_size: context window size (default 5)
 *
 * Returns (node_a, node_b, cooccurrence_count, similarity).
 */
Datum
pdb_node2vec_cooccurrence(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_a;
        int64  node_b;
        int32  cooccurrence;
        float8 similarity;
    } CoocEntry;

    typedef struct {
        CoocEntry *entries;
        int count;
        int call_idx;
    } CoocState;

    CoocState *cstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        float8 p = PG_NARGS() > 0 ? PG_GETARG_FLOAT8(0) : 1.0;
        float8 q = PG_NARGS() > 1 ? PG_GETARG_FLOAT8(1) : 1.0;
        int window = PG_NARGS() > 2 ? PG_GETARG_INT32(2) : 5;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

        if (window < 1) window = 1;
        if (window > 10) window = 10;

        n2v_rng_state = 42;

        int n = 0;
        int64 *node_ids = NULL;
        bool *adj_matrix = NULL;
        int *adj_list = NULL;
        int *adj_count = NULL;

        {
            static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
            GraphView  *gv = graphview_default();

            /* for a caller row security restricts, the masked view of what
             * its policies admit; NULL reads through SQL */
            if (gv == NULL)
                gv = algo_view_under_row_security("node2vec_cooccurrence", reads, lengthof(reads));
            n2v_load(gv, "pdb_node2vec_cooccurrence", caller_ctx, &n, &node_ids, &adj_matrix, &adj_list,
                     &adj_count);
        }

        /* Co-occurrence matrix */
        int32 *cooc = pdb_dense_alloc(caller_ctx, n, sizeof(int32), true, "pdb_node2vec_cooccurrence");
        int walk_length = 10;
        int num_walks = 5;

        /* Generate walks and count co-occurrences */
        for (int w = 0; w < num_walks; w++) {
            for (int start = 0; start < n; start++) {
                CHECK_FOR_INTERRUPTS();

                int *walk = palloc_extended(walk_length * sizeof(int), MCXT_ALLOC_HUGE);
                walk[0] = start;
                int prev = -1;
                int curr = start;

                for (int step = 1; step < walk_length; step++) {
                    CHECK_FOR_INTERRUPTS();
                    if (adj_count[curr] == 0) {
                        walk_length = step;
                        break;
                    }

                    float8 *weights = palloc_extended(adj_count[curr] * sizeof(float8), MCXT_ALLOC_HUGE);
                    float8 total_weight = 0;

                    for (j = 0; j < adj_count[curr]; j++) {
                        int next = adj_list[curr * n + j];
                        if (prev < 0) {
                            weights[j] = 1.0;
                        } else if (next == prev) {
                            weights[j] = 1.0 / p;
                        } else if (adj_matrix[prev * n + next]) {
                            weights[j] = 1.0;
                        } else {
                            weights[j] = 1.0 / q;
                        }
                        total_weight += weights[j];
                    }

                    float8 r = n2v_rand_float() * total_weight;
                    float8 cumulative = 0;
                    int next_node = adj_list[curr * n + 0];

                    for (j = 0; j < adj_count[curr]; j++) {
                        cumulative += weights[j];
                        if (r <= cumulative) {
                            next_node = adj_list[curr * n + j];
                            break;
                        }
                    }

                    pfree(weights);
                    walk[step] = next_node;
                    prev = curr;
                    curr = next_node;
                }

                /* Count co-occurrences within window */
                for (i = 0; i < walk_length; i++) {
                    CHECK_FOR_INTERRUPTS();
                    for (j = i + 1; j < walk_length && j <= i + window; j++) {
                        int a = walk[i], b = walk[j];
                        if (a != b) {
                            int lo = (a < b) ? a : b;
                            int hi = (a < b) ? b : a;
                            cooc[lo * n + hi]++;
                        }
                    }
                }

                pfree(walk);
            }
        }

        /* Count non-zero pairs and find max for normalization */
        int result_count = 0;
        int32 max_cooc = 1;
        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = i + 1; j < n; j++) {
                if (cooc[i * n + j] > 0) {
                    result_count++;
                    if (cooc[i * n + j] > max_cooc)
                        max_cooc = cooc[i * n + j];
                }
            }
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        cstate = palloc(sizeof(CoocState));
        cstate->entries = palloc_extended(result_count * sizeof(CoocEntry), MCXT_ALLOC_HUGE);
        cstate->count = result_count;
        cstate->call_idx = 0;

        int idx = 0;
        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = i + 1; j < n; j++) {
                if (cooc[i * n + j] > 0) {
                    cstate->entries[idx].node_a = node_ids[i];
                    cstate->entries[idx].node_b = node_ids[j];
                    cstate->entries[idx].cooccurrence = cooc[i * n + j];
                    cstate->entries[idx].similarity = (float8)cooc[i * n + j] / max_cooc;
                    idx++;
                }
            }
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = cstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    cstate = (CoocState *) funcctx->user_fctx;

    if (cstate->call_idx < cstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = cstate->call_idx++;

        values[0] = Int64GetDatum(cstate->entries[idx].node_a);
        values[1] = Int64GetDatum(cstate->entries[idx].node_b);
        values[2] = Int32GetDatum(cstate->entries[idx].cooccurrence);
        values[3] = Float8GetDatum(cstate->entries[idx].similarity);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
