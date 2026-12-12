/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Maximum Bipartite Matching
 * ===========================
 * Find a maximum matching in a bipartite graph using augmenting paths.
 *
 * A matching is a set of edges with no shared endpoints. A maximum matching
 * has the largest possible number of edges. In a bipartite graph, this can
 * be solved in polynomial time.
 *
 * Algorithm (Hopcroft-Karp), over the graph read once:
 * 1. Verify graph is bipartite using BFS coloring
 * 2. BFS layers from the free nodes of side 0, then vertex-disjoint
 *    shortest augmenting paths along them, walked iteratively
 * 3. Augment the matching along every path found
 * 4. Repeat until a BFS reaches no free node of side 1
 *
 * Complexity: O(E * sqrt(V))
 *
 * Use Cases:
 * - Job assignment (workers to tasks)
 * - Course scheduling (students to courses)
 * - Network resource allocation
 * - Stable marriage problem applications
 *
 * References:
 * - Hopcroft & Karp (1973): "An n^(5/2) algorithm for maximum matchings"
 * - Cormen et al. (2009): Introduction to Algorithms, Chapter 26.3
 */


#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/memutils.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"

#include "plexaridb.h"
#include "structure.h"

PG_FUNCTION_INFO_V1(pdb_bipartite_matching);
PG_FUNCTION_INFO_V1(pdb_bipartite_matching_size);

#define HK_INF PG_INT32_MAX

typedef struct BMState {
    int64 *from_ids;
    int64 *to_ids;
    int32 match_count;
} BMState;

/*
 * BFS layers from every free node of side 0.  dist[u] is a side-0 node's
 * layer (HK_INF when unreached); *dist_free is the layer at which a free
 * side-1 node is first met, HK_INF when none is: the matching is maximum.
 */
static void
hk_layers(const DirectedAdjacency *adj, const int32 *color, const int32 *match,
          int32 *dist, int32 *queue, int32 *dist_free)
{
    int32       n = adj->node_count;
    int32       head = 0;
    int32       tail = 0;
    int32       u;

    *dist_free = HK_INF;
    for (u = 0; u < n; u++)
    {
        if (color[u] != 0)
            continue;
        if (match[u] < 0)
        {
            dist[u] = 0;
            queue[tail++] = u;
        }
        else
            dist[u] = HK_INF;
    }
    while (head < tail)
    {
        int64       j;

        u = queue[head++];
        if (dist[u] >= *dist_free)
            continue;
        if ((head & 0x3FFF) == 0)
            CHECK_FOR_INTERRUPTS();
        for (j = adj->out_start[u]; j < adj->out_start[u + 1]; j++)
        {
            int32       w = match[adj->out_adj[j]];

            if (w < 0)
            {
                if (*dist_free == HK_INF)
                    *dist_free = dist[u] + 1;
            }
            else if (dist[w] == HK_INF)
            {
                dist[w] = dist[u] + 1;
                queue[tail++] = w;
            }
        }
    }
}

/*
 * One augmenting path from the free side-0 node root along the layers,
 * walked with an explicit stack (stack[k] a side-0 node, via[k] the side-1
 * node taken from it), and the matching flipped along it.  it[] is each
 * node's next neighbour, kept across the phase's walks; a node that leads
 * nowhere is closed (dist HK_INF).
 */
static bool
hk_augment(const DirectedAdjacency *adj, int32 root, int32 dist_free, int32 *match,
           int32 *dist, int64 *it, int32 *stack, int32 *via)
{
    int32       sp = 0;

    stack[sp++] = root;
    while (sp > 0)
    {
        int32       x = stack[sp - 1];

        if (it[x] < adj->out_start[x + 1])
        {
            int32       v = adj->out_adj[it[x]++];
            int32       w = match[v];

            if (w < 0)
            {
                int32       k;

                if (dist[x] + 1 != dist_free)
                    continue;
                via[sp - 1] = v;
                for (k = 0; k < sp; k++)
                {
                    match[stack[k]] = via[k];
                    match[via[k]] = stack[k];
                }
                return true;
            }
            if (dist[w] == dist[x] + 1)
            {
                CHECK_FOR_INTERRUPTS();
                via[sp - 1] = v;
                stack[sp++] = w;
            }
            continue;
        }
        dist[x] = HK_INF;
        sp--;
    }
    return false;
}

/*
 * The scope's undirected graph, two-coloured (an error when it cannot be),
 * and a maximum matching between side 0 and side 1.  Returns the matching's
 * size; *pairs_from / *pairs_to hold its edges (side 0 first, in node-id
 * order) when pairs_from is not NULL.
 */
static int32
bipartite_max_matching(int64 **pairs_from, int64 **pairs_to)
{
    DirectedAdjacency adj;
    int32       n;
    int32      *color;
    int32      *match;
    int32      *dist;
    int32      *queue;
    int64      *it;
    int32      *stack;
    int32      *via;
    int32       dist_free;
    int32       size = 0;
    int32       u;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");
    pdb_adjacency_load(&adj, PDB_ADJ_BOTH, NULL, 0);
    SPI_finish();
    n = adj.node_count;

    color = palloc_extended(Max(n, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    if (!pdb_bipartite_color(&adj, color))
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                        errmsg("graph is not bipartite")));

    match = palloc_extended(Max(n, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    dist = palloc_extended(Max(n, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    queue = palloc_extended(Max(n, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    it = palloc_extended(Max(n, 1) * sizeof(int64), MCXT_ALLOC_HUGE);
    stack = palloc_extended(Max(n, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    via = palloc_extended(Max(n, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    for (u = 0; u < n; u++)
        match[u] = -1;

    for (;;)
    {
        hk_layers(&adj, color, match, dist, queue, &dist_free);
        if (dist_free == HK_INF)
            break;
        for (u = 0; u < n; u++)
            it[u] = adj.out_start[u];
        for (u = 0; u < n; u++)
        {
            if (color[u] != 0 || match[u] >= 0)
                continue;
            if ((u & 0x3FFF) == 0)
                CHECK_FOR_INTERRUPTS();
            if (hk_augment(&adj, u, dist_free, match, dist, it, stack, via))
                size++;
        }
    }

    if (pairs_from != NULL)
    {
        int32       k = 0;

        *pairs_from = palloc_extended(Max(size, 1) * sizeof(int64), MCXT_ALLOC_HUGE);
        *pairs_to = palloc_extended(Max(size, 1) * sizeof(int64), MCXT_ALLOC_HUGE);
        for (u = 0; u < n; u++)
            if (color[u] == 0 && match[u] >= 0)
            {
                (*pairs_from)[k] = adj.node_ids[u];
                (*pairs_to)[k] = adj.node_ids[match[u]];
                k++;
            }
    }
    return size;
}

/*
 * pdb_bipartite_matching
 *
 * Find a maximum bipartite matching.
 * Returns error if graph is not bipartite.
 *
 * Returns:
 *   SET OF (from_node BIGINT, to_node BIGINT)
 */
Datum
pdb_bipartite_matching(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL())
    {
        MemoryContext oldcontext;
        TupleDesc   tupdesc;
        BMState    *state;

        funcctx = SRF_FIRSTCALL_INIT();
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = (BMState *) palloc(sizeof(BMState));
        state->match_count = bipartite_max_matching(&state->from_ids, &state->to_ids);

        tupdesc = CreateTemplateTupleDesc(2);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "from_node", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "to_node", INT8OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = state;
        funcctx->max_calls = state->match_count;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls)
    {
        Datum       values[2];
        bool        nulls[2] = {false, false};
        HeapTuple   tuple;
        BMState    *state = (BMState *) funcctx->user_fctx;
        int32       idx = funcctx->call_cntr;

        values[0] = Int64GetDatum(state->from_ids[idx]);
        values[1] = Int64GetDatum(state->to_ids[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_bipartite_matching_size
 *
 * Return the size of the maximum bipartite matching.
 *
 * Returns:
 *   INTEGER - Size of the maximum matching, or error if not bipartite.
 */
Datum
pdb_bipartite_matching_size(PG_FUNCTION_ARGS)
{
    PG_RETURN_INT32(bipartite_max_matching(NULL, NULL));
}
