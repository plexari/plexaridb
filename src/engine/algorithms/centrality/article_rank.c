/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Article Rank
 * ============
 * A variant of PageRank that reduces the influence of low-degree nodes.
 *
 * Article Rank modifies PageRank by dividing the average rank contribution
 * by the average degree, making it more suitable for citation networks
 * and article recommendation systems.
 *
 * AR(v) = (1-d)/N + d * sum(AR(u) / (out(u) + avg_out)) for u in N_in(v)
 *
 * The key difference from PageRank: instead of dividing by out(u), the
 * number of relationships out of u, it divides by (out(u) + avg_out), which
 * dampens the rank contribution of nodes with few relationships out.  Score
 * follows a relationship from its source to its target by default; the
 * direction argument reverses that or follows both ways.
 *
 * Use Cases:
 * - Citation network analysis
 * - Article/paper recommendation
 * - Content importance ranking (better than PageRank for sparse graphs)
 *
 * References:
 * - Li et al. (2009): adapted from Neo4j GDS Article Rank specification
 * - Page et al. (1999): original PageRank (base algorithm)
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/hsearch.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <math.h>
#include <string.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */

PG_FUNCTION_INFO_V1(pdb_article_rank);
PG_FUNCTION_INFO_V1(pdb_article_rank_stream);

/* The scores and ids an order of node indexes is sorted by. */
typedef struct ArSortKeys
{
    const float8 *ranks;
    const int64  *ids;
} ArSortKeys;

/* Rank-position order: higher score first, ties by ascending node id. */
static int
ar_cmp_position(const void *x, const void *y, void *arg)
{
    const ArSortKeys *k = (const ArSortKeys *) arg;
    int i = *(const int *) x;
    int j = *(const int *) y;

    if (k->ranks[i] != k->ranks[j])
        return k->ranks[i] < k->ranks[j] ? 1 : -1;
    return (k->ids[i] > k->ids[j]) - (k->ids[i] < k->ids[j]);
}

/*
 * Article Rank over the graph read alike from the store and through SQL:
 * nodes in ascending id order and the relationships followed in `direction`
 * (graphview_oriented_pairs), in ascending order, so the sums run in the
 * same order on both paths.  A node's score comes from the nodes with a
 * relationship to it, each divided by its own number of relationships out
 * plus the average of that number:
 *
 *     AR(v) = (1 - d) / N + d * sum over u -> v of AR(u) / (out(u) + avg_out)
 *
 * A self-loop is one relationship out of and into its node.  gv is the view
 * to read, NULL for the SQL path.  Sets *out_node_ids and *out_n, and returns
 * the scores; all three are allocated in the current memory context.
 */
static float8 *
ar_compute(GraphView *gv, GraphDirection direction, float8 damping, int max_iter,
           float8 tol, int64 **out_node_ids, int *out_n)
{
    int64      *node_ids;
    int32       n = 0;
    GraphPair  *pairs;
    int32       npairs = 0;
    int        *row_off;            /* in-lists: row v holds the u with u -> v */
    int        *srcs;
    int        *outdeg;
    int        *cursor;
    float8     *ranks;
    float8     *new_ranks;
    float8      avg_out;
    int32       k;
    int         i;
    int         iter;

    node_ids = graphview_sorted_nodes(gv, &n);
    *out_node_ids = node_ids;
    *out_n = n;
    if (n == 0)
        return NULL;

    pairs = graphview_oriented_pairs(gv, node_ids, n, direction, &npairs);
    row_off = palloc_extended((Size) (n + 1) * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    outdeg = palloc_extended((Size) n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    for (k = 0; k < npairs; k++)
    {
        row_off[pairs[k].b + 1]++;
        outdeg[pairs[k].a]++;
    }
    for (i = 0; i < n; i++)
        row_off[i + 1] += row_off[i];
    srcs = palloc_extended((Size) Max(npairs, 1) * sizeof(int), MCXT_ALLOC_HUGE);
    cursor = palloc_extended((Size) n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    /* the pairs ascend by source, so each in-list ascends too */
    for (k = 0; k < npairs; k++)
    {
        int v = pairs[k].b;

        srcs[row_off[v] + cursor[v]++] = pairs[k].a;
    }
    pfree(cursor);
    pfree(pairs);

    avg_out = (float8) npairs / n;
    ranks = palloc_extended((Size) n * sizeof(float8), MCXT_ALLOC_HUGE);
    new_ranks = palloc_extended((Size) n * sizeof(float8), MCXT_ALLOC_HUGE);
    for (i = 0; i < n; i++)
        ranks[i] = 1.0 / n;

    for (iter = 0; iter < max_iter; iter++)
    {
        float8  diff = 0;

        CHECK_FOR_INTERRUPTS();
        for (i = 0; i < n; i++)
        {
            float8  sum = 0;
            int     j;

            CHECK_FOR_INTERRUPTS();
            for (j = row_off[i]; j < row_off[i + 1]; j++)
            {
                int u = srcs[j];

                sum += ranks[u] / (outdeg[u] + avg_out);
            }
            new_ranks[i] = (1.0 - damping) / n + damping * sum;
        }
        for (i = 0; i < n; i++)
        {
            float8 d = fabs(new_ranks[i] - ranks[i]);

            if (d > diff)
                diff = d;
            ranks[i] = new_ranks[i];
        }
        if (diff < tol)
            break;
    }
    pfree(new_ranks);
    pfree(row_off);
    pfree(srcs);
    pfree(outdeg);
    return ranks;
}

/* The view an Article Rank function reads: the store's, the masked view for
 * a caller row security restricts, or NULL to read through SQL. */
static GraphView *
ar_view(const char *name)
{
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    GraphView *gv = graphview_default();

    if (gv != NULL)
        return gv;
    if (strcmp(name, "article_rank_stream") == 0)
        return algo_view_under_row_security("article_rank_stream", reads, lengthof(reads));
    return algo_view_under_row_security("article_rank", reads, lengthof(reads));
}

/*
 * pdb_article_rank
 *
 * Compute Article Rank for all nodes.
 *
 * Parameters:
 *   damping_factor: damping factor (default 0.85)
 *   max_iterations: maximum iterations (default 20)
 *   tolerance: convergence tolerance (default 1e-7)
 *   direction: 'outgoing' (score passes from a relationship's source to its
 *              target, the default), 'incoming', or 'both'
 *
 * Returns (node_id, article_rank, ar_rank_position): positions 1..N by
 * descending score, ties by ascending node id.
 */
Datum
pdb_article_rank(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        float8 rank;
        int32  rank_pos;
    } AREntry;

    typedef struct {
        AREntry *entries;
        int count;
        int call_idx;
    } ARState;

    ARState *arstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        float8 damping = PG_GETARG_FLOAT8(0);
        int max_iter = PG_GETARG_INT32(1);
        float8 tol = PG_GETARG_FLOAT8(2);
        GraphDirection direction = graphview_parse_direction(text_to_cstring(PG_GETARG_TEXT_PP(3)));
        int i;
        int n = 0;
        int64 *node_ids = NULL;
        float8 *ranks;
        int *order;

        funcctx = SRF_FIRSTCALL_INIT();
        ranks = ar_compute(ar_view("article_rank"), direction, damping, max_iter, tol,
                           &node_ids, &n);

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
        arstate = palloc(sizeof(ARState));
        arstate->entries = palloc_extended(Max(n, 1) * sizeof(AREntry), MCXT_ALLOC_HUGE);
        arstate->count = n;
        arstate->call_idx = 0;
        MemoryContextSwitchTo(oldcontext);

        if (n > 0)
        {
            order = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
            for (i = 0; i < n; i++)
                order[i] = i;
            {
                ArSortKeys keys = {ranks, node_ids};

                qsort_arg(order, n, sizeof(int), ar_cmp_position, &keys);
            }
            for (i = 0; i < n; i++)
            {
                AREntry *e = &arstate->entries[order[i]];

                e->node_id = node_ids[order[i]];
                e->rank = ranks[order[i]];
                e->rank_pos = i + 1;
            }
            pfree(order);
        }

        /* The row descriptor is read on every later call, so it is built in
         * the multi-call context and not in this call's. */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = arstate;
        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    arstate = (ARState *) funcctx->user_fctx;

    if (arstate->call_idx < arstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = arstate->call_idx++;

        values[0] = Int64GetDatum(arstate->entries[idx].node_id);
        values[1] = Float8GetDatum(arstate->entries[idx].rank);
        values[2] = Int32GetDatum(arstate->entries[idx].rank_pos);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_article_rank_stream
 *
 * Article Rank with 20 iterations at most and a tolerance of 1e-7, returning
 * only the nodes whose score reaches a minimum.
 *
 * Parameters:
 *   min_rank: minimum Article Rank to include (default 0.0)
 *   damping_factor: damping factor (default 0.85)
 *   direction: as for pdb_article_rank (default 'outgoing')
 *
 * Returns (node_id, article_rank), in ascending node id order.
 */
Datum
pdb_article_rank_stream(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        float8 rank;
    } ARSEntry;

    typedef struct {
        ARSEntry *entries;
        int count;
        int call_idx;
    } ARSState;

    ARSState *arsstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        float8 min_rank = PG_GETARG_FLOAT8(0);
        float8 damping = PG_GETARG_FLOAT8(1);
        GraphDirection direction = graphview_parse_direction(text_to_cstring(PG_GETARG_TEXT_PP(2)));
        int i;
        int n = 0;
        int64 *node_ids = NULL;
        float8 *ranks;
        int idx = 0;

        funcctx = SRF_FIRSTCALL_INIT();
        ranks = ar_compute(ar_view("article_rank_stream"), direction, damping, 20, 1e-7,
                           &node_ids, &n);

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
        arsstate = palloc(sizeof(ARSState));
        arsstate->entries = palloc_extended(Max(n, 1) * sizeof(ARSEntry), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++)
        {
            if (ranks[i] >= min_rank)
            {
                arsstate->entries[idx].node_id = node_ids[i];
                arsstate->entries[idx].rank = ranks[i];
                idx++;
            }
        }
        arsstate->count = idx;
        arsstate->call_idx = 0;

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = arsstate;
        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    arsstate = (ARSState *) funcctx->user_fctx;

    if (arsstate->call_idx < arsstate->count) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        int idx = arsstate->call_idx++;

        values[0] = Int64GetDatum(arsstate->entries[idx].node_id);
        values[1] = Float8GetDatum(arsstate->entries[idx].rank);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
