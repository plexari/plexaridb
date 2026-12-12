/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Cycle Detection in Graphs
 * ==========================
 * Detect cycles and find shortest cycle (girth) in directed and undirected graphs.
 *
 * A cycle is a path that starts and ends at the same vertex. Cycle detection
 * is fundamental in graph theory with applications in:
 * - Deadlock detection in resource allocation
 * - Dependency resolution (circular dependencies)
 * - Circuit analysis in electrical engineering
 * - Financial transaction fraud detection
 *
 * Algorithms:
 * - Directed cycle detection: an iterative coloured DFS (white/gray/black)
 *   over the graph read once in order
 * - Undirected cycle detection: Union-Find (disjoint sets)
 * - Girth computation: BFS from each node, track shortest cycle
 *
 * Complexity:
 * - Cycle detection: O(V + E)
 * - Girth: O(V * (V + E))
 *
 * References:
 * - Cormen et al. (2009): Introduction to Algorithms, Chapter 22
 * - Itai & Rodeh (1978): "Finding a Minimum Circuit in a Graph"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "lib/stringinfo.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "structure.h"
#include "pdb_neighbours.h"

/* Forward declarations */
PG_FUNCTION_INFO_V1(pdb_has_cycle);
PG_FUNCTION_INFO_V1(pdb_graph_girth);

/* Colors for DFS cycle detection */
#define COLOR_WHITE 0
#define COLOR_GRAY  1
#define COLOR_BLACK 2

/*
 * Directed cycle detection over the adjacency read once in order
 * (directed_adjacency.c), by an iterative coloured depth-first walk: a
 * target still on the walk (gray) closes a cycle.  The walk's depth is
 * bounded by memory, not by the C stack, and no neighbour read can be
 * replaced by another while it is being walked.
 */
static bool
directed_has_cycle(const DirectedAdjacency *adj)
{
    int32       n = adj->node_count;
    int32      *color = palloc_extended(Max(n, 1) * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    int32      *call_v = palloc_extended(Max(n, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    int64      *call_pos = palloc_extended(Max(n, 1) * sizeof(int64), MCXT_ALLOC_HUGE);
    bool        found = false;
    int32       root;

    for (root = 0; root < n && !found; root++)
    {
        int32       sp;

        if (color[root] != COLOR_WHITE)
            continue;
        CHECK_FOR_INTERRUPTS();
        sp = 0;
        call_v[0] = root;
        call_pos[0] = adj->out_start[root];
        color[root] = COLOR_GRAY;
        while (sp >= 0)
        {
            int32       v = call_v[sp];

            if (call_pos[sp] < adj->out_start[v + 1])
            {
                int32       w = adj->out_adj[call_pos[sp]++];

                if (color[w] == COLOR_GRAY)
                {
                    found = true;   /* a back edge */
                    break;
                }
                if (color[w] == COLOR_WHITE)
                {
                    color[w] = COLOR_GRAY;
                    sp++;
                    call_v[sp] = w;
                    call_pos[sp] = adj->out_start[w];
                }
                continue;
            }
            color[v] = COLOR_BLACK;
            sp--;
        }
    }
    pfree(color);
    pfree(call_v);
    pfree(call_pos);
    return found;
}

/* The index of id in the ascending array ids, or -1. */
static int32
node_index_sorted(const int64 *ids, int32 count, int64 id)
{
    int32       lo = 0;
    int32       hi = count - 1;

    while (lo <= hi)
    {
        int32       mid = lo + (hi - lo) / 2;

        if (ids[mid] == id)
            return mid;
        if (ids[mid] < id)
            lo = mid + 1;
        else
            hi = mid - 1;
    }
    return -1;
}

/*
 * Union-Find for undirected cycle detection
 */
static int32
uf_find(int32 *parent, int32 x)
{
    while (parent[x] != x) {
        parent[x] = parent[parent[x]];  /* Path compression */
        x = parent[x];
    }
    return x;
}

static bool
uf_union(int32 *parent, int32 *rank, int32 x, int32 y)
{
    int32 rx = uf_find(parent, x);
    int32 ry = uf_find(parent, y);

    if (rx == ry)
        return false;  /* Same set = would create cycle */

    if (rank[rx] < rank[ry]) {
        parent[rx] = ry;
    } else if (rank[rx] > rank[ry]) {
        parent[ry] = rx;
    } else {
        parent[ry] = rx;
        rank[rx]++;
    }
    return true;
}

/*
 * pdb_has_cycle
 *
 * Check if the graph contains a cycle.
 *
 * Parameters:
 *   direction: 'directed' looks for a directed cycle; 'undirected' (the
 *              default) treats every edge as undirected; any other value is
 *              refused (TEXT, either in any letter case)
 *
 * Returns:
 *   BOOLEAN - true if a cycle exists.
 */
Datum
pdb_has_cycle(PG_FUNCTION_ARGS)
{
    text *direction_text = PG_NARGS() > 0 ? PG_GETARG_TEXT_PP(0) : NULL;
    bool directed = false;
    int64 *node_ids;
    int32 node_count;
    int i, ret;
    bool has_cycle = false;

    if (direction_text != NULL) {
        char *dir_str = text_to_cstring(direction_text);
        if (pg_strcasecmp(dir_str, "directed") == 0)
            directed = true;
        else if (pg_strcasecmp(dir_str, "undirected") != 0)
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("direction \"%s\" is not one this function accepts", dir_str),
                     errhint("Pass 'directed' or 'undirected'.")));
        pfree(dir_str);
    }

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    {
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
    }
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "Failed to fetch nodes");

    node_count = SPI_processed;
    if (node_count == 0) {
        SPI_finish();
        PG_RETURN_BOOL(false);
    }

    node_ids = (int64 *) palloc_extended(node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
    }

    if (directed) {
        DirectedAdjacency adj;

        pdb_directed_adjacency_load(&adj);
        has_cycle = directed_has_cycle(&adj);
    } else {
        /* Union-Find for undirected cycle detection: an edge whose ends
         * are already joined closes a cycle, so two edges between the same
         * pair, in either direction, are a cycle, and so is a self-loop. */
        int32 *parent = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
        int32 *rank_arr = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        StringInfoData query;

        for (i = 0; i < node_count; i++)
            parent[i] = i;

        /* Process all edges */
        int gid = get_current_graph_id();
        initStringInfo(&query);
        appendStringInfoString(&query,
            "SELECT e.from_node, e.to_node "
            "FROM pdb_edges e ");
        pdb_scope_join(&query, "e", PDB_SCOPE_EDGE, gid);

        ret = SPI_execute(query.data, true, 0);
        pfree(query.data);

        if (ret == SPI_OK_SELECT) {
            for (i = 0; i < (int) SPI_processed; i++) {
                bool isnull;
                HeapTuple tuple = SPI_tuptable->vals[i];
                int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
                int64 to_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
                int32 from_idx;
                int32 to_idx;

                if ((i & 0xFFFF) == 0)
                    CHECK_FOR_INTERRUPTS();

                /* node_ids is in id order: an index by binary search */
                from_idx = node_index_sorted(node_ids, node_count, from_id);
                to_idx = node_index_sorted(node_ids, node_count, to_id);

                if (from_idx >= 0 && to_idx >= 0) {
                    if (!uf_union(parent, rank_arr, from_idx, to_idx)) {
                        has_cycle = true;
                        break;
                    }
                }
            }
        }

        pfree(parent);
        pfree(rank_arr);
    }

    pfree(node_ids);
    SPI_finish();

    PG_RETURN_BOOL(has_cycle);
}

/*
 * pdb_graph_girth
 *
 * Compute the girth (length of shortest cycle) of the graph.
 *
 * Parameters: none
 *
 * Returns:
 *   INTEGER - The girth, or NULL if acyclic.
 */
Datum
pdb_graph_girth(PG_FUNCTION_ARGS)
{
    int64 *node_ids;
    int32 node_count;
    int32 girth = INT32_MAX;
    PdbNbrSource *src;
    PdbIdIndex *by_id;
    int i, ret;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    {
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
    }
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "Failed to fetch nodes");

    node_count = SPI_processed;
    if (node_count == 0) {
        SPI_finish();
        PG_RETURN_NULL();
    }

    node_ids = (int64 *) palloc_extended(node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
    }

    /* a BFS from every node: read the graph once, undirected */
    src = pdb_nbr_open(PDB_ADJ_BOTH, false, PDB_NBR_WHOLE);
    by_id = pdb_id_index_build(node_ids, node_count);

    /* BFS from each node to find shortest cycle */
    for (i = 0; i < node_count; i++) {
        int32 *dist = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
        int32 *queue = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
        int32 queue_start = 0, queue_end = 0;
        int j;

        /* Initialize distances to -1 */
        for (j = 0; j < node_count; j++)
            dist[j] = -1;

        dist[i] = 0;
        queue[queue_end++] = i;

        while (queue_start < queue_end) {
            int32 u = queue[queue_start++];

            /* Get neighbors */
            int64 *nb = NULL;
            int32 nc = pdb_nbr_get(src, node_ids[u], &nb, NULL);

            for (j = 0; j < nc; j++) {
                int32 v_idx = pdb_id_index_find(by_id, nb[j]);
                CHECK_FOR_INTERRUPTS();

                if (v_idx < 0) continue;

                if (dist[v_idx] == -1) {
                    dist[v_idx] = dist[u] + 1;
                    queue[queue_end++] = v_idx;
                } else if (dist[v_idx] >= dist[u]) {
                    /* Found a cycle: dist[u] + dist[v] + 1 */
                    int32 cycle_len = dist[u] + dist[v_idx] + 1;
                    if (cycle_len < girth)
                        girth = cycle_len;
                }
            }
            if (nb)
                pfree(nb);
        }

        pfree(dist);
        pfree(queue);

        CHECK_FOR_INTERRUPTS();
    }

    pdb_nbr_close(src);
    pdb_id_index_free(by_id);
    pfree(node_ids);
    SPI_finish();

    if (girth == INT32_MAX)
        PG_RETURN_NULL();

    PG_RETURN_INT32(girth);
}
