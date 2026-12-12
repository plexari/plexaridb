/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Minimum Spanning Tree (MST) - Kruskal's Algorithm
 * ==================================================
 * Finds the minimum cost subset of edges that connects all vertices.
 *
 * A spanning tree of a graph is a subgraph that includes all vertices and
 * is a tree (connected and acyclic). The Minimum Spanning Tree (MST) is the
 * spanning tree with minimum total edge weight.
 *
 * Kruskal's Algorithm:
 *   1. Sort all edges by weight (ascending)
 *   2. Initialize Union-Find structure for cycle detection
 *   3. For each edge in sorted order:
 *      - If adding edge doesn't create cycle (endpoints in different components):
 *        * Add edge to MST
 *        * Union the components
 *   4. Stop once V-1 edges are collected (tree with V vertices has V-1 edges)
 *
 * Union-Find (Disjoint Set):
 *   - Efficiently tracks which vertices are in the same connected component
 *   - find(x): Find the root/representative of x's component
 *   - union(x,y): Merge the components containing x and y
 *   - Path compression + union by rank → nearly O(1) amortized operations
 *
 * Properties:
 *   - MST is unique if all edge weights are distinct
 *   - May have multiple MSTs if edges have equal weights
 *   - Works on undirected weighted graphs
 *   - For disconnected graphs, produces minimum spanning forest (MST for each component)
 *   - Greedy algorithm (locally optimal choices lead to global optimum)
 *
 * Applications:
 *   1. Network Design: Minimize cable/pipe length connecting all nodes
 *   2. Clustering: Hierarchical single-linkage clustering
 *   3. Circuit Design: Minimize wire length in VLSI
 *   4. Transportation: Build minimal road network connecting cities
 *   5. Image Segmentation: Cluster similar pixels
 *   6. Approximation Algorithms: TSP approximation, Steiner tree
 *   7. Network Reliability: Identify critical connections
 *
 * Real-World Examples:
 *   - Telecommunication networks: Minimize fiber optic cable
 *   - Water/gas distribution: Minimize pipeline length
 *   - Electrical grids: Minimize power line installation cost
 *   - Road networks: Build essential road connections
 *   - Computer networks: Minimize network infrastructure cost
 *
 * Comparison with Other Algorithms:
 *   - Kruskal's: Best for sparse graphs, requires sorting edges
 *   - Prim's: Best for dense graphs, grows tree from single vertex
 *   - Borůvka's: Good for parallel implementation
 *   - All produce same MST (or equivalent if multiple MSTs exist)
 *
 * Complexity:
 *   - Time: O(E log E) for sorting + O(E α(V)) for Union-Find ≈ O(E log E)
 *   - Space: O(V) for Union-Find structure
 *   - α(V) is inverse Ackermann function, effectively constant
 *
 * MST Theorems:
 *   - Cut Property: Minimum weight edge crossing any cut is in some MST
 *   - Cycle Property: Maximum weight edge in any cycle is not in MST
 *   - Uniqueness: MST is unique iff all edge weights are distinct
 *
 * References:
 *   - Kruskal (1956): "On the shortest spanning subtree of a graph"
 *   - Cormen et al. (2009): "Introduction to Algorithms" (CLRS)
 *   - Tarjan (1975): "Efficiency of a good but not linear set union algorithm"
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
#include <stdlib.h>
#include <limits.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "pdb_args.h"

/* Forward declarations */
PG_FUNCTION_INFO_V1(pdb_minimum_spanning_tree);
PG_FUNCTION_INFO_V1(pdb_mst_total_weight);

/* Edge structure for sorting */
typedef struct {
    int64 from_node;
    int64 to_node;
    float8 weight;
} Edge;

/* Union-Find structure */
typedef struct {
    int32 *parent;   /* Parent pointer */
    int32 *rank;     /* Rank for union by rank */
    int32 size;      /* Number of elements */
} UnionFind;

/* Edge comparison function for qsort */
static int
edge_compare(const void *a, const void *b)
{
    const Edge *ea = (const Edge *)a;
    const Edge *eb = (const Edge *)b;

    if (ea->weight < eb->weight) return -1;
    if (ea->weight > eb->weight) return 1;

    /* Tie-breaker: use node IDs for deterministic ordering */
    if (ea->from_node < eb->from_node) return -1;
    if (ea->from_node > eb->from_node) return 1;
    if (ea->to_node < eb->to_node) return -1;
    if (ea->to_node > eb->to_node) return 1;

    return 0;
}

/* Initialize Union-Find structure */
static UnionFind *
uf_init(int32 size)
{
    UnionFind *uf = (UnionFind *) palloc(sizeof(UnionFind));
    int i;

    uf->size = size;
    uf->parent = (int32 *) palloc_extended(size * sizeof(int32), MCXT_ALLOC_HUGE);
    uf->rank = (int32 *) palloc_extended(size * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    for (i = 0; i < size; i++)
        uf->parent[i] = i;  /* Each element is its own parent initially */

    return uf;
}

/* Find with path compression */
static int32
uf_find(UnionFind *uf, int32 x)
{
    if (uf->parent[x] != x)
        uf->parent[x] = uf_find(uf, uf->parent[x]);  /* Path compression */
    return uf->parent[x];
}

/* Union by rank */
static void
uf_union(UnionFind *uf, int32 x, int32 y)
{
    int32 root_x = uf_find(uf, x);
    int32 root_y = uf_find(uf, y);

    if (root_x == root_y)
        return;  /* Already in same set */

    /* Union by rank */
    if (uf->rank[root_x] < uf->rank[root_y]) {
        uf->parent[root_x] = root_y;
    } else if (uf->rank[root_x] > uf->rank[root_y]) {
        uf->parent[root_y] = root_x;
    } else {
        uf->parent[root_y] = root_x;
        uf->rank[root_x]++;
    }
}

/* Free Union-Find structure */
static void
uf_free(UnionFind *uf)
{
    pfree(uf->parent);
    pfree(uf->rank);
    pfree(uf);
}

/*
 * pdb_minimum_spanning_tree
 *
 * Find minimum spanning tree using Kruskal's algorithm.
 *
 * Parameters:
 *   node_ids: Array of node IDs to include (NULL = all nodes) (BIGINT[])
 *   direction: 'both' (default), 'outgoing', or 'incoming' (TEXT)
 *     Note: MST is typically for undirected graphs, use 'both' for undirected
 *
 * Returns:
 *   TABLE (from_node BIGINT, to_node BIGINT, weight REAL)
 *   - Edges in the minimum spanning tree
 *   - Total V-1 edges for connected graph with V vertices
 */
Datum
pdb_minimum_spanning_tree(PG_FUNCTION_ARGS)
{
    ArrayType *node_array = NULL;
    int64 *node_ids = NULL;
    int32 node_count;
    text *direction_text;
    char *direction = "both";
    bool outgoing = true;
    bool incoming = true;

    Edge *edges = NULL;
    int32 edge_count = 0;
    int32 edge_capacity = 1024;
    UnionFind *uf;
    Edge *mst_edges;
    int32 mst_count = 0;
    int i;
    StringInfoData query;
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
        if (ARR_ELEMTYPE(node_array) != INT8OID || ARR_HASNULL(node_array))
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("node_ids must be a bigint array without NULLs")));
        node_ids = (int64 *) pdb_array_values(node_array, INT8OID, "node_ids", &node_count);
    } else {
        /* Get all nodes from pdb_nodes */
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

    /* Get direction */
    if (!PG_ARGISNULL(1)) {
        direction_text = PG_GETARG_TEXT_PP(1);
        direction = pdb_direction_text(direction_text, PDB_DIRECTION_WORDS_LONG);

        if (strcmp(direction, "outgoing") == 0) {
            outgoing = true;
            incoming = false;
        } else if (strcmp(direction, "incoming") == 0) {
            outgoing = false;
            incoming = true;
        } else if (strcmp(direction, "both") != 0) {
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("direction must be 'both', 'outgoing', or 'incoming'")));
        }
    }

    /* Fetch all edges */
    {
        int gid = get_current_graph_id();
        initStringInfo(&query);
        if (outgoing && incoming) {
            /* For undirected (both), ensure each edge appears once with from_node < to_node */
            appendStringInfoString(&query,
                "SELECT LEAST(e.from_node, e.to_node) AS from_node, "
                "       GREATEST(e.from_node, e.to_node) AS to_node, "
                "       e.weight "
                "FROM pdb_edges e ");
            pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
            appendStringInfoString(&query,
                "GROUP BY LEAST(e.from_node, e.to_node), GREATEST(e.from_node, e.to_node), e.weight");
        } else if (outgoing) {
            appendStringInfoString(&query,
                "SELECT e.from_node, e.to_node, e.weight FROM pdb_edges e ");
            pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
        } else {
            appendStringInfoString(&query,
                "SELECT e.to_node AS from_node, e.from_node AS to_node, e.weight FROM pdb_edges e ");
            pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);
        }
    }

    ret = SPI_execute(query.data, true, 0);
    pfree(query.data);

    if (ret != SPI_OK_SELECT)
        elog(ERROR, "Failed to fetch edges");

    /* Allocate edge array */
    edges = (Edge *) palloc_extended(edge_capacity * sizeof(Edge), MCXT_ALLOC_HUGE);

    /* Copy edges, filtering for the requested node set */
    for (i = 0; i < SPI_processed; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
        int64 to_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
        float8 weight = DatumGetFloat4(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 3, &isnull));

        /* Check if both nodes are in the requested node set */
        bool from_in_set = false, to_in_set = false;
        int j;
        CHECK_FOR_INTERRUPTS();
        for (j = 0; j < node_count; j++) {
            if (node_ids[j] == from_id) from_in_set = true;
            if (node_ids[j] == to_id) to_in_set = true;
        }

        if (from_in_set && to_in_set) {
            if (edge_count >= edge_capacity) {
                if (edge_capacity > INT_MAX / 2)
                    ereport(ERROR,
                            (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                             errmsg("MST edge set too large")));
                edge_capacity *= 2;
                edges = (Edge *) repalloc_huge(edges, edge_capacity * sizeof(Edge));
            }
            edges[edge_count].from_node = from_id;
            edges[edge_count].to_node = to_id;
            edges[edge_count].weight = weight;
            edge_count++;
        }
    }

    if (edge_count == 0) {
        pfree(edges);
        SPI_finish();
        PDB_SRF_RETURN_EMPTY();
    }

    /* Sort edges by weight (Kruskal's algorithm step 1) */
    qsort(edges, edge_count, sizeof(Edge), edge_compare);

    /* Initialize Union-Find */
    uf = uf_init(node_count);

    /* Allocate MST edge array */
    mst_edges = (Edge *) palloc_extended((node_count - 1) * sizeof(Edge), MCXT_ALLOC_HUGE);

    /* Kruskal's algorithm: add edges that don't create cycles */
    for (i = 0; i < edge_count && mst_count < node_count - 1; i++) {
        /* Find node indices */
        int32 from_idx = -1, to_idx = -1;
        int j;
        for (j = 0; j < node_count; j++) {
            if (node_ids[j] == edges[i].from_node) from_idx = j;
            if (node_ids[j] == edges[i].to_node) to_idx = j;
        }

        if (from_idx < 0 || to_idx < 0)
            continue;

        /* Check if adding this edge creates a cycle */
        if (uf_find(uf, from_idx) != uf_find(uf, to_idx)) {
            /* Different components, add edge to MST */
            mst_edges[mst_count++] = edges[i];
            uf_union(uf, from_idx, to_idx);
        }

        /* Allow interruption for large graphs */
        if (i % 1000 == 0)
            CHECK_FOR_INTERRUPTS();
    }

    /* Set up return tuple */
    if (rsinfo == NULL || !IsA(rsinfo, ReturnSetInfo))
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                 errmsg("set-valued function called in context that cannot accept a set")));

    rsinfo->returnMode = SFRM_Materialize;

    per_query_ctx = rsinfo->econtext->ecxt_per_query_memory;
    oldcontext = MemoryContextSwitchTo(per_query_ctx);

    tupdesc = CreateTemplateTupleDesc(3);
    TupleDescInitEntry(tupdesc, (AttrNumber) 1, "from_node", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "to_node", INT8OID, -1, 0);
    TupleDescInitEntry(tupdesc, (AttrNumber) 3, "weight", FLOAT4OID, -1, 0);

    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    /* Output MST edges */
    for (i = 0; i < mst_count; i++) {
        Datum values[3];
        bool nulls[3] = {false, false, false};

        values[0] = Int64GetDatum(mst_edges[i].from_node);
        values[1] = Int64GetDatum(mst_edges[i].to_node);
        values[2] = Float4GetDatum((float4)mst_edges[i].weight);

        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
    }

    /* Cleanup */
    pfree(edges);
    pfree(mst_edges);
    uf_free(uf);

    SPI_finish();

    PG_RETURN_VOID();
}

/*
 * pdb_mst_total_weight
 *
 * Compute total weight of minimum spanning tree.
 *
 * Parameters:
 *   node_ids: Array of node IDs to include (NULL = all nodes) (BIGINT[])
 *   direction: 'both' (default), 'outgoing', or 'incoming' (TEXT)
 *
 * Returns:
 *   REAL - Total weight of MST edges
 */
Datum
pdb_mst_total_weight(PG_FUNCTION_ARGS)
{
    ArrayType *node_array = NULL;
    int64 *node_ids = NULL;
    int32 node_count;
    text *direction_text;
    char *direction = "both";

    float8 total_weight = 0.0;
    int ret;
    int i;
    StringInfoData query;

    /* Connect to SPI */
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    /* Get node list */
    if (!PG_ARGISNULL(0)) {
        node_array = PG_GETARG_ARRAYTYPE_P(0);
        if (ARR_ELEMTYPE(node_array) != INT8OID || ARR_HASNULL(node_array))
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("node_ids must be a bigint array without NULLs")));
        node_ids = (int64 *) pdb_array_values(node_array, INT8OID, "node_ids", &node_count);
    } else {
        /* Get all nodes from pdb_nodes */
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
        PG_RETURN_FLOAT4(0.0);
    }

    /* Get direction */
    if (!PG_ARGISNULL(1)) {
        direction_text = PG_GETARG_TEXT_PP(1);
        direction = pdb_direction_text(direction_text, PDB_DIRECTION_WORDS_LONG);
    }

    /* Build query to sum MST edge weights */
    initStringInfo(&query);
    appendStringInfo(&query, "SELECT SUM(weight) FROM pdb_minimum_spanning_tree(");

    if (PG_ARGISNULL(0)) {
        appendStringInfo(&query, "NULL");
    } else {
        /* Build array literal */
        appendStringInfo(&query, "ARRAY[");
        for (i = 0; i < node_count; i++) {
            if (i > 0) appendStringInfo(&query, ",");
            appendStringInfo(&query, INT64_FORMAT, node_ids[i]);
        }
        appendStringInfo(&query, "]::bigint[]");
    }

    {
        /* This function does not check direction itself;
         * pdb_minimum_spanning_tree refuses anything but both, outgoing
         * or incoming.  The literal is quoted all the same. */
        char *q = quote_literal_cstr(direction);
        appendStringInfo(&query, ", %s)", q);
        pfree(q);
    }

    ret = SPI_execute(query.data, true, 0);
    pfree(query.data);

    if (ret != SPI_OK_SELECT)
        elog(ERROR, "Failed to compute MST total weight");

    if (SPI_processed > 0) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[0];
        Datum sum_datum = SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull);

        if (!isnull)
            total_weight = DatumGetFloat4(sum_datum);
    }

    SPI_finish();

    PG_RETURN_FLOAT4((float4)total_weight);
}
