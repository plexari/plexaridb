/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Topological Sort (Kahn's Algorithm)
 * ====================================
 * Orders vertices in a DAG such that for every edge u→v, u comes before v.
 *
 * A topological sort (or topological ordering) is a linear ordering of vertices
 * in a directed acyclic graph (DAG) where for every directed edge (u,v), vertex
 * u comes before vertex v in the ordering.
 *
 * Key Properties:
 *   - Only possible for DAGs (Directed Acyclic Graphs)
 *   - If graph has a cycle, topological sort is impossible
 *   - A DAG may have multiple valid topological orderings
 *   - Reverse of DFS finish times gives one valid topological order
 *
 * Algorithm: Kahn's (breadth-first), used by both functions here:
 *   - Start with nodes that have in-degree 0
 *   - Remove nodes and edges, add to result
 *   - Continue until all nodes processed or cycle detected
 * Reverse depth-first finish order also gives a topological order, but
 * this file does not implement it.
 *
 * Applications:
 *   1. Build Systems: Compile dependencies (Makefile, npm, gradle)
 *   2. Package Managers: Installation order (pip, apt, npm)
 *   3. Task Scheduling: Precedence constraints (project management)
 *   4. Course Prerequisites: University course planning
 *   5. Spreadsheets: Formula evaluation order
 *   6. Database Query Optimization: Join order
 *   7. Deadlock Detection: Resource allocation order
 *   8. Version Control: Commit linearization
 *
 * Real-World Examples:
 *   - Build systems: Compile source.c before linking executable
 *   - Package install: Install dependencies before dependent packages
 *   - Courses: Take Calculus I before Calculus II
 *   - Tasks: Complete design before implementation
 *   - Makefiles: Build object files before final binary
 *
 * Cycle Detection:
 *   If a cycle exists, no topological ordering is possible
 *   Algorithm will detect cycle and report error
 *   Useful for detecting circular dependencies
 *
 * Complexity:
 *   - Time: O(V + E) - visit each vertex and edge once
 *   - Space: O(V) - for in-degree array and queue/stack
 *
 * Multiple Orderings:
 *   A DAG may have multiple valid topological sorts
 *   Example: Graph 1→2, 1→3 has orderings [1,2,3] and [1,3,2]
 *   Algorithm produces one valid ordering deterministically
 *
 * Use Cases:
 *   - Build automation: Determine compilation order
 *   - Dependency resolution: Package installation sequence
 *   - Task planning: Schedule tasks with prerequisites
 *   - Data pipeline: Process data in dependency order
 *   - Curriculum planning: Course sequence design
 *
 * References:
 *   - Kahn (1962): "Topological sorting of large networks"
 *   - Cormen et al. (2009): "Introduction to Algorithms" (CLRS)
 *   - Knuth (1997): "The Art of Computer Programming, Vol 1"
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
#include "plexaridb.h"
#include "pdb_args.h"
#include "pdb_neighbours.h"

/* Forward declarations */
PG_FUNCTION_INFO_V1(pdb_topological_sort);
PG_FUNCTION_INFO_V1(pdb_is_dag);

/*
 * Each node's in-degree within the node set: the number of distinct nodes
 * of the set with an edge to it.  It is counted from the same outgoing
 * lists Kahn's loop decrements along, so parallel edges count once and a
 * source outside the set not at all, and a node reaches in-degree 0
 * exactly when every predecessor in the set has been placed.
 */
static void
compute_in_degrees(PdbNbrSource *src, const int64 *node_ids,
                   const PdbIdIndex *by_id, int32 node_count, int32 *in_degrees)
{
    int32 i, k;

    for (i = 0; i < node_count; i++)
        in_degrees[i] = 0;

    for (i = 0; i < node_count; i++) {
        int64 *targets = NULL;
        int32 n_targets = pdb_nbr_get(src, node_ids[i], &targets, NULL);

        CHECK_FOR_INTERRUPTS();
        for (k = 0; k < n_targets; k++) {
            int32 v_idx = pdb_id_index_find(by_id, targets[k]);

            if (v_idx >= 0)
                in_degrees[v_idx]++;
        }
        if (targets)
            pfree(targets);
    }
}

/*
 * A node's targets, ascending and distinct, read through SQL.  The store
 * is not asked: its neighbour lists do not tell an edge's direction.
 */
static int64 *
topo_get_neighbors(PdbNbrSource *src, int64 node_id, int32 *neighbor_count)
{
    int64 *neighbors = NULL;

    *neighbor_count = pdb_nbr_get(src, node_id, &neighbors, NULL);
    return neighbors;
}

/*
 * pdb_topological_sort
 *
 * Compute topological ordering of nodes using Kahn's algorithm.
 *
 * Parameters:
 *   node_ids: Array of node IDs to sort (NULL = all nodes) (BIGINT[])
 *
 * Returns:
 *   TABLE (node_id BIGINT, order_position INTEGER)
 *   - Nodes in topological order
 *   - order_position starts at 1
 *   - Error if cycle detected
 */
Datum
pdb_topological_sort(PG_FUNCTION_ARGS)
{
    ArrayType *node_array = NULL;
    int64 *node_ids = NULL;
    int32 node_count;

    PdbNbrSource *src;
    PdbIdIndex *by_id;
    int32 *in_degrees;
    int32 *queue;
    int32 queue_start = 0;
    int32 queue_end = 0;
    int32 *result_order;
    int32 result_count = 0;
    int i;
    int ret;

    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext per_query_ctx;
    MemoryContext oldcontext;

    /* Connect to SPI early */
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Get node list */
    if (!PG_ARGISNULL(0)) {
        node_array = PG_GETARG_ARRAYTYPE_P(0);
        node_ids = (int64 *) pdb_array_values(node_array, INT8OID, "node_ids", &node_count);
    } else {
        /* Get all nodes from pdb_nodes */
        {
            int _gid2 = get_current_graph_id();
            StringInfoData _nq;
            initStringInfo(&_nq);
            appendStringInfoString(&_nq,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&_nq, "n", PDB_SCOPE_NODE, _gid2);
            appendStringInfoString(&_nq,
                "ORDER BY n.node_id");
            ret = SPI_execute(_nq.data, true, 0);
            pfree(_nq.data);
        }
        if (ret != SPI_OK_SELECT)
            elog(ERROR, "Failed to fetch nodes");

        node_count = SPI_processed;
        if (node_count > 0) {
            node_ids = (int64 *) palloc_extended(node_count * sizeof(int64), MCXT_ALLOC_HUGE);
            for (i = 0; i < node_count; i++) {
                bool isnull;
                HeapTuple tuple = SPI_tuptable->vals[i];
                node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            }
        }
    }

    if (node_count == 0) {
        SPI_finish();
        PDB_SRF_RETURN_EMPTY();
    }

    /* Allocate arrays */
    in_degrees = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    queue = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    result_order = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

    src = pdb_nbr_open(PDB_ADJ_OUT, false, PDB_NBR_WHOLE);
    by_id = pdb_id_index_build(node_ids, node_count);

    /* Compute in-degrees */
    compute_in_degrees(src, node_ids, by_id, node_count, in_degrees);

    /* Kahn's algorithm: Start with nodes that have in-degree 0 */
    for (i = 0; i < node_count; i++) {
        if (in_degrees[i] == 0) {
            queue[queue_end++] = i;
        }
    }

    /* Process queue */
    while (queue_start < queue_end) {
        int32 u_idx = queue[queue_start++];
        result_order[result_count++] = u_idx;

        /* Get neighbors */
        int64 *neighbors;
        int32 neighbor_count;
        neighbors = topo_get_neighbors(src, node_ids[u_idx], &neighbor_count);

        /* Decrease in-degree for each neighbor */
        for (i = 0; i < neighbor_count; i++) {
            /* Find neighbor index */
            int32 v_idx;
            CHECK_FOR_INTERRUPTS();
            v_idx = pdb_id_index_find(by_id, neighbors[i]);

            if (v_idx >= 0) {
                in_degrees[v_idx]--;
                if (in_degrees[v_idx] == 0) {
                    queue[queue_end++] = v_idx;
                }
            }
        }

        if (neighbors)
            pfree(neighbors);

        /* Allow interruption for large graphs */
        if (queue_start % 100 == 0)
            CHECK_FOR_INTERRUPTS();
    }

    pdb_nbr_close(src);
    pdb_id_index_free(by_id);

    /* Check if all nodes were processed (cycle detection) */
    if (result_count != node_count) {
        pfree(in_degrees);
        pfree(queue);
        pfree(result_order);
        SPI_finish();

        ereport(ERROR,
                (errcode(ERRCODE_DATA_EXCEPTION),
                 errmsg("graph contains a cycle - topological sort not possible"),
                 errhint("Only directed acyclic graphs (DAGs) can be topologically sorted")));
    }

    /* Set up return tuple */
    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("set-valued function called in context that cannot accept a set")));

    rsinfo->returnMode = SFRM_Materialize;

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(2);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "order_position", INT4OID, -1, 0);

    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    /* Output results */
    for (i = 0; i < result_count; i++) {
        Datum values[2];
        bool nulls[2] = {false, false};

        values[0] = Int64GetDatum(node_ids[result_order[i]]);
        values[1] = Int32GetDatum(i + 1);  /* 1-based position */

        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
    }

    /* Cleanup */
    pfree(in_degrees);
    pfree(queue);
    pfree(result_order);

    SPI_finish();

    PG_RETURN_VOID();
}

/*
 * pdb_is_dag
 *
 * Check if graph is a Directed Acyclic Graph (DAG).
 *
 * Parameters:
 *   node_ids: Array of node IDs to check (NULL = all nodes) (BIGINT[])
 *
 * Returns:
 *   BOOLEAN - true if DAG (no cycles), false if contains cycle
 */
Datum
pdb_is_dag(PG_FUNCTION_ARGS)
{
    ArrayType *node_array = NULL;
    int64 *node_ids = NULL;
    int32 node_count;

    PdbNbrSource *src;
    PdbIdIndex *by_id;
    int32 *in_degrees;
    int32 *queue;
    int32 queue_start = 0;
    int32 queue_end = 0;
    int32 processed_count = 0;
    int i;
    int ret;
    bool is_dag;

    /* Connect to SPI */
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Get node list */
    if (!PG_ARGISNULL(0)) {
        node_array = PG_GETARG_ARRAYTYPE_P(0);
        node_ids = (int64 *) pdb_array_values(node_array, INT8OID, "node_ids", &node_count);
    } else {
        /* Get all nodes from pdb_nodes */
        {
            int _gid2 = get_current_graph_id();
            StringInfoData _nq;
            initStringInfo(&_nq);
            appendStringInfoString(&_nq,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&_nq, "n", PDB_SCOPE_NODE, _gid2);
            appendStringInfoString(&_nq,
                "ORDER BY n.node_id");
            ret = SPI_execute(_nq.data, true, 0);
            pfree(_nq.data);
        }
        if (ret != SPI_OK_SELECT)
            elog(ERROR, "Failed to fetch nodes");

        node_count = SPI_processed;
        if (node_count > 0) {
            node_ids = (int64 *) palloc_extended(node_count * sizeof(int64), MCXT_ALLOC_HUGE);
            for (i = 0; i < node_count; i++) {
                bool isnull;
                HeapTuple tuple = SPI_tuptable->vals[i];
                node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            }
        }
    }

    if (node_count == 0) {
        SPI_finish();
        PG_RETURN_BOOL(true);  /* Empty graph is a DAG */
    }

    /* Allocate arrays */
    in_degrees = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    queue = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

    src = pdb_nbr_open(PDB_ADJ_OUT, false, PDB_NBR_WHOLE);
    by_id = pdb_id_index_build(node_ids, node_count);

    /* Compute in-degrees */
    compute_in_degrees(src, node_ids, by_id, node_count, in_degrees);

    /* Start with nodes that have in-degree 0 */
    for (i = 0; i < node_count; i++) {
        if (in_degrees[i] == 0) {
            queue[queue_end++] = i;
        }
    }

    /* Process queue (same as topological sort) */
    while (queue_start < queue_end) {
        int32 u_idx = queue[queue_start++];
        processed_count++;

        /* Get neighbors */
        int64 *neighbors;
        int32 neighbor_count;
        neighbors = topo_get_neighbors(src, node_ids[u_idx], &neighbor_count);

        /* Decrease in-degree for each neighbor */
        for (i = 0; i < neighbor_count; i++) {
            /* Find neighbor index */
            int32 v_idx;
            CHECK_FOR_INTERRUPTS();
            v_idx = pdb_id_index_find(by_id, neighbors[i]);

            if (v_idx >= 0) {
                in_degrees[v_idx]--;
                if (in_degrees[v_idx] == 0) {
                    queue[queue_end++] = v_idx;
                }
            }
        }

        if (neighbors)
            pfree(neighbors);
    }

    /* If all nodes processed, it's a DAG; otherwise there's a cycle */
    is_dag = (processed_count == node_count);

    /* Cleanup */
    pdb_nbr_close(src);
    pdb_id_index_free(by_id);
    pfree(in_degrees);
    pfree(queue);

    SPI_finish();

    PG_RETURN_BOOL(is_dag);
}
