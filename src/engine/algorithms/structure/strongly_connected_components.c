/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Strongly Connected Components - Tarjan's Algorithm
 * ===================================================
 * Find maximal sets of mutually reachable vertices in directed graphs.
 *
 * A strongly connected component (SCC) is a maximal set of vertices where
 * every vertex is reachable from every other vertex following directed edges.
 *
 * Algorithm: Tarjan's (1972)
 * - One read of the edges among the given nodes, one iterative DFS: O(V+E)
 * - Uses discovery time and low-link values
 * - Stack-based approach to identify components
 *
 * Use Cases:
 * - Dependency analysis (package managers, build systems)
 * - Call graph analysis (detect recursive cycles)
 * - Web page navigation (strongly connected web clusters)
 * - Circuit design (feedback loops)
 * - Program analysis (control flow)
 *
 * Difference from Weakly Connected Components:
 * - WCC: Treats edges as undirected (ignores direction)
 * - SCC: Respects edge direction (requires bidirectional paths)
 *
 * Example:
 *   1 → 2 → 3
 *   ↑       ↓
 *   └───────┘
 *
 *   SCC: {1, 2, 3} (all mutually reachable)
 *
 * References:
 * - Tarjan (1972): "Depth-first search and linear graph algorithms"
 * - Cormen et al. (2009): Introduction to Algorithms, Chapter 22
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

PG_FUNCTION_INFO_V1(pdb_strongly_connected_components);

/*
 * pdb_strongly_connected_components
 *
 * Find strongly connected components using Tarjan's algorithm.
 * Works on DIRECTED graphs only.
 *
 * Parameters:
 *   node_ids: Array of node IDs to analyze
 *
 * Returns:
 *   TABLE (node_id BIGINT, component_id INTEGER), one row per array element
 *
 * Notes:
 * - Component IDs are 0, 1, 2, ... in the order the walk closes them; the
 *   walk takes the nodes in id order and each node's targets ascending, so
 *   the numbers depend on the graph alone, not on a plan or the array's order
 * - Nodes in same component are mutually reachable
 * - Single-node components indicate nodes not in any cycle
 * - Only follows directed edges (from_node → to_node) between the given nodes
 * - A repeated id is one node, its rows the same component
 *
 * Example:
 *   SELECT node_id, component_id
 *   FROM pdb_strongly_connected_components(ARRAY[1,2,3,4,5]);
 */
Datum
pdb_strongly_connected_components(PG_FUNCTION_ARGS)
{
    int64      *node_ids;
    int32       node_count;
    DirectedAdjacency adj;
    int32      *scc_id;
    int32       i;
    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc   tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext oldcontext;

    if (PG_ARGISNULL(0))
        ereport(ERROR,
                (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                 errmsg("node_ids array cannot be NULL")));

    node_ids = (int64 *) pdb_array_values(PG_GETARG_ARRAYTYPE_P(0), INT8OID,
                                          "node_ids", &node_count);
    if (node_count == 0)
        PDB_SRF_RETURN_EMPTY();

    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("set-valued function called in context that cannot accept a set")));
    rsinfo->returnMode = SFRM_Materialize;
    oldcontext = MemoryContextSwitchTo(rsinfo->econtext->ecxt_per_query_memory);
    tupdesc = CreateTemplateTupleDesc(2);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "component_id", INT4OID, -1, 0);
    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0,
                                     false, work_mem);
    rsinfo->setResult = tupstore;
    MemoryContextSwitchTo(oldcontext);

    /* the store's lists when it answers for the caller, else one SQL read */
    if (!pdb_adjacency_load_store_out(&adj, node_ids, node_count))
    {
        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");
        pdb_adjacency_load(&adj, PDB_ADJ_OUT, node_ids, node_count);
        SPI_finish();
    }

    scc_id = palloc_extended(Max(adj.node_count, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    (void) pdb_tarjan_scc(&adj, scc_id);

    for (i = 0; i < node_count; i++)
    {
        Datum       values[2];
        bool        nulls[2] = {false, false};

        values[0] = Int64GetDatum(node_ids[i]);
        values[1] = Int32GetDatum(scc_id[pdb_directed_adjacency_index(&adj, node_ids[i])]);
        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
    }

    PG_RETURN_VOID();
}
