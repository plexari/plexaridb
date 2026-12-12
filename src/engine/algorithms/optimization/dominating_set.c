/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Minimum Dominating Set (Greedy Approximation)
 * ===============================================
 * Find a small dominating set of the graph.
 *
 * A dominating set S is a subset of vertices such that every vertex
 * is either in S or adjacent to at least one vertex in S.
 * Finding the minimum dominating set is NP-hard; this uses a greedy
 * approximation that selects the vertex covering the most uncovered
 * neighbors at each step.
 *
 * Algorithm (Greedy):
 * 1. While there are uncovered vertices:
 *    a. Pick the vertex that dominates the most uncovered vertices
 *    b. Add it to the dominating set
 *    c. Mark it and all its neighbors as covered
 *
 * Approximation ratio: O(ln(max_degree + 1))
 *
 * Use Cases:
 * - Wireless sensor network placement
 * - Server placement in distributed systems
 * - Social network influence: minimum set to reach everyone
 * - Facility location problems
 *
 * References:
 * - Chvatal (1979): "A Greedy Heuristic for the Set-Covering Problem"
 * - Garey & Johnson (1979): Computers and Intractability
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/memutils.h"
#include "utils/array.h"
#include "executor/spi.h"
#include <string.h>
#include "catalog/pg_type.h"
#include "miscadmin.h"

#include "plexaridb.h"   /* the extension's shared declarations */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */

PG_FUNCTION_INFO_V1(pdb_dominating_set);
PG_FUNCTION_INFO_V1(pdb_dominating_set_size);

/*
 * Compute a greedy dominating set.
 * Returns array of node IDs in the dominating set.
 */
static int64 *
compute_dominating_set(int64 *node_ids, int32 node_count,
                       const GraphPair *edges, int32 edge_count,
                       int32 *set_size_out, MemoryContext result_ctx)
{
    bool *covered;       /* vertex is dominated (in set or neighbor of set) */
    bool *in_set;        /* vertex is in dominating set */
    int64 *result;
    int32 set_size = 0;
    int32 uncovered_count;
    int i, j;

    covered = (bool *) palloc_extended(node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    in_set = (bool *) palloc_extended(node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    uncovered_count = node_count;

    while (uncovered_count > 0) {
        int32 best = -1;
        int32 best_score = -1;

        CHECK_FOR_INTERRUPTS();

        /* Find vertex that covers the most uncovered vertices */
        for (i = 0; i < node_count; i++) {
            int32 score;
            CHECK_FOR_INTERRUPTS();

            if (in_set[i]) continue;

            score = 0;
            /* Count self if uncovered */
            if (!covered[i])
                score++;

            /* Count uncovered neighbors */
            for (j = 0; j < edge_count; j++) {
                int32 neighbor = -1;

                if (edges[j].a == i)
                    neighbor = edges[j].b;
                else if (edges[j].b == i)
                    neighbor = edges[j].a;

                if (neighbor >= 0 && !covered[neighbor])
                    score++;
            }

            if (score > best_score) {
                best_score = score;
                best = i;
            }
        }

        if (best < 0 || best_score <= 0)
            break;

        /* Add best vertex to dominating set */
        in_set[best] = true;
        set_size++;

        /* Mark best and its neighbors as covered */
        if (!covered[best]) {
            covered[best] = true;
            uncovered_count--;
        }

        for (j = 0; j < edge_count; j++) {
            int32 neighbor = -1;

            if (edges[j].a == best)
                neighbor = edges[j].b;
            else if (edges[j].b == best)
                neighbor = edges[j].a;

            if (neighbor >= 0 && !covered[neighbor]) {
                covered[neighbor] = true;
                uncovered_count--;
            }
        }
    }

    /* Collect result */
    result = (int64 *) MemoryContextAllocExtended(result_ctx, Max(set_size, 1) * sizeof(int64), MCXT_ALLOC_HUGE);
    {
        int idx = 0;
        for (i = 0; i < node_count; i++) {
            if (in_set[i])
                result[idx++] = node_ids[i];
        }
    }

    pfree(covered);
    pfree(in_set);

    *set_size_out = set_size;
    return result;
}

/*
 * The set over the graph as both entry points read it: NULL and a size of 0 on
 * an empty graph.
 */
static int64 *
dominating_set_of_graph(int32 *set_size_out)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    int32 node_count = 0;
    int32 pair_count = 0;
    GraphView *gv = graphview_default();
    int64 *node_ids;

    /* a caller row security restricts: the masked view of what its
     * policies admit, where the store can give one */
    if (gv == NULL)
        gv = algo_view_under_row_security("dominating_set", reads, lengthof(reads));
    node_ids = graphview_sorted_nodes(gv, &node_count);
    GraphPair *pairs;
    int64 *set;

    *set_size_out = 0;
    if (node_count == 0)
        return NULL;

    pairs = graphview_undirected_pairs(gv, node_ids, node_count, false, &pair_count);
    set = compute_dominating_set(node_ids, node_count, pairs, pair_count,
                                 set_size_out, CurrentMemoryContext);
    pfree(pairs);
    pfree(node_ids);
    return set;
}

/*
 * pdb_dominating_set
 *
 * Find a greedy minimum dominating set.
 *
 * Returns:
 *   BIGINT[] - Array of node IDs in the dominating set.
 */
Datum
pdb_dominating_set(PG_FUNCTION_ARGS)
{
    int32 ds_size;
    int64 *ds_nodes = dominating_set_of_graph(&ds_size);
    Datum *datums;
    ArrayType *result;
    int i;

    if (ds_nodes == NULL)
        PG_RETURN_ARRAYTYPE_P(construct_empty_array(INT8OID));

    datums = (Datum *) palloc_extended(Max(ds_size, 1) * sizeof(Datum), MCXT_ALLOC_HUGE);
    for (i = 0; i < ds_size; i++)
        datums[i] = Int64GetDatum(ds_nodes[i]);

    result = construct_array(datums, ds_size, INT8OID, sizeof(int64), FLOAT8PASSBYVAL, TYPALIGN_DOUBLE);

    pfree(datums);
    pfree(ds_nodes);

    PG_RETURN_ARRAYTYPE_P(result);
}

/*
 * pdb_dominating_set_size
 *
 * The size of the set pdb_dominating_set answers.
 *
 * Returns:
 *   INTEGER - Size of the dominating set.
 */
Datum
pdb_dominating_set_size(PG_FUNCTION_ARGS)
{
    int32 ds_size;
    int64 *ds_nodes = dominating_set_of_graph(&ds_size);

    if (ds_nodes != NULL)
        pfree(ds_nodes);

    PG_RETURN_INT32(ds_size);
}
