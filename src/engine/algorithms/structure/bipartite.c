/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Bipartite Graph Detection & 2-Coloring
 * =======================================
 * Determines if a graph can be properly colored with 2 colors.
 *
 * A bipartite graph is one whose vertices can be divided into two disjoint sets
 * such that every edge connects a vertex in one set to a vertex in the other set.
 * Equivalently, a graph is bipartite if and only if it contains no odd-length cycles.
 *
 * 2-Coloring Algorithm:
 *   Use BFS/DFS to assign colors (0 or 1) to vertices
 *   - Start with any vertex, assign color 0
 *   - Assign opposite color to all neighbors
 *   - If an edge connects two same-colored vertices → not bipartite
 *   - If the graph is successfully 2-colored → bipartite
 *
 * Bipartite Characterization:
 *   - A graph is bipartite ⟺ it has no odd-length cycles
 *   - A graph is bipartite ⟺ it is 2-colorable
 *   - Trees are always bipartite
 *   - Even-length cycles are bipartite
 *   - Odd-length cycles are NOT bipartite
 *
 * Applications:
 *   1. Job Assignment: Workers ↔ Jobs (matching problem)
 *   2. Course Scheduling: Students ↔ Courses (assignment)
 *   3. Recommendation Systems: Users ↔ Items (collaborative filtering)
 *   4. Network Flow: Source ↔ Sink problems
 *   5. Dating/Marriage: Men ↔ Women (stable marriage)
 *   6. Conflict Detection: Find incompatible pairs
 *   7. Graph Coloring: Check if 2 colors sufficient
 *
 * Real-World Examples:
 *   - Job matching: Assign workers to jobs optimally
 *   - Timetabling: Schedule students to courses without conflicts
 *   - Sports scheduling: Home vs Away games
 *   - Network design: Separate network into two layers
 *   - Recommendation: User-item bipartite graph for collaborative filtering
 *
 * Bipartite Matching:
 *   Once a graph is known to be bipartite, these can be solved:
 *   - Maximum matching (maximum number of edges with no shared vertices)
 *   - Perfect matching (all vertices are matched)
 *   - Minimum vertex cover
 *   - Maximum independent set
 *
 * Properties:
 *   - Trees are always bipartite
 *   - Cycles of even length are bipartite
 *   - Cycles of odd length are NOT bipartite
 *   - Complete bipartite graph K(m,n) has m+n vertices
 *   - Grid graphs are bipartite
 *
 * Complexity:
 *   - Time: O(V + E): one read of the edges, one BFS
 *   - Space: O(V) - color array
 *
 * References:
 *   - König (1916): "Graphok és alkalmazásuk" (Graphs and their applications)
 *   - Hall (1935): "On representatives of subsets" (Hall's marriage theorem)
 *   - Hopcroft & Karp (1973): "An n^(5/2) algorithm for maximum matchings"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/array.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"

#include "plexaridb.h"
#include "pdb_args.h"
#include "structure.h"

PG_FUNCTION_INFO_V1(pdb_is_bipartite);
PG_FUNCTION_INFO_V1(pdb_bipartite_sets);

#define COLOR_NONE -1

/*
 * The undirected graph over the given ids (NULL = every node in scope), read
 * once.  A self-loop is kept, so a node joined to itself makes the graph
 * not bipartite.
 */
static void
bipartite_load(FunctionCallInfo fcinfo, DirectedAdjacency *adj)
{
    int64      *ids = NULL;
    int32       id_count = 0;

    if (!PG_ARGISNULL(0))
        ids = (int64 *) pdb_array_values(PG_GETARG_ARRAYTYPE_P(0), INT8OID,
                                         "node_ids", &id_count);
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");
    pdb_adjacency_load(adj, PDB_ADJ_BOTH, ids, ids != NULL ? id_count : 0);
    SPI_finish();
}

/*
 * Two-colour every component by BFS, roots in node-id order: colors[i] is 0
 * or 1.  False at the first edge whose ends share a colour (an odd cycle).
 */
bool
pdb_bipartite_color(const DirectedAdjacency *adj, int32 *colors)
{
    int32       n = adj->node_count;
    int32      *queue = palloc_extended(Max(n, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    bool        ok = true;
    int32       r;

    for (r = 0; r < n; r++)
        colors[r] = COLOR_NONE;

    for (r = 0; r < n && ok; r++)
    {
        int32       head = 0;
        int32       tail = 0;

        if (colors[r] != COLOR_NONE)
            continue;
        colors[r] = 0;
        queue[tail++] = r;
        while (head < tail && ok)
        {
            int32       u = queue[head++];
            int64       j;

            if ((head & 0x3FFF) == 0)
                CHECK_FOR_INTERRUPTS();
            for (j = adj->out_start[u]; j < adj->out_start[u + 1]; j++)
            {
                int32       v = adj->out_adj[j];

                if (colors[v] == COLOR_NONE)
                {
                    colors[v] = 1 - colors[u];
                    queue[tail++] = v;
                }
                else if (colors[v] == colors[u])
                {
                    ok = false;
                    break;
                }
            }
        }
    }
    pfree(queue);
    return ok;
}

/*
 * pdb_is_bipartite
 *
 * Check if graph is bipartite (2-colorable).
 *
 * Parameters:
 *   node_ids: Array of node IDs to check (NULL = all nodes) (BIGINT[])
 *
 * Returns:
 *   BOOLEAN - true if bipartite, false if not
 */
Datum
pdb_is_bipartite(PG_FUNCTION_ARGS)
{
    DirectedAdjacency adj;
    int32      *colors;

    bipartite_load(fcinfo, &adj);
    colors = palloc_extended(Max(adj.node_count, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    PG_RETURN_BOOL(pdb_bipartite_color(&adj, colors));
}

/*
 * pdb_bipartite_sets
 *
 * The two sets of a bipartite graph, one row per distinct node in node-id
 * order.
 *
 * Parameters:
 *   node_ids: Array of node IDs to partition (NULL = all nodes) (BIGINT[])
 *
 * Returns:
 *   TABLE (node_id BIGINT, set_id INTEGER)
 *   - set_id is 0 or 1 for the two bipartite sets
 *   - Error if graph is not bipartite
 */
Datum
pdb_bipartite_sets(PG_FUNCTION_ARGS)
{
    DirectedAdjacency adj;
    int32      *colors;
    int32       i;
    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc   tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext oldcontext;

    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("set-valued function called in context that cannot accept a set")));

    bipartite_load(fcinfo, &adj);
    colors = palloc_extended(Max(adj.node_count, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    if (!pdb_bipartite_color(&adj, colors))
        ereport(ERROR,
                (errcode(ERRCODE_DATA_EXCEPTION),
                 errmsg("graph is not bipartite - contains odd-length cycle"),
                 errhint("Use pdb_is_bipartite() to check before calling this function")));

    rsinfo->returnMode = SFRM_Materialize;
    oldcontext = MemoryContextSwitchTo(rsinfo->econtext->ecxt_per_query_memory);
    tupdesc = CreateTemplateTupleDesc(2);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "set_id", INT4OID, -1, 0);
    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0,
                                     false, work_mem);
    rsinfo->setResult = tupstore;
    MemoryContextSwitchTo(oldcontext);

    for (i = 0; i < adj.node_count; i++)
    {
        Datum       values[2];
        bool        nulls[2] = {false, false};

        values[0] = Int64GetDatum(adj.node_ids[i]);
        values[1] = Int32GetDatum(colors[i]);
        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
    }

    PG_RETURN_VOID();
}
