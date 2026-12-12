/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Network Resilience Analysis
 * ============================
 * Analyze the resilience and robustness of a graph network.
 *
 * Provides metrics for understanding how well a network withstands
 * failures or targeted attacks:
 *
 * 1. Edge Connectivity: minimum edges to remove to disconnect graph
 * 2. Network Robustness: fraction of nodes that must be removed, highest
 *    degree first, to shrink the largest component to a given fraction
 *    (by default half) of the original node count
 *
 * Edge connectivity is exact (Stoer-Wagner minimum cut), so it refuses a
 * graph above NR_EXACT_MAX_NODES nodes.  Vertex connectivity is in
 * structure/vertex_connectivity.c.
 *
 * Use Cases:
 * - Infrastructure vulnerability analysis
 * - Network reliability assessment
 * - Identifying critical failure points
 * - Comparing network topologies for robustness
 *
 * References:
 * - Menger (1927): connectivity theorem
 * - Albert, Jeong & Barabasi (2000): "Error and attack tolerance"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/memutils.h"
#include "lib/stringinfo.h"
#include <string.h>
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"

#include "plexaridb.h"   /* the extension's shared declarations */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

/*
 * The largest graph pdb_edge_connectivity answers: its matrix holds an int32 for
 * each ordered pair of nodes and its time grows with the cube of the nodes.
 */
#define NR_EXACT_MAX_NODES 4096

PG_FUNCTION_INFO_V1(pdb_edge_connectivity);
PG_FUNCTION_INFO_V1(pdb_network_robustness);

/*
 * BFS to check if graph is connected.
 */
static bool
is_connected(int32 node_count, const GraphPair *edges, int32 edge_count, bool *excluded)
{
    bool *visited;
    int32 *queue;
    int32 queue_start = 0, queue_end = 0;
    int32 visited_count = 0;
    int32 first_node = -1;
    int32 active_nodes = 0;
    int i;

    visited = (bool *) palloc_extended(node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    queue = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

    /* Count active nodes and find first */
    for (i = 0; i < node_count; i++) {
        if (!excluded[i]) {
            active_nodes++;
            if (first_node < 0) first_node = i;
        }
    }

    if (active_nodes <= 1) {
        pfree(visited);
        pfree(queue);
        return true;
    }

    visited[first_node] = true;
    queue[queue_end++] = first_node;
    visited_count = 1;

    while (queue_start < queue_end) {
        int32 u = queue[queue_start++];
        int j;
        CHECK_FOR_INTERRUPTS();

        for (j = 0; j < edge_count; j++) {
            int32 v = -1;

            if (edges[j].a == u && !excluded[edges[j].b])
                v = edges[j].b;
            else if (edges[j].b == u && !excluded[edges[j].a])
                v = edges[j].a;

            if (v >= 0 && !visited[v]) {
                visited[v] = true;
                queue[queue_end++] = v;
                visited_count++;
            }
        }
    }

    pfree(visited);
    pfree(queue);

    return (visited_count == active_nodes);
}

/*
 * Find largest connected component size.
 */
static int32
largest_component_size(int32 node_count, const GraphPair *edges, int32 edge_count, bool *excluded)
{
    bool *visited;
    int32 *queue;
    int32 max_size = 0;
    int i;

    visited = (bool *) palloc_extended(node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    queue = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

    for (i = 0; i < node_count; i++) {
        if (!excluded[i] && !visited[i]) {
            int32 queue_start = 0, queue_end = 0;
            int32 comp_size = 0;
            int j;

            visited[i] = true;
            queue[queue_end++] = i;
            comp_size++;

            while (queue_start < queue_end) {
                int32 u = queue[queue_start++];
                CHECK_FOR_INTERRUPTS();

                for (j = 0; j < edge_count; j++) {
                    int32 v = -1;

                    if (edges[j].a == u && !excluded[edges[j].b])
                        v = edges[j].b;
                    else if (edges[j].b == u && !excluded[edges[j].a])
                        v = edges[j].a;

                    if (v >= 0 && !visited[v]) {
                        visited[v] = true;
                        queue[queue_end++] = v;
                        comp_size++;
                    }
                }
            }

            if (comp_size > max_size)
                max_size = comp_size;
        }
    }

    pfree(visited);
    pfree(queue);

    return max_size;
}

/*
 * The minimum cut of a connected graph, by Stoer and Wagner: repeatedly order
 * the nodes by how tightly each is tied to those before it; the last node's
 * total is a cut, and merging it into the one before it keeps every other cut.
 * The smallest such total is the minimum.  A connected graph has none below 1,
 * so a bridge ends it early.  The matrix is one row per node: see
 * NR_EXACT_MAX_NODES.
 */
static int32
min_cut(int32 n, const GraphPair *pairs, int32 pair_count)
{
    int32  *w = (int32 *) pdb_dense_alloc(CurrentMemoryContext, n, sizeof(int32), true, "pdb_edge_connectivity");
    int32  *live = (int32 *) palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE);
    int32  *tie = (int32 *) palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE);
    bool   *ordered = (bool *) palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE);
    int32   best = PG_INT32_MAX;
    int32   m;
    int32   i;

    for (i = 0; i < pair_count; i++)
    {
        w[pairs[i].a * n + pairs[i].b] = 1;
        w[pairs[i].b * n + pairs[i].a] = 1;
    }
    for (i = 0; i < n; i++)
        live[i] = i;

    for (m = n; m > 1 && best > 1; m--)
    {
        int32   prev = -1;
        int32   last = -1;
        int32   step;
        int32   j;

        memset(ordered, 0, m * sizeof(bool));
        memset(tie, 0, m * sizeof(int32));
        for (step = 0; step < m; step++)
        {
            int32   sel = -1;

            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < m; j++)
                if (!ordered[j] && (sel < 0 || tie[j] > tie[sel]))
                    sel = j;
            ordered[sel] = true;
            prev = last;
            last = sel;
            for (j = 0; j < m; j++)
                if (!ordered[j])
                    tie[j] += w[live[sel] * n + live[j]];
        }

        if (tie[last] < best)
            best = tie[last];

        for (j = 0; j < m; j++)
        {
            int32   sum = w[live[prev] * n + live[j]] + w[live[last] * n + live[j]];

            w[live[prev] * n + live[j]] = sum;
            w[live[j] * n + live[prev]] = sum;
        }
        live[last] = live[m - 1];
    }

    pfree(ordered);
    pfree(tie);
    pfree(live);
    pfree(w);
    return best;
}

/*
 * pdb_edge_connectivity
 *
 * Compute edge connectivity: the minimum number of edges whose removal
 * disconnects the graph, with parallel and reciprocal relationships one edge.
 * Exact, so bounded: NR_EXACT_MAX_NODES.
 *
 * Returns:
 *   INTEGER - Edge connectivity, or 0 if already disconnected.
 */
Datum
pdb_edge_connectivity(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    int32 node_count = 0;
    int32 pair_count = 0;
    int32 answer = 0;
    GraphView *gv = graphview_default();
    /* a caller row security restricts: the masked view of what its
     * policies admit, where the store can give one */
    if (gv == NULL)
        gv = algo_view_under_row_security("edge_connectivity", reads, lengthof(reads));
    int64 *node_ids = graphview_sorted_nodes(gv, &node_count);
    GraphPair *pairs;
    bool *excluded;

    if (node_count <= 1)
        PG_RETURN_INT32(0);
    if (node_count > NR_EXACT_MAX_NODES)
        ereport(ERROR,
                (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                 errmsg("edge connectivity is limited to graphs with %d nodes or fewer",
                        NR_EXACT_MAX_NODES),
                 errhint("The minimum degree bounds it from above.")));

    pairs = graphview_undirected_pairs(gv, node_ids, node_count, false, &pair_count);
    excluded = (bool *) palloc_extended(node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    if (is_connected(node_count, pairs, pair_count, excluded))
        answer = min_cut(node_count, pairs, pair_count);

    pfree(excluded);
    pfree(pairs);
    pfree(node_ids);

    PG_RETURN_INT32(answer);
}

/*
 * pdb_network_robustness
 *
 * Compute network robustness by simulating a targeted attack: remove
 * nodes in order of their degree in the whole graph, highest first, until
 * the largest connected component holds no more than threshold times the
 * original node count.
 *
 * Parameters:
 *   threshold: DOUBLE PRECISION - fraction of original size (default 0.5)
 *
 * Returns:
 *   DOUBLE PRECISION - Fraction of nodes that must be removed.
 *   Higher = more robust.
 */
Datum
pdb_network_robustness(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    float8 threshold = PG_NARGS() > 0 ? PG_GETARG_FLOAT8(0) : 0.5;
    GraphView *gv = graphview_default();
    /* a caller row security restricts: the masked view of what its
     * policies admit, where the store can give one */
    if (gv == NULL)
        gv = algo_view_under_row_security("network_robustness", reads, lengthof(reads));
    int64 *node_ids;
    int32 node_count = 0;
    GraphPair *edges;
    int32 edge_count = 0;
    int32 *degrees;
    int32 *sorted_nodes;
    bool *excluded;
    int32 original_size;
    int32 target_size;
    int32 removed = 0;
    int i, j;

    node_ids = graphview_sorted_nodes(gv, &node_count);
    if (node_count <= 1)
        PG_RETURN_FLOAT8(1.0);

    edges = graphview_undirected_pairs(gv, node_ids, node_count, false, &edge_count);
    degrees = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    for (i = 0; i < edge_count; i++)
    {
        degrees[edges[i].a]++;
        degrees[edges[i].b]++;
    }

    /* Sort nodes by degree descending */
    sorted_nodes = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++)
        sorted_nodes[i] = i;

    for (i = 0; i < node_count - 1; i++) {
        CHECK_FOR_INTERRUPTS();
        for (j = 0; j < node_count - 1 - i; j++) {
            if (degrees[sorted_nodes[j]] < degrees[sorted_nodes[j+1]]) {
                int32 tmp = sorted_nodes[j];
                sorted_nodes[j] = sorted_nodes[j+1];
                sorted_nodes[j+1] = tmp;
            }
        }
    }

    excluded = (bool *) palloc_extended(node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    original_size = node_count;
    target_size = (int32)(original_size * threshold);

    /* Remove highest-degree nodes one by one */
    for (i = 0; i < node_count; i++) {
        int32 lcc;

        CHECK_FOR_INTERRUPTS();

        excluded[sorted_nodes[i]] = true;
        removed++;

        lcc = largest_component_size(node_count, edges, edge_count, excluded);
        if (lcc <= target_size)
            break;
    }

    pfree(excluded);
    pfree(sorted_nodes);
    pfree(degrees);
    pfree(edges);
    pfree(node_ids);

    PG_RETURN_FLOAT8((float8)removed / node_count);
}
