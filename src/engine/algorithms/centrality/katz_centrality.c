/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Katz Centrality
 * ================
 * Compute Katz centrality for all nodes in the graph.
 *
 * Katz centrality measures the influence of a node based on the total
 * number of walks (of all lengths) between nodes, with longer walks
 * weighted exponentially less via an attenuation factor alpha.
 *
 * Formula:
 *   C_Katz(i) = sum_{k=1}^{inf} sum_{j=1}^{n} alpha^k * (A^k)_{ji}
 *
 * This is computed iteratively:
 *   x_{t+1} = alpha * A^T * x_t + beta
 *
 * where alpha < 1/spectral_radius(A) for convergence, and beta is a
 * constant bias (typically 1.0).
 *
 * Compared to other centrality measures:
 * - Degree centrality: only considers direct neighbors
 * - Eigenvector centrality: converges to dominant eigenvector
 * - Katz centrality: considers all paths, with exponential decay
 * - PageRank: like Katz but normalizes by out-degree
 *
 * Complexity: O(iterations * E) - typically 20-100 iterations
 *
 * Use Cases:
 * - Social network influence measurement
 * - Citation network analysis
 * - Web page importance ranking
 * - Communication network analysis
 *
 * References:
 * - Katz (1953): "A new status index derived from sociometric analysis"
 * - Newman (2010): Networks: An Introduction, Chapter 7.4
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/hsearch.h"
#include "utils/memutils.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <math.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */

/* Forward declarations */
PG_FUNCTION_INFO_V1(pdb_katz_centrality);

/* SRF state */
typedef struct KatzState {
    int64 *node_ids;
    float8 *scores;
    int32 *ranks;
    int32 node_count;
} KatzState;

/* Rank order: higher score first; arg is the scores array. */
static int
katz_cmp_desc(const void *x, const void *y, void *arg)
{
    const float8 *scores = (const float8 *) arg;
    float8 a = scores[*(const int32 *) x];
    float8 b = scores[*(const int32 *) y];

    return (a < b) - (a > b);
}

/*
 * pdb_katz_centrality
 *
 * Compute Katz centrality for all nodes.
 *
 * Parameters:
 *   alpha: Attenuation factor (DOUBLE PRECISION, default 0.1)
 *          Must be less than 1/spectral_radius for convergence.
 *   beta:  Bias constant (DOUBLE PRECISION, default 1.0)
 *   max_iterations: Maximum iterations (INTEGER, default 100)
 *   tolerance: Convergence threshold (DOUBLE PRECISION, default 1e-6)
 *   direction: 'outgoing' (a node scored by the walks that end at it,
 *              following each relationship from source to target; the
 *              default), 'incoming' (the walks that start at it), or 'both'
 *
 * Returns:
 *   SET OF (node_id BIGINT, score DOUBLE PRECISION, rank INTEGER): scores
 *   divided by the largest, rank 1 for the highest and tied scores sharing
 *   a rank.
 */
Datum
pdb_katz_centrality(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        float8 alpha = PG_NARGS() > 0 && !PG_ARGISNULL(0) ? PG_GETARG_FLOAT8(0) : 0.1;
        float8 beta = PG_NARGS() > 1 && !PG_ARGISNULL(1) ? PG_GETARG_FLOAT8(1) : 1.0;
        int32 max_iter = PG_NARGS() > 2 && !PG_ARGISNULL(2) ? PG_GETARG_INT32(2) : 100;
        float8 tolerance = PG_NARGS() > 3 && !PG_ARGISNULL(3) ? PG_GETARG_FLOAT8(3) : 1e-6;
        GraphDirection direction = PG_NARGS() > 4 && !PG_ARGISNULL(4)
            ? graphview_parse_direction(text_to_cstring(PG_GETARG_TEXT_PP(4)))
            : GRAPH_DIR_OUTGOING;
        int64 *node_ids = NULL;
        int32 node_count = 0;
        GraphPair *edges = NULL;
        int32 edge_count = 0;
        float8 *x, *x_new;
        int i, iter;
        KatzState *state;

        if (alpha <= 0.0 || alpha >= 1.0)
            ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                            errmsg("alpha must be between 0 and 1 (got %f)", alpha)));

        funcctx = SRF_FIRSTCALL_INIT();

        /* The graph read alike from the store and through SQL: nodes in
         * ascending id order and the relationships followed in `direction`
         * (graphview_oriented_pairs), each as often as it is stored and a
         * self-loop once, in ascending order, so the sums run in the same
         * order on both paths.  For a caller row security restricts, the
         * masked view of what its policies admit. */
        {
            static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
            GraphView  *gv = graphview_default();

            if (gv == NULL)
                gv = algo_view_under_row_security("katz_centrality", reads, lengthof(reads));
            node_ids = graphview_sorted_nodes(gv, &node_count);
            edges = graphview_oriented_pairs(gv, node_ids, node_count, direction, &edge_count);
        }

        if (node_count == 0) {
            funcctx->max_calls = 0;
            SRF_RETURN_DONE(funcctx);
        }

        /* Iterative Katz centrality: x = alpha * A^T * x + beta */
        x = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);
        x_new = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);

        /* Initialize x to zeros */
        for (i = 0; i < node_count; i++)
            x[i] = 0.0;

        for (iter = 0; iter < max_iter; iter++) {
            float8 diff = 0.0;

            /* x_new = beta (constant vector) */
            for (i = 0; i < node_count; i++)
                x_new[i] = beta;

            /* x_new += alpha * A^T * x: for each pair (u -> v), add
             * alpha * x[u] to x_new[v].  With direction 'both' the pairs
             * already hold each relationship both ways. */
            for (i = 0; i < edge_count; i++)
                x_new[edges[i].b] += alpha * x[edges[i].a];

            /* Check convergence */
            for (i = 0; i < node_count; i++) {
                float8 d = fabs(x_new[i] - x[i]);
                if (d > diff) diff = d;
            }

            /* Swap x and x_new */
            {
                float8 *tmp = x;
                x = x_new;
                x_new = tmp;
            }

            if (diff < tolerance)
                break;

            CHECK_FOR_INTERRUPTS();
        }

        /* Normalize: divide by max score */
        {
            float8 max_score = 0.0;
            for (i = 0; i < node_count; i++) {
                if (x[i] > max_score)
                    max_score = x[i];
            }
            if (max_score > 0.0) {
                for (i = 0; i < node_count; i++)
                    x[i] /= max_score;
            }
        }

        /* Store results in multi_call context */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = (KatzState *) palloc(sizeof(KatzState));
        state->node_count = node_count;
        state->node_ids = (int64 *) palloc_extended(node_count * sizeof(int64), MCXT_ALLOC_HUGE);
        state->scores = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);

        state->ranks = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

        memcpy(state->node_ids, node_ids, node_count * sizeof(int64));
        memcpy(state->scores, x, node_count * sizeof(float8));

        /* Rank: one more than the number of nodes scoring higher. */
        {
            int32 *order = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

            for (i = 0; i < node_count; i++)
                order[i] = i;
            qsort_arg(order, node_count, sizeof(int32), katz_cmp_desc, state->scores);
            for (i = 0; i < node_count; i++)
                state->ranks[order[i]] =
                    (i > 0 && state->scores[order[i]] == state->scores[order[i - 1]])
                    ? state->ranks[order[i - 1]] : i + 1;
            pfree(order);
        }

        tupdesc = CreateTemplateTupleDesc(3);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "score", FLOAT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 3, "rank", INT4OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->user_fctx = state;
        funcctx->max_calls = node_count;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        KatzState *state = (KatzState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int64GetDatum(state->node_ids[idx]);
        values[1] = Float8GetDatum(state->scores[idx]);
        values[2] = Int32GetDatum(state->ranks[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
