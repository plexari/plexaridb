/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Eulerian Path & Circuit Detection (Hierholzer's Algorithm)
 * ===========================================================
 * Find paths/circuits that visit every edge exactly once.
 *
 * An Eulerian path is a path in a graph that visits every edge exactly once.
 * An Eulerian circuit (or cycle) is an Eulerian path that starts and ends at
 * the same vertex.
 *
 * Eulerian Path Existence (Undirected Graph):
 *   - Graph must be connected (ignoring isolated vertices)
 *   - Must have exactly 0 or 2 vertices of odd degree
 *   - 0 odd vertices → Eulerian circuit exists
 *   - 2 odd vertices → Eulerian path exists (between the two odd vertices)
 *   - More than 2 odd vertices → No Eulerian path
 *
 * Eulerian Path Existence (Directed Graph; this file treats every edge as
 * undirected and does not use these conditions):
 *   - Graph must be weakly connected
 *   - For Eulerian circuit: in-degree = out-degree for all vertices
 *   - For Eulerian path: at most one vertex with (out-degree - in-degree) = 1
 *                        and at most one with (in-degree - out-degree) = 1
 *
 * Hierholzer's Algorithm:
 *   1. Start at any vertex (or odd-degree vertex for path)
 *   2. Follow edges, removing them along the way
 *   3. When stuck, backtrack and find another unused edge
 *   4. Merge cycles to form the Eulerian path/circuit
 *
 * Applications:
 *   1. Route Planning: Street sweeping, mail delivery routes
 *   2. Circuit Design: PCB routing, VLSI design
 *   3. DNA Sequencing: De Bruijn graphs for genome assembly
 *   4. Network Topology: Network inspection, graph drawing
 *   5. Puzzle Solving: Seven Bridges of Königsberg
 *   6. Game Theory: Hamiltonian path games
 *   7. Chinese Postman Problem: Minimum route covering all edges
 *
 * Real-World Examples:
 *   - Seven Bridges of Königsberg: Original Eulerian path problem (no solution)
 *   - Mail carrier routes: Visit every street exactly once
 *   - Snow plowing: Clear every street with minimum backtracking
 *   - DNA fragment assembly: Reconstruct genome from overlapping reads
 *   - Network cable inspection: Test every connection once
 *
 * Famous Problems:
 *   - Seven Bridges of Königsberg (Euler, 1736): Proved no solution exists
 *   - Icosian Game (Hamilton): Related to Hamiltonian paths
 *   - Chinese Postman Problem: Find shortest route covering all edges
 *
 * Complexity:
 *   - Time: O(V + E) for Hierholzer's algorithm with adjacency lists; the
 *     implementation here scans the whole edge array for each unused
 *     edge, which makes it O(E^2)
 *   - Space: O(E) - storing the path
 *
 * References:
 *   - Euler (1736): "Solutio problematis ad geometriam situs pertinentis"
 *   - Hierholzer (1873): "Über die Möglichkeit einen Linienzug zu durchlaufen"
 *   - Fleury (1883): Alternative algorithm for Eulerian paths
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

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "pdb_args.h"

/* Forward declarations */
PG_FUNCTION_INFO_V1(pdb_is_eulerian);
PG_FUNCTION_INFO_V1(pdb_eulerian_path);

/* Edge structure for Hierholzer's algorithm */
typedef struct {
    int64 from_node;
    int64 to_node;
    int64 edge_id;
    bool used;
} Edge;

static int
cmp_int64(const void *a, const void *b)
{
    int64 x = *(const int64 *) a;
    int64 y = *(const int64 *) b;

    return (x > y) - (x < y);
}

/* Index of id in the sorted array ids[0..n-1], or -1. */
static int32
node_index(const int64 *ids, int32 n, int64 id)
{
    const int64 *hit = bsearch(&id, ids, n, sizeof(int64), cmp_int64);

    return hit ? (int32) (hit - ids) : -1;
}

static int32
uf_find(int32 *parent, int32 x)
{
    while (parent[x] != x) {
        parent[x] = parent[parent[x]];
        x = parent[x];
    }
    return x;
}

/*
 * The graph the Eulerian functions work on: the node set sorted and
 * without duplicates, the edges of the current graph with both ends in
 * it (ordered by edge id), each node's undirected degree over those
 * edges (a self-loop counts twice), and whether those edges are
 * connected, ignoring nodes with no edge.  An edge with an end outside
 * the set is not part of the graph, so it neither counts in a degree nor
 * is walked.
 */
typedef struct EulerGraph {
    int64  *node_ids;
    int32   node_count;
    Edge   *edges;
    int32   edge_count;
    int32  *degrees;
    bool    edges_connected;
} EulerGraph;

static void
load_euler_graph(int64 *node_ids, int32 node_count, EulerGraph *g)
{
    StringInfoData query;
    int ret;
    int32 i, kept = 0, root = -1;
    int32 *uf;
    int gid = get_current_graph_id();

    /* Sort and drop duplicate ids so a node can be found by bsearch. */
    qsort(node_ids, node_count, sizeof(int64), cmp_int64);
    for (i = 0; i < node_count; i++) {
        if (kept == 0 || node_ids[kept - 1] != node_ids[i])
            node_ids[kept++] = node_ids[i];
    }
    g->node_ids = node_ids;
    g->node_count = kept;
    g->degrees = (int32 *) palloc_extended(Max(kept, 1) * sizeof(int32),
                                           MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    g->edges = NULL;
    g->edge_count = 0;
    g->edges_connected = true;

    initStringInfo(&query);
    appendStringInfoString(&query,
        "SELECT e.edge_id, e.from_node, e.to_node FROM pdb_edges e ");
    pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
    appendStringInfoString(&query,
        "ORDER BY e.edge_id");

    ret = SPI_execute(query.data, true, 0);
    pfree(query.data);

    if (ret != SPI_OK_SELECT)
        elog(ERROR, "Failed to fetch edges");
    if (SPI_processed == 0 || kept == 0)
        return;

    g->edges = (Edge *) palloc_extended(SPI_processed * sizeof(Edge), MCXT_ALLOC_HUGE);
    uf = (int32 *) palloc_extended(kept * sizeof(int32), MCXT_ALLOC_HUGE);
    for (i = 0; i < kept; i++)
        uf[i] = i;

    for (i = 0; i < (int32) SPI_processed; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        int64 edge_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
        int64 from_node = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
        int64 to_node = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 3, &isnull));
        int32 fi = node_index(node_ids, kept, from_node);
        int32 ti = node_index(node_ids, kept, to_node);
        Edge *e;

        CHECK_FOR_INTERRUPTS();
        if (fi < 0 || ti < 0)
            continue;
        e = &g->edges[g->edge_count++];
        e->edge_id = edge_id;
        e->from_node = from_node;
        e->to_node = to_node;
        e->used = false;
        g->degrees[fi]++;
        g->degrees[ti]++;
        uf[uf_find(uf, fi)] = uf_find(uf, ti);
    }

    /* Every node with an edge must share one union-find root. */
    for (i = 0; i < kept; i++) {
        int32 r;

        CHECK_FOR_INTERRUPTS();
        if (g->degrees[i] == 0)
            continue;
        r = uf_find(uf, i);
        if (root < 0)
            root = r;
        else if (r != root) {
            g->edges_connected = false;
            break;
        }
    }
    pfree(uf);
}

/*
 * Find unused edge from node
 */
static int32
find_unused_edge(Edge *edges, int32 edge_count, int64 from_node)
{
    int i;

    for (i = 0; i < edge_count; i++) {
        if (!edges[i].used) {
            /* Treat edges as undirected */
            if (edges[i].from_node == from_node || edges[i].to_node == from_node) {
                return i;
            }
        }
    }

    return -1;
}

/*
 * Hierholzer's algorithm to find Eulerian path/circuit
 */
static int64 *
hierholzer_algorithm(Edge *edges, int32 edge_count, int64 start_node, int32 *path_length)
{
    int64 *path;
    int64 *stack;
    int32 stack_top = 0;
    int32 path_pos = 0;
    int64 current_node;

    /* Allocate space for path (will have edge_count + 1 vertices) */
    path = (int64 *) palloc_extended((edge_count + 1) * sizeof(int64), MCXT_ALLOC_HUGE);
    stack = (int64 *) palloc_extended((edge_count + 1) * sizeof(int64), MCXT_ALLOC_HUGE);

    /* Start Hierholzer's algorithm */
    stack[stack_top++] = start_node;

    while (stack_top > 0) {
        current_node = stack[stack_top - 1];

        /* Find an unused edge from current node */
        int32 edge_idx = find_unused_edge(edges, edge_count, current_node);

        if (edge_idx >= 0) {
            /* Found unused edge, follow it */
            edges[edge_idx].used = true;

            /* Determine next node (undirected graph) */
            int64 next_node;
            if (edges[edge_idx].from_node == current_node)
                next_node = edges[edge_idx].to_node;
            else
                next_node = edges[edge_idx].from_node;

            stack[stack_top++] = next_node;
        } else {
            /* No unused edges, add to path and backtrack */
            path[path_pos++] = current_node;
            stack_top--;
        }

        /* Check for interruption */
        if (stack_top % 100 == 0)
            CHECK_FOR_INTERRUPTS();
    }

    *path_length = path_pos;
    pfree(stack);

    return path;
}

/*
 * pdb_is_eulerian
 *
 * Check if graph has an Eulerian circuit (visits every edge exactly once,
 * returning to start).
 *
 * Parameters:
 *   node_ids: Array of node IDs to check (NULL = all nodes) (BIGINT[])
 *
 * Returns:
 *   BOOLEAN - true if Eulerian circuit exists, false otherwise
 *
 * For undirected graphs a circuit needs every vertex to have even degree
 * and the edges to be connected (ignoring isolated vertices).  Only edges
 * with both ends in node_ids count.
 */
Datum
pdb_is_eulerian(PG_FUNCTION_ARGS)
{
    ArrayType *node_array = NULL;
    int64 *node_ids = NULL;
    int32 node_count;
    EulerGraph g;
    int i;
    int ret;
    bool is_eulerian = true;
    int odd_degree_count = 0;

    /* Connect to SPI */
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Get node list */
    if (!PG_ARGISNULL(0)) {
        node_array = PG_GETARG_ARRAYTYPE_P(0);
        node_ids = (int64 *) pdb_array_values(node_array, INT8OID, "node_ids", &node_count);
    } else {
        /* Get all nodes from pdb_nodes */
        int gid = get_current_graph_id();
        StringInfoData nq;
        initStringInfo(&nq);
        appendStringInfoString(&nq,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&nq, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&nq,
            "ORDER BY n.node_id");
        ret = SPI_execute(nq.data, true, 0);
        pfree(nq.data);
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
        PG_RETURN_BOOL(true);  /* Empty graph is Eulerian */
    }

    load_euler_graph(node_ids, node_count, &g);

    for (i = 0; i < g.node_count; i++) {
        if (g.degrees[i] % 2 == 1) {
            odd_degree_count++;
        }
    }

    /* A circuit needs every degree even and the edges in one piece. */
    is_eulerian = (odd_degree_count == 0) && g.edges_connected;

    SPI_finish();

    PG_RETURN_BOOL(is_eulerian);
}

/*
 * pdb_eulerian_path
 *
 * Find an Eulerian path/circuit in the graph using Hierholzer's algorithm.
 *
 * Parameters:
 *   node_ids: Array of node IDs to include (NULL = all nodes) (BIGINT[])
 *
 * Returns:
 *   TABLE (step INTEGER, node_id BIGINT)
 *   - Sequence of vertices forming the Eulerian path
 *   - step is 0-indexed
 *   - Error unless 0 or 2 vertices have odd degree and the edges are
 *     connected (isolated vertices aside).
 *
 * Note: For undirected graphs, treats all edges as bidirectional.  Only
 * edges with both ends in node_ids are walked.
 */
Datum
pdb_eulerian_path(PG_FUNCTION_ARGS)
{
    ArrayType *node_array = NULL;
    int64 *node_ids = NULL;
    int32 node_count;
    EulerGraph g;
    int64 *path;
    int32 path_length;
    int64 start_node;
    int i;
    int ret;
    int odd_degree_count = 0;
    int64 odd_vertex = -1;

    ReturnSetInfo *rsinfo = (ReturnSetInfo *) fcinfo->resultinfo;
    TupleDesc tupdesc;
    Tuplestorestate *tupstore;
    MemoryContext per_query_ctx;
    MemoryContext oldcontext;

    /* Connect to SPI */
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Get node list */
    if (!PG_ARGISNULL(0)) {
        node_array = PG_GETARG_ARRAYTYPE_P(0);
        node_ids = (int64 *) pdb_array_values(node_array, INT8OID, "node_ids", &node_count);
    } else {
        /* Get all nodes from pdb_nodes */
        int gid = get_current_graph_id();
        StringInfoData nq;
        initStringInfo(&nq);
        appendStringInfoString(&nq,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&nq, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&nq,
            "ORDER BY n.node_id");
        ret = SPI_execute(nq.data, true, 0);
        pfree(nq.data);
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

    load_euler_graph(node_ids, node_count, &g);

    /* Count odd-degree vertices and find the one with the lowest id */
    for (i = 0; i < g.node_count; i++) {
        if (g.degrees[i] % 2 == 1) {
            odd_degree_count++;
            if (odd_vertex < 0)
                odd_vertex = g.node_ids[i];
        }
    }

    /* Check if Eulerian path exists */
    if (odd_degree_count != 0 && odd_degree_count != 2) {
        SPI_finish();
        ereport(ERROR,
                (errcode(ERRCODE_DATA_EXCEPTION),
                 errmsg("graph has no Eulerian path - found %d vertices of odd degree", odd_degree_count),
                 errhint("Eulerian path exists only when graph has 0 or 2 vertices of odd degree")));
    }
    if (!g.edges_connected) {
        SPI_finish();
        ereport(ERROR,
                (errcode(ERRCODE_DATA_EXCEPTION),
                 errmsg("graph has no Eulerian path - its edges are not connected"),
                 errhint("An Eulerian path walks every edge in one piece; pass the node_ids of one connected component.")));
    }

    if (g.edge_count == 0) {
        SPI_finish();
        PDB_SRF_RETURN_EMPTY();
    }

    /*
     * Start a path at an odd-degree vertex; a circuit at an end of the
     * first edge, since a node set can hold nodes with no edge.
     */
    if (odd_degree_count == 2)
        start_node = odd_vertex;
    else
        start_node = g.edges[0].from_node;

    /* Find Eulerian path using Hierholzer's algorithm */
    path = hierholzer_algorithm(g.edges, g.edge_count, start_node, &path_length);

    /* Set up return tuple */
    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("set-valued function called in context that cannot accept a set")));

    rsinfo->returnMode = SFRM_Materialize;

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(2);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "step", INT4OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "node_id", INT8OID, -1, 0);

    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    /* Output path in reverse order (Hierholzer produces reversed path) */
    for (i = path_length - 1; i >= 0; i--) {
        Datum values[2];
        bool nulls[2] = {false, false};

        values[0] = Int32GetDatum(path_length - 1 - i);  /* step number */
        values[1] = Int64GetDatum(path[i]);               /* node_id */

        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
    }

    /* Cleanup */
    pfree(path);

    SPI_finish();

    PG_RETURN_VOID();
}
