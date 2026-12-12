/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * A* Search Algorithm
 * ===================
 * Heuristic-guided shortest path search from source to target.
 *
 * A* (Hart, Nilsson, Raphael, 1968) extends Dijkstra's algorithm by
 * incorporating a heuristic estimate of the remaining distance to the goal.
 * This guides the search toward the target, often visiting far fewer nodes
 * than Dijkstra while still guaranteeing optimal paths (with a consistent
 * heuristic, see below).
 *
 * Algorithm:
 * - Maintains open set (priority queue) ordered by f(n) = g(n) + h(n)
 *   where g(n) = actual cost from start, h(n) = heuristic estimate to goal
 * - Expands the most promising node first
 * - Closes a node once it is expanded, which keeps the path optimal only
 *   when the heuristic is consistent: h(u) <= w(u, v) + h(v) on every edge
 *
 * Heuristic:
 * - If a node and the target both have 'x' and 'y' properties in JSONB,
 *   uses the Euclidean distance between them
 * - Otherwise, uses h=0 for that node (Dijkstra's behaviour)
 *
 * Edges are followed in both directions, with a NULL weight counting as 1.0.
 * The Euclidean estimate is consistent when every node has coordinates
 * (or the target has none, which makes h=0 everywhere) and every edge's
 * weight is at least the straight-line distance between its ends.  With a
 * lighter edge, or a node without coordinates beside one with them, the
 * path returned may be longer than the shortest one.
 *
 * Complexity: O((V + E) log V) worst case, but typically much faster than
 * Dijkstra due to heuristic pruning.
 *
 * Use Cases:
 * - GPS navigation and route planning
 * - Game pathfinding (grid, navmesh)
 * - Robotics motion planning
 * - Spatial network analysis
 * - Any goal-directed search in weighted graphs
 *
 * References:
 * - Hart, Nilsson, Raphael (1968): "A Formal Basis for the Heuristic
 *   Determination of Minimum Cost Paths"
 * - Cormen et al. (2009): Introduction to Algorithms, Problem 24-3
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/array.h"
#include "utils/jsonb.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"
#include <float.h>
#include <math.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "pdb_neighbours.h"

/* Forward declarations */
PG_FUNCTION_INFO_V1(pdb_astar_path);
PG_FUNCTION_INFO_V1(pdb_astar_distance);

/* Priority queue node for A* */
typedef struct AStarPQNode {
    int32 node_idx;
    float8 f_score;     /* f(n) = g(n) + h(n) */
} AStarPQNode;

/* Priority queue (min-heap) by f_score */
typedef struct AStarPQ {
    AStarPQNode *nodes;
    int32 *positions;   /* Position of each node in heap */
    int32 size;
    int32 capacity;
} AStarPQ;

/* Node coordinate info for heuristic */
typedef struct NodeCoord {
    int64 node_id;
    float8 x;
    float8 y;
    bool has_coords;
} NodeCoord;

/* SRF state for path results */
typedef struct AStarPathState {
    int64 *path;
    float8 *costs;
    int32 path_len;
} AStarPathState;

/*
 * Create priority queue
 */
static AStarPQ *
astar_pq_create(int32 capacity)
{
    AStarPQ *pq;
    int i;

    pq = (AStarPQ *) palloc(sizeof(AStarPQ));
    pq->nodes = (AStarPQNode *) palloc_extended(capacity * sizeof(AStarPQNode), MCXT_ALLOC_HUGE);
    pq->positions = (int32 *) palloc_extended(capacity * sizeof(int32), MCXT_ALLOC_HUGE);
    pq->size = 0;
    pq->capacity = capacity;

    for (i = 0; i < capacity; i++)
        pq->positions[i] = -1;

    return pq;
}

/*
 * Free priority queue
 */
static void
astar_pq_free(AStarPQ *pq)
{
    pfree(pq->nodes);
    pfree(pq->positions);
    pfree(pq);
}

/*
 * Swap two nodes in priority queue
 */
static void
astar_pq_swap(AStarPQ *pq, int32 i, int32 j)
{
    AStarPQNode temp;

    pq->positions[pq->nodes[i].node_idx] = j;
    pq->positions[pq->nodes[j].node_idx] = i;

    temp = pq->nodes[i];
    pq->nodes[i] = pq->nodes[j];
    pq->nodes[j] = temp;
}

/*
 * Heapify up
 */
static void
astar_pq_heapify_up(AStarPQ *pq, int32 idx)
{
    int32 parent;

    while (idx > 0) {
        parent = (idx - 1) / 2;
        if (pq->nodes[idx].f_score >= pq->nodes[parent].f_score)
            break;
        astar_pq_swap(pq, idx, parent);
        idx = parent;
    }
}

/*
 * Heapify down
 */
static void
astar_pq_heapify_down(AStarPQ *pq, int32 idx)
{
    int32 left, right, smallest;

    while (true) {
        left = 2 * idx + 1;
        right = 2 * idx + 2;
        smallest = idx;

        if (left < pq->size && pq->nodes[left].f_score < pq->nodes[smallest].f_score)
            smallest = left;
        if (right < pq->size && pq->nodes[right].f_score < pq->nodes[smallest].f_score)
            smallest = right;

        if (smallest == idx)
            break;

        astar_pq_swap(pq, idx, smallest);
        idx = smallest;
    }
}

/*
 * Insert or update node in priority queue
 */
static void
astar_pq_insert_or_update(AStarPQ *pq, int32 node_idx, float8 f_score)
{
    int32 pos = pq->positions[node_idx];

    if (pos == -1) {
        pos = pq->size++;
        pq->nodes[pos].node_idx = node_idx;
        pq->nodes[pos].f_score = f_score;
        pq->positions[node_idx] = pos;
        astar_pq_heapify_up(pq, pos);
    }
    else if (f_score < pq->nodes[pos].f_score) {
        pq->nodes[pos].f_score = f_score;
        astar_pq_heapify_up(pq, pos);
    }
}

/*
 * Extract minimum from priority queue
 */
static AStarPQNode
astar_pq_extract_min(AStarPQ *pq)
{
    AStarPQNode min_node;

    if (pq->size == 0)
        elog(ERROR, "Priority queue is empty");

    min_node = pq->nodes[0];
    pq->positions[min_node.node_idx] = -1;

    pq->size--;
    if (pq->size > 0) {
        pq->nodes[0] = pq->nodes[pq->size];
        pq->positions[pq->nodes[0].node_idx] = 0;
        astar_pq_heapify_down(pq, 0);
    }

    return min_node;
}

/*
 * Euclidean distance heuristic
 */
static float8
euclidean_heuristic(NodeCoord *a, NodeCoord *b)
{
    float8 dx, dy;

    if (!a->has_coords || !b->has_coords)
        return 0.0;  /* No coordinates: degenerate to Dijkstra */

    dx = a->x - b->x;
    dy = a->y - b->y;
    return sqrt(dx * dx + dy * dy);
}

/*
 * Load node coordinates from JSONB properties
 */
static NodeCoord *
load_node_coords(const PdbIdIndex *by_id, int64 *node_ids, int32 node_count)
{
    NodeCoord *coords;
    StringInfoData query;
    int ret, i;

    coords = (NodeCoord *) palloc_extended(node_count * sizeof(NodeCoord), MCXT_ALLOC_HUGE);

    for (i = 0; i < node_count; i++) {
        coords[i].node_id = node_ids[i];
        coords[i].x = 0.0;
        coords[i].y = 0.0;
        coords[i].has_coords = false;
    }

    /* Try to load x,y from node properties */
    {
        int gid = get_current_graph_id();
        initStringInfo(&query);
        appendStringInfoString(&query,
            "SELECT n.node_id, "
            "CAST(n.properties->>'x' AS DOUBLE PRECISION), "
            "CAST(n.properties->>'y' AS DOUBLE PRECISION) "
            "FROM pdb_nodes n ");
        pdb_scope_join(&query, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&query,
            "WHERE n.properties->>'x' IS NOT NULL "
            "AND n.properties->>'y' IS NOT NULL");
    }

    ret = SPI_execute(query.data, true, 0);
    pfree(query.data);

    if (ret == SPI_OK_SELECT) {
        int32 j;

        for (i = 0; i < (int) SPI_processed; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            int64 nid = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            float8 x, y;
            CHECK_FOR_INTERRUPTS();

            if (isnull) continue;

            x = DatumGetFloat8(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
            if (isnull) continue;

            y = DatumGetFloat8(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 3, &isnull));
            if (isnull) continue;

            /* Find matching index */
            j = pdb_id_index_find(by_id, nid);
            if (j >= 0) {
                coords[j].x = x;
                coords[j].y = y;
                coords[j].has_coords = true;
            }
        }
    }

    return coords;
}

/*
 * A* search core algorithm
 *
 * Returns true if path found, false otherwise.
 * Sets path_cost to the total cost of the path.
 * Fills parent array for path reconstruction.
 */
static bool
astar_search(PdbNbrSource *src, const PdbIdIndex *by_id,
             int64 *node_ids, int32 node_count,
             int32 source_idx, int32 target_idx,
             NodeCoord *coords, int32 *parent, float8 *g_score,
             float8 *path_cost)
{
    AStarPQ *open_set;
    bool *closed_set;
    int i;
    bool found = false;

    open_set = astar_pq_create(node_count);
    closed_set = (bool *) palloc_extended(node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    /* Initialize */
    for (i = 0; i < node_count; i++) {
        g_score[i] = DBL_MAX;
        parent[i] = -1;
    }

    g_score[source_idx] = 0.0;
    astar_pq_insert_or_update(open_set, source_idx,
        euclidean_heuristic(&coords[source_idx], &coords[target_idx]));

    while (open_set->size > 0) {
        AStarPQNode current = astar_pq_extract_min(open_set);
        int32 u = current.node_idx;
        int64 *neighbors;
        float8 *weights;
        int32 neighbor_count;

        /* Found target */
        if (u == target_idx) {
            *path_cost = g_score[u];
            found = true;
            break;
        }

        /* Skip if already processed */
        if (closed_set[u])
            continue;
        closed_set[u] = true;

        /* Get neighbors: undirected, distinct by (neighbor, weight) */
        neighbor_count = pdb_nbr_get(src, node_ids[u], &neighbors, &weights);

        for (i = 0; i < neighbor_count; i++) {
            int64 neighbor_id = neighbors[i];
            float8 weight = weights[i];
            int32 v_idx;
            float8 tentative_g, h, f;
            CHECK_FOR_INTERRUPTS();

            if (weight < 0.0)
                ereport(ERROR,
                        (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                         errmsg("A* requires non-negative edge weights, got %f", weight)));

            /* Find neighbor index */
            v_idx = pdb_id_index_find(by_id, neighbor_id);

            if (v_idx < 0 || closed_set[v_idx])
                continue;

            tentative_g = g_score[u] + weight;

            if (tentative_g < g_score[v_idx]) {
                g_score[v_idx] = tentative_g;
                parent[v_idx] = u;

                h = euclidean_heuristic(&coords[v_idx], &coords[target_idx]);
                f = tentative_g + h;

                astar_pq_insert_or_update(open_set, v_idx, f);
            }
        }

        if (neighbors)
            pfree(neighbors);
        if (weights)
            pfree(weights);

        CHECK_FOR_INTERRUPTS();
    }

    pfree(closed_set);
    astar_pq_free(open_set);

    return found;
}

/*
 * pdb_astar_path
 *
 * Find shortest path from source to target using A* search.
 *
 * Parameters:
 *   source_id: Source vertex (BIGINT)
 *   target_id: Target vertex (BIGINT)
 *
 * Returns:
 *   SET OF (node_id BIGINT, step INTEGER, cost DOUBLE PRECISION)
 *   Path from source to target with cumulative cost at each step.
 */
Datum
pdb_astar_path(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        int64 source_id = PG_GETARG_INT64(0);
        int64 target_id = PG_GETARG_INT64(1);
        int64 *node_ids;
        int32 node_count;
        int32 source_idx = -1, target_idx = -1;
        NodeCoord *coords;
        int32 *parent;
        float8 *g_score;
        float8 path_cost;
        bool found;
        int i, ret;
        int32 path_len;
        AStarPathState *state;
        PdbNbrSource *src;
        PdbIdIndex *by_id;

        funcctx = SRF_FIRSTCALL_INIT();

        /* Do all SPI work in the current (caller's) memory context */
        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        /* Get all nodes */
        {
            StringInfoData nq;
            int gid = get_current_graph_id();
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
            funcctx->max_calls = 0;
            SRF_RETURN_DONE(funcctx);
        }

        /* node_ids, parent and g_score are read after SPI_finish: in the
         * caller's context, not the connection's, which SPI_finish frees. */
        node_ids = (int64 *) pdb_spi_palloc_huge(node_count * sizeof(int64));
        for (i = 0; i < node_count; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            if (node_ids[i] == source_id) source_idx = i;
            if (node_ids[i] == target_id) target_idx = i;
        }

        if (source_idx < 0)
            ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                            errmsg("source node " INT64_FORMAT " not found", source_id)));
        if (target_idx < 0)
            ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                            errmsg("target node " INT64_FORMAT " not found", target_id)));

        /* Load coordinates for heuristic */
        by_id = pdb_id_index_build(node_ids, node_count);
        coords = load_node_coords(by_id, node_ids, node_count);

        /* Allocate working arrays */
        parent = (int32 *) pdb_spi_palloc_huge(node_count * sizeof(int32));
        g_score = (float8 *) pdb_spi_palloc_huge(node_count * sizeof(float8));

        /* Run A* search: one keyed weighted read per node expanded */
        src = pdb_nbr_open(PDB_ADJ_BOTH, true, PDB_NBR_KEYED);
        found = astar_search(src, by_id, node_ids, node_count, source_idx, target_idx,
                             coords, parent, g_score, &path_cost);
        pdb_nbr_close(src);

        /* coords and by_id are the connection's: freed before SPI_finish frees them. */
        pdb_id_index_free(by_id);
        pfree(coords);
        SPI_finish();

        if (!found) {
            pfree(parent);
            pfree(g_score);
            pfree(node_ids);
            funcctx->max_calls = 0;
            SRF_RETURN_DONE(funcctx);
        }

        /* Reconstruct path - count length first */
        path_len = 0;
        {
            int32 v = target_idx;
            while (v != -1) {
                path_len++;
                v = parent[v];
            }
        }

        /* Now switch to multi_call_memory_ctx for persistent results only */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = (AStarPathState *) palloc(sizeof(AStarPathState));
        state->path = (int64 *) palloc_extended(path_len * sizeof(int64), MCXT_ALLOC_HUGE);
        state->costs = (float8 *) palloc_extended(path_len * sizeof(float8), MCXT_ALLOC_HUGE);
        state->path_len = path_len;

        {
            int32 v = target_idx;
            int32 idx = path_len - 1;
            while (v != -1) {
                state->path[idx] = node_ids[v];
                state->costs[idx] = g_score[v];
                idx--;
                v = parent[v];
            }
        }

        /* Build tuple descriptor */
        tupdesc = CreateTemplateTupleDesc(3);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "step", INT4OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 3, "cost", FLOAT8OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->user_fctx = state;
        funcctx->max_calls = path_len;

        MemoryContextSwitchTo(oldcontext);

        /* Temporary arrays will be freed when per-query context resets */
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        AStarPathState *state = (AStarPathState *) funcctx->user_fctx;

        values[0] = Int64GetDatum(state->path[funcctx->call_cntr]);
        values[1] = Int32GetDatum((int32) funcctx->call_cntr);
        values[2] = Float8GetDatum(state->costs[funcctx->call_cntr]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_astar_distance
 *
 * Find shortest distance from source to target using A* search.
 *
 * Parameters:
 *   source_id: Source vertex (BIGINT)
 *   target_id: Target vertex (BIGINT)
 *
 * Returns:
 *   DOUBLE PRECISION - Shortest distance, or NULL if no path exists.
 */
Datum
pdb_astar_distance(PG_FUNCTION_ARGS)
{
    int64 source_id = PG_GETARG_INT64(0);
    int64 target_id = PG_GETARG_INT64(1);
    int64 *node_ids;
    int32 node_count;
    int32 source_idx = -1, target_idx = -1;
    NodeCoord *coords;
    int32 *parent;
    float8 *g_score;
    float8 path_cost;
    bool found;
    int i, ret;
    bool need_spi_finish = false;
    int spi_result;
    PdbNbrSource *src;
    PdbIdIndex *by_id;

    spi_result = SPI_connect();
    if (spi_result == SPI_OK_CONNECT) {
        need_spi_finish = true;
    } else if (spi_result != SPI_ERROR_CONNECT) {
        elog(ERROR, "SPI_connect failed with code %d", spi_result);
    }

    /* Get all nodes */
    {
        StringInfoData nq;
        int gid = get_current_graph_id();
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
        if (need_spi_finish) SPI_finish();
        PG_RETURN_NULL();
    }

    node_ids = (int64 *) palloc_extended(node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
        if (node_ids[i] == source_id) source_idx = i;
        if (node_ids[i] == target_id) target_idx = i;
    }

    if (source_idx < 0)
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                        errmsg("source node " INT64_FORMAT " not found", source_id)));
    if (target_idx < 0)
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                        errmsg("target node " INT64_FORMAT " not found", target_id)));

    /* Load coordinates for heuristic */
    by_id = pdb_id_index_build(node_ids, node_count);
    coords = load_node_coords(by_id, node_ids, node_count);

    /* Allocate working arrays */
    parent = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    g_score = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);

    /* Run A* search: one keyed weighted read per node expanded */
    src = pdb_nbr_open(PDB_ADJ_BOTH, true, PDB_NBR_KEYED);
    found = astar_search(src, by_id, node_ids, node_count, source_idx, target_idx,
                         coords, parent, g_score, &path_cost);
    pdb_nbr_close(src);

    /* Cleanup */
    pdb_id_index_free(by_id);
    pfree(parent);
    pfree(g_score);
    pfree(coords);
    pfree(node_ids);

    if (need_spi_finish) SPI_finish();

    if (!found)
        PG_RETURN_NULL();

    PG_RETURN_FLOAT8(path_cost);
}
