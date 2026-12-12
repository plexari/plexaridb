/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Maximum Flow (Edmonds-Karp Algorithm)
 * ======================================
 * Find maximum flow in a weighted directed graph.
 *
 * The maximum flow problem finds the maximum amount of "flow" that can be sent
 * from a source vertex to a sink vertex through a network, respecting capacity
 * constraints on edges.
 *
 * Ford-Fulkerson Method:
 *   Repeatedly find augmenting paths from source to sink and increase flow
 *   along these paths until no more augmenting paths exist.
 *
 * Edmonds-Karp Algorithm:
 *   Specific implementation of Ford-Fulkerson using BFS to find shortest
 *   augmenting paths. Guarantees O(VE²) time complexity.
 *
 * Max-Flow Min-Cut Theorem:
 *   The maximum flow from s to t equals the capacity of the minimum cut
 *   separating s from t. A cut is a partition of vertices into two sets
 *   (S, T) where s ∈ S and t ∈ T.
 *
 * Applications:
 *   1. Network Routing: Maximum data throughput in networks
 *   2. Bipartite Matching: Maximum matching via flow networks
 *   3. Task Assignment: Assign workers to jobs optimally
 *   4. Supply Chain: Optimal distribution of goods
 *   5. Circulation Problems: Resource allocation with demands
 *   6. Image Segmentation: Min-cut for foreground/background
 *   7. Baseball Elimination: Determine playoff scenarios
 *   8. Airline Scheduling: Crew assignment, flight routing
 *
 * Real-World Examples:
 *   - Internet routing: Maximum bandwidth from source to destination
 *   - Transportation: Maximum traffic flow through road network
 *   - Pipeline networks: Maximum oil/gas flow
 *   - Supply chain: Optimal product distribution
 *   - Job scheduling: Maximum assignments respecting constraints
 *
 * Min-Cut Applications:
 *   - Network reliability: Find bottleneck edges
 *   - Image segmentation: Separate foreground/background
 *   - Community detection: Partition graph into communities
 *   - Clustering: Divide data into groups
 *
 * Complexity:
 *   - Edmonds-Karp: O(VE²)
 *   - Dinic's algorithm: O(V²E) - faster alternative
 *   - Push-relabel: O(V³) or O(V²E) depending on variant
 *
 * Properties:
 *   - Flow conservation: Flow in = Flow out at intermediate vertices
 *   - Capacity constraint: Flow on edge ≤ edge capacity
 *   - Max-flow = Min-cut (fundamental theorem)
 *   - Integral flows: If capacities are integers, max flow is integer
 *
 * References:
 *   - Ford & Fulkerson (1956): "Maximal flow through a network"
 *   - Edmonds & Karp (1972): "Theoretical improvements in algorithmic efficiency"
 *   - Dinic (1970): "Algorithm for solution of a problem of maximum flow"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/array.h"
#include "lib/stringinfo.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <string.h>
#include <float.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */

/* Forward declarations */
PG_FUNCTION_INFO_V1(pdb_max_flow);
PG_FUNCTION_INFO_V1(pdb_min_cut);

/* Flow network structure */
typedef struct {
    int64 *node_ids;
    int32 node_count;
    float8 **capacity;    /* Capacity matrix */
    float8 **flow;        /* Flow matrix */
} FlowNetwork;

/*
 * Build capacity matrix from edges
 */
static void
build_capacity_matrix(FlowNetwork *network)
{
    StringInfoData query;
    int ret, i, j;

    /* Initialize matrices */
    network->capacity = (float8 **) palloc_extended(network->node_count * sizeof(float8 *), MCXT_ALLOC_HUGE);
    network->flow = (float8 **) palloc_extended(network->node_count * sizeof(float8 *), MCXT_ALLOC_HUGE);

    for (i = 0; i < network->node_count; i++) {
        CHECK_FOR_INTERRUPTS();
        network->capacity[i] = (float8 *) palloc_extended(network->node_count * sizeof(float8), MCXT_ALLOC_HUGE);
        network->flow[i] = (float8 *) palloc_extended(network->node_count * sizeof(float8), MCXT_ALLOC_HUGE);
        for (j = 0; j < network->node_count; j++) {
            network->capacity[i][j] = 0.0;
            network->flow[i][j] = 0.0;
        }
    }

    /* Query edges with weights (capacities) - cast to proper types */
    {
        int gid = get_current_graph_id();
        initStringInfo(&query);
        appendStringInfoString(&query,
            "SELECT e.from_node, e.to_node, "
            "CAST(COALESCE(e.weight, 1.0) AS double precision) AS capacity "
            "FROM pdb_edges e ");
        pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
    }

    ret = SPI_execute(query.data, true, 0);
    pfree(query.data);

    if (ret != SPI_OK_SELECT)
        elog(ERROR, "Failed to fetch edges");

    /* Fill capacity matrix */
    for (i = 0; i < SPI_processed; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        int64 from_node = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
        int64 to_node = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
        float8 capacity = DatumGetFloat8(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 3, &isnull));

        /* Find indices */
        int from_idx = -1, to_idx = -1;
        CHECK_FOR_INTERRUPTS();
        for (j = 0; j < network->node_count; j++) {
            if (network->node_ids[j] == from_node) from_idx = j;
            if (network->node_ids[j] == to_node) to_idx = j;
        }

        /* Parallel edges between the same pair add their capacities. */
        if (from_idx >= 0 && to_idx >= 0) {
            network->capacity[from_idx][to_idx] += capacity;
        }
    }
}

/*
 * BFS to find augmenting path in residual graph
 */
static bool
bfs_find_path(FlowNetwork *network, int32 source_idx, int32 sink_idx, int32 *parent)
{
    bool *visited;
    int32 *queue;
    int32 queue_start = 0;
    int32 queue_end = 0;
    int i;
    bool found = false;

    visited = (bool *) palloc_extended(network->node_count * sizeof(bool), MCXT_ALLOC_HUGE);
    queue = (int32 *) palloc_extended(network->node_count * sizeof(int32), MCXT_ALLOC_HUGE);

    for (i = 0; i < network->node_count; i++) {
        visited[i] = false;
        parent[i] = -1;
    }

    /* Start BFS from source */
    queue[queue_end++] = source_idx;
    visited[source_idx] = true;

    while (queue_start < queue_end && !found) {
        int32 u = queue[queue_start++];

        /* Check all neighbors */
        for (i = 0; i < network->node_count; i++) {
            /* Residual capacity = capacity - current flow */
            float8 residual = network->capacity[u][i] - network->flow[u][i];

            if (!visited[i] && residual > 0.0) {
                parent[i] = u;
                visited[i] = true;
                queue[queue_end++] = i;

                if (i == sink_idx) {
                    found = true;
                    break;
                }
            }
        }

        CHECK_FOR_INTERRUPTS();
    }

    pfree(visited);
    pfree(queue);

    return found;
}

/*
 * Edmonds-Karp algorithm for maximum flow
 */
static float8
edmonds_karp(FlowNetwork *network, int32 source_idx, int32 sink_idx)
{
    int32 *parent;
    float8 max_flow = 0.0;

    parent = (int32 *) palloc_extended(network->node_count * sizeof(int32), MCXT_ALLOC_HUGE);

    /* Find augmenting paths using BFS */
    while (bfs_find_path(network, source_idx, sink_idx, parent)) {
        float8 path_flow;
        int32 v;

        /* Find minimum residual capacity along path */
        path_flow = DBL_MAX;
        v = sink_idx;

        while (v != source_idx) {
            int32 u = parent[v];
            float8 residual = network->capacity[u][v] - network->flow[u][v];
            if (residual < path_flow)
                path_flow = residual;
            v = u;
        }

        /* Update flow along path */
        v = sink_idx;
        while (v != source_idx) {
            int32 u = parent[v];
            network->flow[u][v] += path_flow;
            network->flow[v][u] -= path_flow;  /* Reverse flow */
            v = u;
        }

        max_flow += path_flow;

        CHECK_FOR_INTERRUPTS();
    }

    pfree(parent);

    return max_flow;
}

/*
 * pdb_max_flow
 *
 * Compute maximum flow from source to sink using Edmonds-Karp algorithm.
 *
 * Parameters:
 *   source_id: Source vertex (BIGINT)
 *   sink_id: Sink vertex (BIGINT)
 *
 * Returns:
 *   DOUBLE PRECISION - Maximum flow value
 *
 * Note: Edge weights represent capacities. If weight is NULL, capacity = 1.
 */
Datum
pdb_max_flow(PG_FUNCTION_ARGS)
{
    int64 source_id = PG_GETARG_INT64(0);
    int64 sink_id = PG_GETARG_INT64(1);
    int32 source_idx = -1, sink_idx = -1;
    float8 max_flow;
    int i, ret;

    FlowNetwork network;

    /* Connect to SPI */
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Get all nodes */
    {
        int gid = get_current_graph_id();
        StringInfoData q; initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&q,
            "ORDER BY n.node_id");
        ret = SPI_execute(q.data, true, 0);
        pfree(q.data);
    }
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "Failed to fetch nodes");

    network.node_count = SPI_processed;
    if (network.node_count == 0) {
        SPI_finish();
        PG_RETURN_FLOAT8(0.0);
    }

    network.node_ids = (int64 *) palloc_extended(network.node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < network.node_count; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        network.node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));

        if (network.node_ids[i] == source_id) source_idx = i;
        if (network.node_ids[i] == sink_id) sink_idx = i;
    }

    if (source_idx < 0)
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                        errmsg("source node " INT64_FORMAT " not found", source_id)));

    if (sink_idx < 0)
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                        errmsg("sink node " INT64_FORMAT " not found", sink_id)));

    /* Build capacity matrix */
    build_capacity_matrix(&network);

    /* Run Edmonds-Karp */
    max_flow = edmonds_karp(&network, source_idx, sink_idx);

    /* Cleanup */
    for (i = 0; i < network.node_count; i++) {
        pfree(network.capacity[i]);
        pfree(network.flow[i]);
    }
    pfree(network.capacity);
    pfree(network.flow);
    pfree(network.node_ids);

    SPI_finish();

    PG_RETURN_FLOAT8(max_flow);
}

/*
 * pdb_min_cut
 *
 * Find minimum cut using max-flow min-cut theorem.
 *
 * Parameters:
 *   source_id: Source vertex (BIGINT)
 *   sink_id: Sink vertex (BIGINT)
 *
 * Returns:
 *   TABLE (from_node BIGINT, to_node BIGINT)
 *   - Edges in the minimum cut
 *
 * The minimum cut has capacity equal to maximum flow (max-flow min-cut theorem).
 */
Datum
pdb_min_cut(PG_FUNCTION_ARGS)
{
    int64 source_id = PG_GETARG_INT64(0);
    int64 sink_id = PG_GETARG_INT64(1);
    int32 source_idx = -1, sink_idx = -1;
    int i, j, ret;
    bool *reachable;

    FlowNetwork network;

    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext per_query_ctx;
    MemoryContext oldcontext;

    /* Connect to SPI */
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Get all nodes */
    {
        int gid = get_current_graph_id();
        StringInfoData q; initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&q,
            "ORDER BY n.node_id");
        ret = SPI_execute(q.data, true, 0);
        pfree(q.data);
    }
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "Failed to fetch nodes");

    network.node_count = SPI_processed;
    if (network.node_count == 0) {
        SPI_finish();
        PDB_SRF_RETURN_EMPTY();
    }

    network.node_ids = (int64 *) palloc_extended(network.node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < network.node_count; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        network.node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));

        if (network.node_ids[i] == source_id) source_idx = i;
        if (network.node_ids[i] == sink_id) sink_idx = i;
    }

    if (source_idx < 0)
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                        errmsg("source node " INT64_FORMAT " not found", source_id)));

    if (sink_idx < 0)
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                        errmsg("sink node " INT64_FORMAT " not found", sink_id)));

    /* Build capacity matrix */
    build_capacity_matrix(&network);

    /* Run Edmonds-Karp to compute max flow */
    edmonds_karp(&network, source_idx, sink_idx);

    /* Find reachable vertices from source in residual graph */
    int32 *queue;
    int32 queue_start, queue_end;

    reachable = (bool *) palloc_extended(network.node_count * sizeof(bool), MCXT_ALLOC_HUGE);
    for (i = 0; i < network.node_count; i++)
        reachable[i] = false;

    /* BFS from source in residual graph */
    queue = (int32 *) palloc_extended(network.node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    queue_start = 0;
    queue_end = 0;

    queue[queue_end++] = source_idx;
    reachable[source_idx] = true;

    while (queue_start < queue_end) {
        int32 u = queue[queue_start++];
        CHECK_FOR_INTERRUPTS();

        for (i = 0; i < network.node_count; i++) {
            float8 residual = network.capacity[u][i] - network.flow[u][i];
            if (!reachable[i] && residual > 0.0) {
                reachable[i] = true;
                queue[queue_end++] = i;
            }
        }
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
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "from_node", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "to_node", INT8OID, -1, 0);

    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    /* Find cut edges: from reachable to non-reachable */
    for (i = 0; i < network.node_count; i++) {
        CHECK_FOR_INTERRUPTS();
        if (reachable[i]) {
            for (j = 0; j < network.node_count; j++) {
                if (!reachable[j] && network.capacity[i][j] > 0.0) {
                    Datum values[2];
                    bool nulls[2] = {false, false};

                    values[0] = Int64GetDatum(network.node_ids[i]);
                    values[1] = Int64GetDatum(network.node_ids[j]);

                    tuplestore_putvalues(tupstore, tupdesc, values, nulls);
                }
            }
        }
    }

    /* Cleanup */
    for (i = 0; i < network.node_count; i++) {
        pfree(network.capacity[i]);
        pfree(network.flow[i]);
    }
    pfree(network.capacity);
    pfree(network.flow);
    pfree(network.node_ids);
    pfree(reachable);
    pfree(queue);

    SPI_finish();

    PG_RETURN_VOID();
}
