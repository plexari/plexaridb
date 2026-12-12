/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Bridges and Articulation Points (Cut Edges and Cut Vertices)
 * =============================================================
 * Identifies critical edges and vertices whose removal disconnects the graph.
 *
 * A bridge (cut edge) is an edge whose removal increases the number of
 * connected components in the graph. An articulation point (cut vertex)
 * is a vertex whose removal increases the number of connected components.
 *
 * These are fundamental concepts in network resilience and vulnerability
 * analysis. They identify single points of failure in networks.
 *
 * Algorithm: Tarjan's Bridge-Finding Algorithm
 *   Uses DFS with discovery time and low-link values
 *   - discovery[v] = when vertex v was first visited
 *   - low[v] = earliest discovered vertex reachable from v's subtree
 *   - Edge (u,v) is a bridge if: low[v] > discovery[u]
 *   - Vertex u is articulation point if:
 *     * u is root of DFS tree and has 2+ children, OR
 *     * u is not root and has child v where low[v] >= discovery[u]
 *
 * Properties:
 *   - Every bridge connects two different 2-edge-connected components
 *   - Removing all bridges yields maximal 2-edge-connected subgraphs
 *   - Articulation points are crucial for network connectivity
 *   - A graph with no articulation points is biconnected
 *
 * Applications:
 *   - Network Infrastructure: Identify critical routers, links
 *   - Transportation: Find bottleneck roads, bridges in road networks
 *   - Social Networks: Identify brokers connecting communities
 *   - Power Grids: Find critical transmission lines
 *   - Supply Chains: Detect single points of failure
 *   - Internet Topology: Discover critical AS connections
 *   - Biological Networks: Find essential proteins
 *
 * Example Use Cases:
 *   1. Network Resilience: "Which servers are critical?"
 *   2. Infrastructure Planning: "Which roads cannot fail?"
 *   3. Community Structure: "Who bridges different groups?"
 *   4. Vulnerability Analysis: "What are the weak points?"
 *   5. Graph Decomposition: Split into biconnected components
 *
 * Complexity: O(V + E): one read of the edges, one iterative DFS
 *
 * References:
 *   - Tarjan (1974): "A Note on Finding the Bridges of a Graph"
 *   - Hopcroft & Tarjan (1973): "Efficient algorithms for graph manipulation"
 *   - Cormen et al. (2009): "Introduction to Algorithms" (CLRS)
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/array.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <string.h>
#include <limits.h>

#include "plexaridb.h"
#include "pdb_args.h"
#include "structure.h"

PG_FUNCTION_INFO_V1(pdb_find_bridges);
PG_FUNCTION_INFO_V1(pdb_find_articulation_points);

/* Bridge result */
typedef struct {
    int64 from_node;
    int64 to_node;
} Bridge;

/* What a call found */
typedef struct LowLinkResult
{
    bool       *is_articulation;    /* per node index */
    Bridge     *bridges;
    int32       bridge_count;
} LowLinkResult;

/*
 * The node set and its adjacency for both functions' arguments: the given
 * ids (NULL = every node in scope) and the direction ('both' reads the
 * undirected graph, 'outgoing' and 'incoming' follow one direction).
 * Neighbours are distinct, so parallel edges count as one edge, as in
 * NetworkX's Graph: a pair joined twice is still a bridge.
 */
static void
lowlink_load(FunctionCallInfo fcinfo, DirectedAdjacency *adj)
{
    PdbAdjMode  mode = PDB_ADJ_BOTH;
    int64      *ids = NULL;
    int32       id_count = 0;

    if (!PG_ARGISNULL(1))
    {
        char       *direction = pdb_direction_text(PG_GETARG_TEXT_PP(1), PDB_DIRECTION_WORDS_LONG);

        if (strcmp(direction, "outgoing") == 0)
            mode = PDB_ADJ_OUT;
        else if (strcmp(direction, "incoming") == 0)
            mode = PDB_ADJ_IN;
        else if (strcmp(direction, "both") != 0)
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("direction must be 'both', 'outgoing', or 'incoming'")));
    }
    if (!PG_ARGISNULL(0))
        ids = (int64 *) pdb_array_values(PG_GETARG_ARRAYTYPE_P(0), INT8OID,
                                         "node_ids", &id_count);

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");
    pdb_adjacency_load(adj, mode, ids, ids != NULL ? id_count : 0);
    SPI_finish();
}

/*
 * Tarjan's low-link walk over every node, iteratively: an explicit stack and
 * a per-node position in its neighbour list hold what the recursion held, so
 * a path's length is bounded by memory, not by the C stack.  Roots are taken
 * in node-id order and neighbours ascending, so the answer, and the
 * orientation of each bridge (DFS parent first), do not depend on a plan.
 *
 *   a bridge (u, v): a tree edge with low[v] > disc[u]
 *   an articulation point u: a root with two or more tree children, or a
 *   non-root with a tree child v where low[v] >= disc[u]
 */
static void
lowlink_walk(const DirectedAdjacency *adj, bool want_bridges, LowLinkResult *res)
{
    int32       n = adj->node_count;
    int32      *disc = palloc_extended(Max(n, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    int32      *low = palloc_extended(Max(n, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    int32      *parent = palloc_extended(Max(n, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    int64      *pos = palloc_extended(Max(n, 1) * sizeof(int64), MCXT_ALLOC_HUGE);
    int32      *stack = palloc_extended(Max(n, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    int32       bridge_capacity = 64;
    int32       time = 0;
    int32       r;

    res->is_articulation = palloc_extended(Max(n, 1) * sizeof(bool),
                                           MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    res->bridges = want_bridges ? palloc_extended(bridge_capacity * sizeof(Bridge), MCXT_ALLOC_HUGE) : NULL;
    res->bridge_count = 0;

    for (r = 0; r < n; r++)
        disc[r] = -1;

    for (r = 0; r < n; r++)
    {
        int32       sp = 0;
        int32       root_children = 0;

        if (disc[r] != -1)
            continue;
        disc[r] = low[r] = time++;
        parent[r] = -1;
        pos[r] = adj->out_start[r];
        stack[sp++] = r;

        while (sp > 0)
        {
            int32       u = stack[sp - 1];

            if (pos[u] < adj->out_start[u + 1])
            {
                int32       v = adj->out_adj[pos[u]++];

                if (disc[v] == -1)
                {
                    CHECK_FOR_INTERRUPTS();
                    if (u == r)
                        root_children++;
                    parent[v] = u;
                    disc[v] = low[v] = time++;
                    pos[v] = adj->out_start[v];
                    stack[sp++] = v;
                }
                else if (v != parent[u] && disc[v] < low[u])
                    low[u] = disc[v];
                continue;
            }

            /* every neighbour tried: close u into its parent */
            sp--;
            if (parent[u] >= 0)
            {
                int32       p = parent[u];

                if (low[u] < low[p])
                    low[p] = low[u];
                if (parent[p] != -1 && low[u] >= disc[p])
                    res->is_articulation[p] = true;
                if (want_bridges && low[u] > disc[p])
                {
                    if (res->bridge_count >= bridge_capacity)
                    {
                        if (bridge_capacity > INT_MAX / 2)
                            ereport(ERROR,
                                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                     errmsg("graph bridge list too large")));
                        bridge_capacity *= 2;
                        res->bridges = repalloc_huge(res->bridges,
                                                     (Size) bridge_capacity * sizeof(Bridge));
                    }
                    res->bridges[res->bridge_count].from_node = adj->node_ids[p];
                    res->bridges[res->bridge_count].to_node = adj->node_ids[u];
                    res->bridge_count++;
                }
            }
        }
        if (root_children > 1)
            res->is_articulation[r] = true;
    }

    pfree(disc);
    pfree(low);
    pfree(parent);
    pfree(pos);
    pfree(stack);
}

static Tuplestorestate *
lowlink_tuplestore(FunctionCallInfo fcinfo, TupleDesc tupdesc)
{
    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    MemoryContext oldcontext;
    Tuplestorestate *tupstore;

    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("set-valued function called in context that cannot accept a set")));
    rsinfo->returnMode = SFRM_Materialize;
    oldcontext = MemoryContextSwitchTo(rsinfo->econtext->ecxt_per_query_memory);
    rsinfo->setDesc = CreateTupleDescCopy(tupdesc);
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0,
                                     false, work_mem);
    rsinfo->setResult = tupstore;
    MemoryContextSwitchTo(oldcontext);
    return tupstore;
}

/*
 * pdb_find_bridges
 *
 * Find all bridges (cut edges) in the graph.
 *
 * Parameters:
 *   node_ids: Array of node IDs to analyze (NULL = all nodes) (BIGINT[])
 *   direction: 'both' (default), 'outgoing', or 'incoming' (TEXT)
 *
 * Returns:
 *   TABLE (from_node BIGINT, to_node BIGINT)
 */
Datum
pdb_find_bridges(PG_FUNCTION_ARGS)
{
    DirectedAdjacency adj;
    LowLinkResult res;
    TupleDesc   tupdesc;
    Tuplestorestate *tupstore;
    int32       i;

    tupdesc = CreateTemplateTupleDesc(2);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "from_node", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "to_node", INT8OID, -1, 0);
    tupstore = lowlink_tuplestore(fcinfo, tupdesc);

    lowlink_load(fcinfo, &adj);
    lowlink_walk(&adj, true, &res);

    for (i = 0; i < res.bridge_count; i++)
    {
        Datum       values[2];
        bool        nulls[2] = {false, false};

        values[0] = Int64GetDatum(res.bridges[i].from_node);
        values[1] = Int64GetDatum(res.bridges[i].to_node);
        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
    }

    PG_RETURN_VOID();
}

/*
 * pdb_find_articulation_points
 *
 * Find all articulation points (cut vertices) in the graph, in node-id order.
 *
 * Parameters:
 *   node_ids: Array of node IDs to analyze (NULL = all nodes) (BIGINT[])
 *   direction: 'both' (default), 'outgoing', or 'incoming' (TEXT)
 *
 * Returns:
 *   TABLE (node_id BIGINT)
 */
Datum
pdb_find_articulation_points(PG_FUNCTION_ARGS)
{
    DirectedAdjacency adj;
    LowLinkResult res;
    TupleDesc   tupdesc;
    Tuplestorestate *tupstore;
    int32       i;

    tupdesc = CreateTemplateTupleDesc(1);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
    tupstore = lowlink_tuplestore(fcinfo, tupdesc);

    lowlink_load(fcinfo, &adj);
    lowlink_walk(&adj, false, &res);

    for (i = 0; i < adj.node_count; i++)
    {
        Datum       values[1];
        bool        nulls[1] = {false};

        if (!res.is_articulation[i])
            continue;
        values[0] = Int64GetDatum(adj.node_ids[i]);
        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
    }

    PG_RETURN_VOID();
}
