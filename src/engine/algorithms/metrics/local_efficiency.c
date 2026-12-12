/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Local Efficiency
 * ================
 * Measure how well information propagates in each node's local neighborhood.
 *
 * Local efficiency of node i = global efficiency of the subgraph induced
 * by i's neighbors (excluding i itself).
 *
 * E_local(i) = (1 / (k_i * (k_i - 1))) * sum_{j,h in N(i)} 1/d(j,h)
 * where N(i) is the set of neighbors of i, k_i = |N(i)|,
 * and d(j,h) is the shortest path between j and h in the subgraph.
 *
 * Also provides:
 * - Average local efficiency: mean of all nodes' local efficiency
 * - Node vulnerability: how much global efficiency drops when node is removed
 *
 * Use Cases:
 * - Measuring fault tolerance (high local efficiency = robust to single-node failure)
 * - Small-world network characterization
 * - Identifying nodes critical for local communication
 *
 * References:
 * - Latora & Marchiori (2001): "Efficient Behavior of Small-World Networks"
 * - Latora & Marchiori (2003): "Economic small-world behavior in weighted networks"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/hsearch.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <string.h>
#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

typedef struct LocalEffNodeIndex
{
    int64 node_id;
    int32 array_index;
} LocalEffNodeIndex;

PG_FUNCTION_INFO_V1(pdb_local_efficiency);
PG_FUNCTION_INFO_V1(pdb_avg_local_efficiency);
PG_FUNCTION_INFO_V1(pdb_node_vulnerability);

typedef struct {
    int64  *node_ids;
    float8 *values;
    int     count;
    int     call_idx;
} NodeValueState;

/*
 * Breadth-first search (BFS) distance between two nodes in a subgraph.
 * adj is n*n adjacency matrix, subgraph_mask marks which nodes are in the subgraph.
 * Returns -1 if no path.
 */
static int
bfs_distance(bool *adj, int n, bool *subgraph_mask, int src, int dst)
{
    int *dist;
    int *queue;
    int front, back, i;

    if (src == dst) return 0;

    dist = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
    queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);

    for (i = 0; i < n; i++)
        dist[i] = -1;

    dist[src] = 0;
    queue[0] = src;
    front = 0;
    back = 1;

    while (front < back) {
        int u = queue[front++];
        CHECK_FOR_INTERRUPTS();
        if (u == dst) {
            int d = dist[u];
            pfree(dist);
            pfree(queue);
            return d;
        }
        for (i = 0; i < n; i++) {
            if (subgraph_mask[i] && dist[i] == -1 && adj[u * n + i]) {
                dist[i] = dist[u] + 1;
                queue[back++] = i;
            }
        }
    }

    pfree(dist);
    pfree(queue);
    return -1;
}

/*
 * Compute local efficiency for a single node given the full adjacency matrix.
 */
static float8
compute_local_eff(bool *adj, int n, int node_idx)
{
    bool *neighbors_mask;
    int *neighbors;
    int k = 0;
    int i, j;
    float8 sum_inv_dist = 0.0;

    neighbors_mask = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    neighbors = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);

    /* Find neighbors */
    for (i = 0; i < n; i++) {
        if (i != node_idx && adj[node_idx * n + i]) {
            neighbors_mask[i] = true;
            neighbors[k++] = i;
        }
    }

    if (k < 2) {
        pfree(neighbors_mask);
        pfree(neighbors);
        return 0.0;
    }

    /* Compute efficiency of neighbor subgraph */
    for (i = 0; i < k; i++) {
        for (j = i + 1; j < k; j++) {
            int d = bfs_distance(adj, n, neighbors_mask, neighbors[i], neighbors[j]);
            CHECK_FOR_INTERRUPTS();
            if (d > 0)
                sum_inv_dist += 2.0 / d; /* Count both directions */
        }
    }

    pfree(neighbors_mask);
    pfree(neighbors);

    return sum_inv_dist / ((float8)k * (k - 1));
}

/*
 * Load graph into adjacency matrix.
 */
static void
load_graph_adj(MemoryContext caller_ctx, int64 **out_node_ids, bool **out_adj, int *out_n)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
    int n, i;
    int gid = get_current_graph_id();
    StringInfoData q;

    /* Read the graph from the store when graphview_default() answers,
     * mapping ids through a hash rather than a scan per edge.  Either
     * path builds an n*n matrix, which bounds the graph this function
     * can take. */
    {
    GraphView *gv = graphview_default();
    /* a caller row security restricts: the masked view of what its
     * policies admit, where the store can give one */
    if (gv == NULL)
        gv = algo_view_under_row_security("local_efficiency", reads, lengthof(reads));
    if (gv != NULL)
    {
        int64 *all_nodes;
        int32  all_n = 0;

        all_nodes = graphview_get_all_nodes(gv, &all_n);
        if (all_nodes && all_n > 0)
        {
            int64 *node_ids;
            bool  *adj;
            HASHCTL hash_ctl;
            HTAB *id_to_index;
            bool  found;

            n = all_n;
            node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
            memcpy(node_ids, all_nodes, n * sizeof(int64));
            pfree(all_nodes);

            adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "local efficiency");

            memset(&hash_ctl, 0, sizeof(hash_ctl));
            hash_ctl.keysize = sizeof(int64);
            hash_ctl.entrysize = sizeof(LocalEffNodeIndex);
            hash_ctl.hcxt = CurrentMemoryContext;
            id_to_index = hash_create("local_eff_id_to_index", n, &hash_ctl,
                                      HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
            for (i = 0; i < n; i++)
            {
                LocalEffNodeIndex *ent = (LocalEffNodeIndex *) hash_search(
                    id_to_index, &node_ids[i], HASH_ENTER, &found);
                if (!found) ent->array_index = i;
            }

            for (i = 0; i < n; i++)
            {
                int32 nc = 0;
                int64 *nb = graphview_get_neighbors(gv, node_ids[i], &nc);
                int    k;
                CHECK_FOR_INTERRUPTS();
                if (!nb) continue;
                for (k = 0; k < nc; k++)
                {
                    LocalEffNodeIndex *ent = (LocalEffNodeIndex *) hash_search(
                        id_to_index, &nb[k], HASH_FIND, NULL);
                    if (ent)
                    {
                        int j = ent->array_index;
                        adj[i * n + j] = true;
                        adj[j * n + i] = true;
                    }
                }
            }

            hash_destroy(id_to_index);

            *out_node_ids = node_ids;
            *out_adj = adj;
            *out_n = n;
            return;
        }
        if (all_nodes) pfree(all_nodes);
    }
    }  /* end GraphView gv scope */

    initStringInfo(&q);
    appendStringInfoString(&q,
        "SELECT n.node_id FROM pdb_nodes n ");
    pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
    appendStringInfoString(&q,
        "ORDER BY n.node_id");
    if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
        elog(ERROR, "local_efficiency: failed to load nodes");
    pfree(q.data);

    n = SPI_processed;
    if (n == 0) {
        *out_node_ids = NULL;
        *out_adj = NULL;
        *out_n = 0;
        return;
    }

    int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < n; i++) {
        bool isnull;
        node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
    }

    bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "local efficiency");

    initStringInfo(&q);
    appendStringInfoString(&q,
        "SELECT e.from_node, e.to_node FROM pdb_edges_undirected e ");
    pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
    if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
        elog(ERROR, "local_efficiency: failed to load edges");
    pfree(q.data);

    int num_edges = SPI_processed;
    for (i = 0; i < num_edges; i++) {
        bool isnull;
        int64 from_node = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                       SPI_tuptable->tupdesc, 1, &isnull));
        int64 to_node = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                     SPI_tuptable->tupdesc, 2, &isnull));
        int fi = -1, ti = -1;
        int j;
        CHECK_FOR_INTERRUPTS();
        for (j = 0; j < n; j++) {
            if (node_ids[j] == from_node) fi = j;
            if (node_ids[j] == to_node) ti = j;
            if (fi >= 0 && ti >= 0) break;
        }
        if (fi >= 0 && ti >= 0) {
            adj[fi * n + ti] = true;
            adj[ti * n + fi] = true;
        }
    }

    *out_node_ids = node_ids;
    *out_adj = adj;
    *out_n = n;
}

/*
 * pdb_local_efficiency
 *
 * Compute local efficiency for each node.
 * Returns (node_id, local_efficiency)
 */
Datum
pdb_local_efficiency(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;
    NodeValueState *state;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;

        funcctx = SRF_FIRSTCALL_INIT();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        int64 *node_ids;
        bool *adj;
        int n;
        load_graph_adj(caller_ctx, &node_ids, &adj, &n);
        SPI_finish();

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = palloc(sizeof(NodeValueState));
        state->count = n;
        state->call_idx = 0;

        if (n > 0) {
            state->node_ids = palloc_extended(n * sizeof(int64), MCXT_ALLOC_HUGE);
            state->values = palloc_extended(n * sizeof(float8), MCXT_ALLOC_HUGE);
            memcpy(state->node_ids, node_ids, n * sizeof(int64));

            int i;
            for (i = 0; i < n; i++) {
                state->values[i] = compute_local_eff(adj, n, i);
                if (i % 100 == 0) CHECK_FOR_INTERRUPTS();
            }
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = state;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    state = (NodeValueState *) funcctx->user_fctx;

    if (state->call_idx < state->count) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        int idx = state->call_idx++;

        values[0] = Int64GetDatum(state->node_ids[idx]);
        values[1] = Float8GetDatum(state->values[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_avg_local_efficiency
 *
 * Compute the average local efficiency across all nodes.
 */
Datum
pdb_avg_local_efficiency(PG_FUNCTION_ARGS)
{
    MemoryContext caller_ctx = CurrentMemoryContext;
    int64 *node_ids;
    bool *adj;
    int n, i;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    load_graph_adj(caller_ctx, &node_ids, &adj, &n);
    SPI_finish();

    if (n == 0)
        PG_RETURN_FLOAT8(0.0);

    float8 total = 0.0;
    for (i = 0; i < n; i++) {
        total += compute_local_eff(adj, n, i);
        if (i % 100 == 0) CHECK_FOR_INTERRUPTS();
    }

    PG_RETURN_FLOAT8(total / n);
}

/*
 * pdb_node_vulnerability
 *
 * Compute vulnerability of each node: how much global efficiency drops
 * when the node is removed.
 *
 * V(i) = (E_global - E_global_without_i) / E_global
 *
 * Returns (node_id, vulnerability)
 */
Datum
pdb_node_vulnerability(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;
    NodeValueState *state;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;

        funcctx = SRF_FIRSTCALL_INIT();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        int64 *node_ids;
        bool *adj;
        int n;
        load_graph_adj(caller_ctx, &node_ids, &adj, &n);
        SPI_finish();

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = palloc(sizeof(NodeValueState));
        state->count = n;
        state->call_idx = 0;

        if (n > 0) {
            state->node_ids = palloc_extended(n * sizeof(int64), MCXT_ALLOC_HUGE);
            state->values = palloc_extended(n * sizeof(float8), MCXT_ALLOC_HUGE);
            memcpy(state->node_ids, node_ids, n * sizeof(int64));

            /* Compute global efficiency */
            bool *all_mask = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE);
            int i;
            for (i = 0; i < n; i++) all_mask[i] = true;

            float8 global_eff = 0.0;
            int pairs = 0;
            for (i = 0; i < n; i++) {
                int j;
                for (j = i + 1; j < n; j++) {
                    int d = bfs_distance(adj, n, all_mask, i, j);
                    CHECK_FOR_INTERRUPTS();
                    if (d > 0) global_eff += 2.0 / d;
                    pairs += 2;
                }
            }
            if (pairs > 0) global_eff /= pairs;

            /* Compute vulnerability for each node */
            for (i = 0; i < n; i++) {
                /* Remove node i */
                all_mask[i] = false;

                float8 reduced_eff = 0.0;
                int reduced_pairs = 0;
                int j, k;
                for (j = 0; j < n; j++) {
                    if (!all_mask[j]) continue;
                    for (k = j + 1; k < n; k++) {
                        CHECK_FOR_INTERRUPTS();
                        if (!all_mask[k]) continue;
                        int d = bfs_distance(adj, n, all_mask, j, k);
                        if (d > 0) reduced_eff += 2.0 / d;
                        reduced_pairs += 2;
                    }
                }
                if (reduced_pairs > 0) reduced_eff /= reduced_pairs;

                if (global_eff > 0.0)
                    state->values[i] = (global_eff - reduced_eff) / global_eff;
                else
                    state->values[i] = 0.0;

                /* Restore node i */
                all_mask[i] = true;

                if (i % 10 == 0) CHECK_FOR_INTERRUPTS();
            }

            pfree(all_mask);
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = state;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    state = (NodeValueState *) funcctx->user_fctx;

    if (state->call_idx < state->count) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        int idx = state->call_idx++;

        values[0] = Int64GetDatum(state->node_ids[idx]);
        values[1] = Float8GetDatum(state->values[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
