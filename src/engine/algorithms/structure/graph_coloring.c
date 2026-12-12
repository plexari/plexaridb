/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Coloring (Greedy Algorithm)
 * ==================================
 * Assign colors to vertices such that no adjacent vertices share the same color.
 *
 * A vertex coloring assigns colors (represented as integers) to vertices such
 * that no two adjacent vertices have the same color. The minimum number of
 * colors needed is called the chromatic number χ(G).
 *
 * Graph Coloring is NP-complete in general, but several polynomial-time
 * approximation algorithms exist. This file implements the greedy
 * coloring algorithm.
 *
 * Greedy Coloring Algorithm:
 *   1. Order vertices (by degree, lexicographically, or randomly)
 *   2. For each vertex in order:
 *      - Find the smallest color not used by neighbors
 *      - Assign that color to the vertex
 *   3. Returns a valid coloring (not necessarily optimal)
 *
 * Chromatic Number for Special Graphs:
 *   - Empty graph: χ(G) = 1
 *   - Complete graph K(n): χ(G) = n
 *   - Bipartite graph: χ(G) = 2
 *   - Cycle C(n): χ(G) = 2 if n even, 3 if n odd
 *   - Tree: χ(G) = 2
 *   - Planar graph: χ(G) ≤ 4 (Four Color Theorem)
 *
 * Welsh-Powell Algorithm (Greedy with Degree Ordering):
 *   1. Sort vertices by decreasing degree
 *   2. Color vertices in this order using greedy approach
 *   3. Often produces better results than arbitrary ordering
 *
 * Applications:
 *   1. Scheduling: Assign time slots avoiding conflicts
 *   2. Register Allocation: Compiler optimization
 *   3. Frequency Assignment: Wireless networks, cell towers
 *   4. Map Coloring: Geographical maps (4-color theorem)
 *   5. Sudoku: 9-coloring with constraints
 *   6. Exam Scheduling: Avoid students with conflicting exams
 *   7. Data Compression: Pattern matching
 *   8. Parallel Processing: Task assignment to processors
 *
 * Real-World Examples:
 *   - Course scheduling: Assign exam times so no student has conflicts
 *   - Cell tower frequencies: Assign frequencies avoiding interference
 *   - Register allocation: Assign CPU registers to program variables
 *   - Sports scheduling: Schedule games avoiding conflicts
 *   - Bandwidth allocation: Assign channels in wireless networks
 *
 * Four Color Theorem:
 *   - Every planar graph can be colored with at most 4 colors
 *   - Proved by Appel & Haken (1976) using computer assistance
 *   - One of the most famous theorems in mathematics
 *
 * Bounds on Chromatic Number:
 *   - χ(G) ≥ ω(G) (clique number - size of largest clique)
 *   - χ(G) ≤ Δ(G) + 1 (maximum degree + 1), the bound greedy coloring meets
 *   - χ(G) ≤ Δ(G) unless G is a complete graph or an odd cycle (Brooks'
 *     theorem, for a connected graph)
 *
 * Complexity:
 *   - Greedy coloring here: O(V log V) for the degree sort, plus
 *     O(V * Δ(G) + E) for the coloring
 *   - Finding optimal coloring: NP-complete
 *   - Approximation ratio: Greedy can use up to Δ(G) + 1 colors
 *
 * References:
 *   - Welsh & Powell (1967): "An upper bound for the chromatic number"
 *   - Appel & Haken (1976): "Every planar map is four colorable"
 *   - Brooks (1941): "On colouring the nodes of a network"
 *   - Kempe (1879): First attempted proof of four color theorem
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/array.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include "lib/stringinfo.h"

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */
#include <string.h>
#include "pdb_args.h"
#include "pdb_neighbours.h"

/* Forward declarations */
PG_FUNCTION_INFO_V1(pdb_graph_coloring);
PG_FUNCTION_INFO_V1(pdb_chromatic_number);

/* Node with degree for sorting */
typedef struct {
    int64 node_id;
    int32 degree;
} NodeDegree;

/*
 * The distinct neighbours of a node in either direction, from the store
 * when the caller has a view of it, otherwise from the SQL neighbour source.
 */
static int64 *
get_neighbors_undirected(GraphView *gv, PdbNbrSource *src, int64 node_id, int32 *neighbor_count)
{
    int64 *neighbors = NULL;

    /* Read from the store when the caller has a view of it (the default
     * view, or a restricted caller's masked view); otherwise through SQL. */
    {
    if (gv != NULL)
    {
        int32 nc = 0;
        int64 *nb = graphview_get_distinct_neighbors(gv, node_id, &nc);
        if (nb && nc > 0)
        {
            neighbors = (int64 *) palloc_extended(nc * sizeof(int64), MCXT_ALLOC_HUGE);
            memcpy(neighbors, nb, nc * sizeof(int64));
            *neighbor_count = nc;
            return neighbors;
        }
        *neighbor_count = 0;
        return NULL;
    }
    }  /* end GraphView gv scope */

    /* the SQL path: the graph read once, every list from memory */
    *neighbor_count = pdb_nbr_get(src, node_id, &neighbors, NULL);
    return neighbors;
}

/*
 * Compute degree for each node
 */
static void
compute_node_degrees(GraphView *gv, PdbNbrSource *src, int64 *node_ids, int32 node_count, int32 *degrees)
{
    int i;

    for (i = 0; i < node_count; i++) {
        int32 neighbor_count;
        int64 *neighbors = get_neighbors_undirected(gv, src, node_ids[i], &neighbor_count);
        CHECK_FOR_INTERRUPTS();
        degrees[i] = neighbor_count;
        if (neighbors)
            pfree(neighbors);
    }
}

/*
 * Comparison function for qsort (descending order by degree)
 */
static int
compare_node_degree_desc(const void *a, const void *b)
{
    const NodeDegree *na = (const NodeDegree *) a;
    const NodeDegree *nb = (const NodeDegree *) b;

    /* Sort by degree descending, then by node_id ascending for stability */
    if (na->degree != nb->degree)
        return nb->degree - na->degree;
    return (na->node_id > nb->node_id) - (na->node_id < nb->node_id);
}

/*
 * Greedy graph coloring algorithm (Welsh-Powell with degree ordering)
 */
static void
greedy_coloring(GraphView *gv, PdbNbrSource *src, int64 *node_ids, int32 node_count, int32 *colors)
{
    PdbIdIndex *by_id;
    NodeDegree *node_degrees;
    int32 *degrees;
    bool *used_colors;
    int i, j;
    int max_degree = 0;

    /* Compute degrees */
    degrees = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    compute_node_degrees(gv, src, node_ids, node_count, degrees);
    by_id = pdb_id_index_build(node_ids, node_count);

    /* Create array of nodes with degrees */
    node_degrees = (NodeDegree *) palloc_extended(node_count * sizeof(NodeDegree), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++) {
        node_degrees[i].node_id = node_ids[i];
        node_degrees[i].degree = degrees[i];
        if (degrees[i] > max_degree)
            max_degree = degrees[i];
    }

    /* Sort by degree (descending) - Welsh-Powell ordering */
    qsort(node_degrees, node_count, sizeof(NodeDegree), compare_node_degree_desc);

    /* Allocate array to track used colors */
    used_colors = (bool *) palloc_extended((max_degree + 2) * sizeof(bool), MCXT_ALLOC_HUGE);

    /* Initialize all colors to -1 (uncolored) */
    for (i = 0; i < node_count; i++)
        colors[i] = -1;

    /* Color vertices in degree order */
    for (i = 0; i < node_count; i++) {
        int64 current_node = node_degrees[i].node_id;
        int32 current_idx;

        /* Find index in original array */
        current_idx = pdb_id_index_find(by_id, current_node);

        if (current_idx < 0)
            continue;

        /* Reset used colors */
        for (j = 0; j <= max_degree + 1; j++)
            used_colors[j] = false;

        /* Mark colors used by neighbors */
        int32 neighbor_count;
        int64 *neighbors = get_neighbors_undirected(gv, src, current_node, &neighbor_count);

        for (j = 0; j < neighbor_count; j++) {
            /*
             * Find neighbor's color.  Only a node's first index is ever
             * coloured, so the first index is the one to read.
             */
            int32 k;
            CHECK_FOR_INTERRUPTS();
            k = pdb_id_index_find(by_id, neighbors[j]);
            if (k >= 0 && colors[k] >= 0)
                used_colors[colors[k]] = true;
        }

        /* Find smallest unused color */
        int32 color;
        for (color = 0; color <= max_degree + 1; color++) {
            if (!used_colors[color]) {
                colors[current_idx] = color;
                break;
            }
        }

        if (neighbors)
            pfree(neighbors);

        /* Allow interruption for large graphs */
        if (i % 100 == 0)
            CHECK_FOR_INTERRUPTS();
    }

    /* Cleanup */
    pdb_id_index_free(by_id);
    pfree(node_degrees);
    pfree(degrees);
    pfree(used_colors);
}

/*
 * pdb_graph_coloring
 *
 * Assign colors to vertices using greedy algorithm (Welsh-Powell).
 *
 * Parameters:
 *   node_ids: Array of node IDs to color (NULL = all nodes) (BIGINT[])
 *
 * Returns:
 *   TABLE (node_id BIGINT, color INTEGER)
 *   - color is 0-indexed (0 = first color, 1 = second color, etc.)
 *   - Adjacent vertices will have different colors
 *   - Not guaranteed to use minimum number of colors (NP-complete)
 */
Datum
pdb_graph_coloring(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads (the node list, pdb_adjacency_load) */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    GraphView *gv;
    ArrayType *node_array = NULL;
    int64 *node_ids = NULL;
    int32 node_count;
    int32 *colors;
    PdbNbrSource *src;
    int i;
    int ret;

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

    /* Allocate colors array */
    colors = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

    /* Perform greedy coloring */
    /* the view the neighbours are read through: the default view, or for
     * a caller row security restricts the masked view of what its
     * policies admit; NULL reads through SQL */
    gv = graphview_default();
    if (gv == NULL)
        gv = algo_view_under_row_security("graph_coloring", reads, lengthof(reads));
    src = pdb_nbr_open(PDB_ADJ_BOTH, false, PDB_NBR_WHOLE);
    greedy_coloring(gv, src, node_ids, node_count, colors);
    pdb_nbr_close(src);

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
    TupleDescInitEntry(tupdesc, (AttrNumber) 2, "color", INT4OID, -1, 0);

    rsinfo->setDesc = tupdesc;
    tupstore = tuplestore_begin_heap((rsinfo->allowedModes & SFRM_Materialize_Random) != 0, false, work_mem);
    rsinfo->setResult = tupstore;

    MemoryContextSwitchTo(oldcontext);

    /* Output results */
    for (i = 0; i < node_count; i++) {
        Datum values[2];
        bool nulls[2] = {false, false};

        values[0] = Int64GetDatum(node_ids[i]);
        values[1] = Int32GetDatum(colors[i]);

        tuplestore_putvalues(tupstore, tupdesc, values, nulls);
    }

    /* Cleanup */
    pfree(colors);

    SPI_finish();

    PG_RETURN_VOID();
}

/*
 * pdb_chromatic_number
 *
 * Estimate chromatic number (minimum colors needed) using greedy algorithm.
 *
 * Parameters:
 *   node_ids: Array of node IDs to consider (NULL = all nodes) (BIGINT[])
 *
 * Returns:
 *   INTEGER - Estimated chromatic number (upper bound)
 *
 * Note: Uses greedy algorithm, so result is an upper bound on true chromatic
 * number. Finding exact chromatic number is NP-complete.
 */
Datum
pdb_chromatic_number(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads (the node list, pdb_adjacency_load) */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    GraphView *gv;
    ArrayType *node_array = NULL;
    int64 *node_ids = NULL;
    int32 node_count;
    int32 *colors;
    PdbNbrSource *src;
    int32 max_color = 0;
    int i;
    int ret;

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
        PG_RETURN_INT32(0);  /* Empty graph has chromatic number 0 */
    }

    /* Allocate colors array */
    colors = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

    /* Perform greedy coloring */
    /* the view the neighbours are read through: the default view, or for
     * a caller row security restricts the masked view of what its
     * policies admit; NULL reads through SQL */
    gv = graphview_default();
    if (gv == NULL)
        gv = algo_view_under_row_security("chromatic_number", reads, lengthof(reads));
    src = pdb_nbr_open(PDB_ADJ_BOTH, false, PDB_NBR_WHOLE);
    greedy_coloring(gv, src, node_ids, node_count, colors);
    pdb_nbr_close(src);

    /* Find maximum color used */
    for (i = 0; i < node_count; i++) {
        if (colors[i] > max_color)
            max_color = colors[i];
    }

    /* Cleanup */
    pfree(colors);

    SPI_finish();

    /* Return number of colors (max_color is 0-indexed, so add 1) */
    PG_RETURN_INT32(max_color + 1);
}
