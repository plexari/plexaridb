/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * K-Shortest Paths (Yen's Algorithm)
 * ====================================
 * Find the k shortest simple paths between two nodes.
 *
 * Yen's algorithm finds k shortest loopless paths by iteratively
 * computing deviations from previously found paths.
 *
 * Edges are followed in both directions, with a NULL weight counting as 1.0.
 *
 * Complexity: O(k * V * (V^2 + E)): up to V spur searches for each path
 * found, each a Dijkstra that scans the node array for its next node.
 *
 * Use Cases:
 * - Alternative route finding (navigation)
 * - Network redundancy analysis
 * - Diverse path computation
 * - Traffic load balancing
 *
 * References:
 * - Yen (1971): "Finding the K Shortest Loopless Paths in a Network"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/memutils.h"
#include "utils/array.h"
#include "utils/lsyscache.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include "lib/stringinfo.h"
#include <math.h>
#include <limits.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "pdb_args.h"

PG_FUNCTION_INFO_V1(pdb_k_shortest_paths);
PG_FUNCTION_INFO_V1(pdb_k_shortest_distances);

typedef struct KSPEdge {
    int32 from_idx;
    int32 to_idx;
    float8 weight;
} KSPEdge;

typedef struct KSPPath {
    int32 *nodes;    /* array of node indices */
    int32 length;    /* number of nodes in path */
    float8 cost;     /* total path cost */
} KSPPath;

typedef struct KSPResultRow {
    int32 path_id;
    int32 step;
    int64 node_id;
    float8 cost;
} KSPResultRow;

typedef struct KSPState {
    KSPResultRow *rows;
    int32 count;
} KSPState;

/*
 * Dijkstra for shortest path, skipping forbidden nodes and edges.
 * Returns path as array of node indices, or NULL if no path.
 */
static KSPPath
dijkstra_sp(int32 src, int32 dst, int32 node_count,
            KSPEdge *edges, int32 edge_count,
            int32 *adj_start, int32 *adj_list, int32 *adj_edge,
            bool *forbidden_nodes, bool *forbidden_edges)
{
    KSPPath result;
    float8 *dist;
    int32 *prev;
    bool *visited;
    int i;

    result.nodes = NULL;
    result.length = 0;
    result.cost = INFINITY;

    dist = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);
    prev = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    visited = (bool *) palloc_extended(node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    for (i = 0; i < node_count; i++) {
        dist[i] = INFINITY;
        prev[i] = -1;
    }
    dist[src] = 0.0;

    for (;;) {
        /* Find unvisited node with smallest distance */
        int32 u = -1;
        float8 best = INFINITY;
        CHECK_FOR_INTERRUPTS();
        for (i = 0; i < node_count; i++) {
            if (!visited[i] && !forbidden_nodes[i] && dist[i] < best) {
                best = dist[i];
                u = i;
            }
        }
        if (u < 0 || u == dst) break;
        visited[u] = true;

        /* Relax neighbors */
        for (i = adj_start[u]; i < adj_start[u + 1]; i++) {
            int32 v = adj_list[i];
            int32 eidx = adj_edge[i];
            float8 w;

            if (forbidden_nodes[v] || forbidden_edges[eidx] || visited[v])
                continue;

            w = edges[eidx].weight;
            if (dist[u] + w < dist[v]) {
                dist[v] = dist[u] + w;
                prev[v] = u;
            }
        }
    }

    if (dist[dst] < INFINITY) {
        /* Reconstruct path */
        int32 len = 0;
        int32 cur = dst;
        while (cur >= 0) { len++; cur = prev[cur]; }

        result.nodes = (int32 *) palloc_extended(len * sizeof(int32), MCXT_ALLOC_HUGE);
        result.length = len;
        result.cost = dist[dst];

        cur = dst;
        for (i = len - 1; i >= 0; i--) {
            result.nodes[i] = cur;
            cur = prev[cur];
        }
    }

    pfree(visited);
    pfree(prev);
    pfree(dist);

    return result;
}

/*
 * Build adjacency list from edges, both directions: the graph is treated as
 * undirected.
 */
static void
build_adj_list(int32 node_count, KSPEdge *edges, int32 edge_count,
               int32 **out_start, int32 **out_list, int32 **out_edge)
{
    int32 *degree;
    int32 *start;
    int32 *list;
    int32 *eidx;
    int32 total = edge_count * 2;
    int i;

    degree = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    for (i = 0; i < edge_count; i++) {
        if (edges[i].from_idx >= 0 && edges[i].to_idx >= 0) {
            degree[edges[i].from_idx]++;
            degree[edges[i].to_idx]++;
        }
    }

    start = (int32 *) palloc_extended((node_count + 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    start[0] = 0;
    for (i = 0; i < node_count; i++)
        start[i + 1] = start[i] + degree[i];

    list = (int32 *) palloc_extended(Max(total, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    eidx = (int32 *) palloc_extended(Max(total, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
    memset(degree, 0, node_count * sizeof(int32));

    for (i = 0; i < edge_count; i++) {
        int32 u = edges[i].from_idx;
        int32 v = edges[i].to_idx;
        if (u >= 0 && v >= 0) {
            list[start[u] + degree[u]] = v;
            eidx[start[u] + degree[u]] = i;
            degree[u]++;

            list[start[v] + degree[v]] = u;
            eidx[start[v] + degree[v]] = i;
            degree[v]++;
        }
    }

    pfree(degree);
    *out_start = start;
    *out_list = list;
    *out_edge = eidx;
}

/*
 * pdb_k_shortest_paths
 *
 * Find k shortest simple paths using Yen's algorithm.
 *
 * Parameters:
 *   source_id, target_id: endpoints
 *   k: number of paths to find (default 3)
 *
 * Returns:
 *   SET OF (path_id INTEGER, step INTEGER, node_id BIGINT, cost DOUBLE PRECISION)
 */
Datum
pdb_k_shortest_paths(PG_FUNCTION_ARGS)
{
    PDB_REQUIRE_ARGS(0, "source_id", 1, "target_id", 2, "k");
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        MemoryContext caller_ctx;
        TupleDesc tupdesc;
        int64 source_id = PG_GETARG_INT64(0);
        int64 target_id = PG_GETARG_INT64(1);
        int32 k = PG_NARGS() > 2 ? PG_GETARG_INT32(2) : 3;
        /* Optional pre-filtration: edge_types TEXT[] (arg 3) */
        bool has_edge_filter = (PG_NARGS() > 3 && !PG_ARGISNULL(3));
        int64 *node_ids;
        int32 node_count;
        KSPEdge *edges;
        int32 edge_count;
        int32 *adj_start, *adj_list, *adj_edge;
        int32 src_idx = -1, dst_idx = -1;
        KSPPath *A;          /* found paths */
        int32 A_count = 0;
        KSPPath *B;          /* candidate paths */
        int32 B_count = 0;
        int32 B_cap = 64;
        bool *forbidden_nodes, *forbidden_edges;
        int i, j, ret;
        KSPState *state;
        int32 total_rows = 0;
        StringInfoData edge_sql;

        funcctx = SRF_FIRSTCALL_INIT();
        caller_ctx = CurrentMemoryContext;

        if (k < 1) k = 1;
        if (k > 100) k = 100;

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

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

        node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < node_count; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            if (node_ids[i] == source_id) src_idx = i;
            if (node_ids[i] == target_id) dst_idx = i;
        }

        if (src_idx < 0 || dst_idx < 0) {
            SPI_finish();
            funcctx->max_calls = 0;
            pfree(node_ids);
            SRF_RETURN_DONE(funcctx);
        }

        /* Build edge query with optional edge_type filter */
        {
            int gid = get_current_graph_id();
            initStringInfo(&edge_sql);
            appendStringInfoString(&edge_sql,
                "SELECT e.from_node, e.to_node, "
                "CAST(COALESCE(e.weight, 1.0) AS DOUBLE PRECISION) "
                "FROM pdb_edges e ");
            pdb_scope_join(&edge_sql, "e", PDB_SCOPE_EDGE, gid);
        }
        if (has_edge_filter)
        {
            ArrayType *arr = PG_GETARG_ARRAYTYPE_P(3);
            Datum *elems;
            bool *nulls;
            int nelems;

            deconstruct_array(arr, TEXTOID, -1, false, TYPALIGN_INT,
                              &elems, &nulls, &nelems);

            if (nelems > 0)
            {
                bool first = true;

                /*
                 * A NULL element names no type and is skipped; the cast
                 * keeps an all-NULL array a valid empty text[], which
                 * matches no edge.
                 */
                appendStringInfoString(&edge_sql, " WHERE e.edge_type = ANY(ARRAY[");
                for (i = 0; i < nelems; i++)
                {
                    char *s, *q;
                    if (nulls[i]) continue;
                    if (!first) appendStringInfoChar(&edge_sql, ',');
                    first = false;
                    s = TextDatumGetCString(elems[i]);
                    q = quote_literal_cstr(s);
                    appendStringInfoString(&edge_sql, q);
                    pfree(q);
                    pfree(s);
                }
                appendStringInfoString(&edge_sql, "]::text[])");
            }
        }
        ret = SPI_execute(edge_sql.data, true, 0);
        pfree(edge_sql.data);

        edge_count = (ret == SPI_OK_SELECT) ? SPI_processed : 0;
        edges = (KSPEdge *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(KSPEdge), MCXT_ALLOC_HUGE);

        if (ret == SPI_OK_SELECT) {
            for (i = 0; i < edge_count; i++) {
                bool isnull;
                HeapTuple tuple = SPI_tuptable->vals[i];
                int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
                int64 to_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
                float8 w = DatumGetFloat8(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 3, &isnull));
                CHECK_FOR_INTERRUPTS();
                if (isnull) w = 1.0;

                edges[i].from_idx = -1;
                edges[i].to_idx = -1;
                edges[i].weight = w;

                for (j = 0; j < node_count; j++) {
                    if (node_ids[j] == from_id) edges[i].from_idx = j;
                    if (node_ids[j] == to_id) edges[i].to_idx = j;
                }
            }
        }

        SPI_finish();

        /* Build adjacency list */
        build_adj_list(node_count, edges, edge_count, &adj_start, &adj_list, &adj_edge);

        /* Yen's Algorithm */
        A = (KSPPath *) palloc_extended(k * sizeof(KSPPath), MCXT_ALLOC_HUGE);
        B = (KSPPath *) palloc_extended(B_cap * sizeof(KSPPath), MCXT_ALLOC_HUGE);
        forbidden_nodes = (bool *) palloc_extended(node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        forbidden_edges = (bool *) palloc_extended(edge_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        /* Step 1: Find shortest path */
        A[0] = dijkstra_sp(src_idx, dst_idx, node_count, edges, edge_count,
                           adj_start, adj_list, adj_edge,
                           forbidden_nodes, forbidden_edges);

        if (A[0].nodes == NULL) {
            /* No path exists */
            pfree(A);
            pfree(B);
            pfree(forbidden_nodes);
            pfree(forbidden_edges);
            pfree(adj_start);
            pfree(adj_list);
            pfree(adj_edge);
            pfree(edges);
            pfree(node_ids);
            funcctx->max_calls = 0;
            SRF_RETURN_DONE(funcctx);
        }
        A_count = 1;

        /* Step 2: Find k-1 more paths */
        for (i = 1; i < k; i++) {
            KSPPath *prev_path = &A[i - 1];

            CHECK_FOR_INTERRUPTS();

            for (j = 0; j < prev_path->length - 1; j++) {
                int32 spur_node = prev_path->nodes[j];
                KSPPath spur_path;
                int p, q;

                /* Reset forbidden sets */
                memset(forbidden_nodes, 0, node_count * sizeof(bool));
                memset(forbidden_edges, 0, edge_count * sizeof(bool));

                /* Root path: prefix of prev_path up to spur_node */
                /* Forbid edges from spur_node that match any A path's root */
                for (p = 0; p < A_count; p++) {
                    CHECK_FOR_INTERRUPTS();
                    if (A[p].length > j + 1) {
                        bool match = true;
                        for (q = 0; q <= j; q++) {
                            if (A[p].nodes[q] != prev_path->nodes[q]) {
                                match = false;
                                break;
                            }
                        }
                        if (match) {
                            /* Forbid the edge from nodes[j] to nodes[j+1] in path p */
                            int32 u = A[p].nodes[j];
                            int32 v = A[p].nodes[j + 1];
                            for (q = 0; q < edge_count; q++) {
                                if ((edges[q].from_idx == u && edges[q].to_idx == v) ||
                                    (edges[q].from_idx == v && edges[q].to_idx == u))
                                    forbidden_edges[q] = true;
                            }
                        }
                    }
                }

                /* Forbid root path nodes (except spur_node) */
                for (p = 0; p < j; p++)
                    forbidden_nodes[prev_path->nodes[p]] = true;

                spur_path = dijkstra_sp(spur_node, dst_idx, node_count, edges, edge_count,
                                       adj_start, adj_list, adj_edge,
                                       forbidden_nodes, forbidden_edges);

                if (spur_path.nodes != NULL) {
                    /* Combine root path + spur path */
                    KSPPath candidate;
                    int32 total_len = j + spur_path.length;
                    float8 root_cost = 0.0;
                    bool duplicate = false;

                    candidate.nodes = (int32 *) palloc_extended(total_len * sizeof(int32), MCXT_ALLOC_HUGE);
                    candidate.length = total_len;

                    /* Copy root path */
                    for (p = 0; p < j; p++) {
                        candidate.nodes[p] = prev_path->nodes[p];
                    }
                    /* Copy spur path */
                    for (p = 0; p < spur_path.length; p++) {
                        candidate.nodes[j + p] = spur_path.nodes[p];
                    }

                    /* Compute root cost */
                    for (p = 0; p < j; p++) {
                        int32 u = prev_path->nodes[p];
                        int32 v = prev_path->nodes[p + 1];
                        CHECK_FOR_INTERRUPTS();
                        for (q = 0; q < edge_count; q++) {
                            if ((edges[q].from_idx == u && edges[q].to_idx == v) ||
                                (edges[q].from_idx == v && edges[q].to_idx == u)) {
                                root_cost += edges[q].weight;
                                break;
                            }
                        }
                    }
                    candidate.cost = root_cost + spur_path.cost;

                    /* Check for duplicates in B */
                    for (p = 0; p < B_count && !duplicate; p++) {
                        CHECK_FOR_INTERRUPTS();
                        if (B[p].length == candidate.length) {
                            bool same = true;
                            for (q = 0; q < candidate.length; q++) {
                                if (B[p].nodes[q] != candidate.nodes[q]) {
                                    same = false;
                                    break;
                                }
                            }
                            if (same) duplicate = true;
                        }
                    }

                    if (!duplicate) {
                        if (B_count >= B_cap) {
                            if (B_cap > INT_MAX / 2)
                                ereport(ERROR,
                                        (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                         errmsg("k-shortest-paths candidate set too large")));
                            B_cap *= 2;
                            B = (KSPPath *) repalloc_huge(B, B_cap * sizeof(KSPPath));
                        }
                        B[B_count++] = candidate;
                    } else {
                        pfree(candidate.nodes);
                    }

                    pfree(spur_path.nodes);
                }
            }

            if (B_count == 0) break; /* No more paths */

            /* Find cheapest candidate in B */
            {
                int32 best_idx = 0;
                int32 bi;
                for (bi = 1; bi < B_count; bi++) {
                    if (B[bi].cost < B[best_idx].cost)
                        best_idx = bi;
                }
                A[A_count++] = B[best_idx];
                /* Remove from B */
                B[best_idx] = B[B_count - 1];
                B_count--;
            }
        }

        /* Build result rows */
        for (i = 0; i < A_count; i++)
            total_rows += A[i].length;

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = (KSPState *) palloc(sizeof(KSPState));
        state->count = total_rows;
        state->rows = (KSPResultRow *) palloc_extended(Max(total_rows, 1) * sizeof(KSPResultRow), MCXT_ALLOC_HUGE);

        {
            int32 row = 0;
            for (i = 0; i < A_count; i++) {
                CHECK_FOR_INTERRUPTS();
                for (j = 0; j < A[i].length; j++) {
                    state->rows[row].path_id = i + 1;
                    state->rows[row].step = j;
                    state->rows[row].node_id = node_ids[A[i].nodes[j]];
                    state->rows[row].cost = A[i].cost;
                    row++;
                }
            }
        }

        tupdesc = CreateTemplateTupleDesc(4);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "path_id", INT4OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "step", INT4OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 3, "node_id", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 4, "cost", FLOAT8OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->user_fctx = state;
        funcctx->max_calls = total_rows;

        MemoryContextSwitchTo(oldcontext);

        /* Cleanup */
        for (i = 0; i < A_count; i++)
            pfree(A[i].nodes);
        for (i = 0; i < B_count; i++)
            pfree(B[i].nodes);
        pfree(A);
        pfree(B);
        pfree(forbidden_nodes);
        pfree(forbidden_edges);
        pfree(adj_start);
        pfree(adj_list);
        pfree(adj_edge);
        pfree(edges);
        pfree(node_ids);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        KSPState *state = (KSPState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int32GetDatum(state->rows[idx].path_id);
        values[1] = Int32GetDatum(state->rows[idx].step);
        values[2] = Int64GetDatum(state->rows[idx].node_id);
        values[3] = Float8GetDatum(state->rows[idx].cost);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_k_shortest_distances
 *
 * Return just the costs of the k shortest paths.
 *
 * Parameters:
 *   source_id, target_id, k
 *
 * Returns:
 *   SET OF (path_id INTEGER, distance DOUBLE PRECISION)
 */
Datum
pdb_k_shortest_distances(PG_FUNCTION_ARGS)
{
    PDB_REQUIRE_ARGS(0, "source_id", 1, "target_id", 2, "k");
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        MemoryContext caller_ctx;
        TupleDesc tupdesc;
        int64 source_id = PG_GETARG_INT64(0);
        int64 target_id = PG_GETARG_INT64(1);
        int32 k = PG_NARGS() > 2 ? PG_GETARG_INT32(2) : 3;
        /* Optional pre-filtration: edge_types TEXT[] (arg 3) */
        bool has_edge_filter = (PG_NARGS() > 3 && !PG_ARGISNULL(3));
        int64 *node_ids;
        int32 node_count;
        KSPEdge *edges;
        int32 edge_count;
        int32 *adj_start, *adj_list, *adj_edge;
        int32 src_idx = -1, dst_idx = -1;
        KSPPath *A;
        int32 A_count = 0;
        KSPPath *B;
        int32 B_count = 0;
        int32 B_cap = 64;
        bool *forbidden_nodes, *forbidden_edges;
        int i, j, ret;
        float8 *distances;
        StringInfoData edge_sql;

        funcctx = SRF_FIRSTCALL_INIT();
        caller_ctx = CurrentMemoryContext;

        if (k < 1) k = 1;
        if (k > 100) k = 100;

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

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

        node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < node_count; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            if (node_ids[i] == source_id) src_idx = i;
            if (node_ids[i] == target_id) dst_idx = i;
        }

        if (src_idx < 0 || dst_idx < 0) {
            SPI_finish();
            funcctx->max_calls = 0;
            pfree(node_ids);
            SRF_RETURN_DONE(funcctx);
        }

        /* Build edge query with optional edge_type filter */
        {
            int gid = get_current_graph_id();
            initStringInfo(&edge_sql);
            appendStringInfoString(&edge_sql,
                "SELECT e.from_node, e.to_node, "
                "CAST(COALESCE(e.weight, 1.0) AS DOUBLE PRECISION) "
                "FROM pdb_edges e ");
            pdb_scope_join(&edge_sql, "e", PDB_SCOPE_EDGE, gid);
        }
        if (has_edge_filter)
        {
            ArrayType *arr = PG_GETARG_ARRAYTYPE_P(3);
            Datum *elems;
            bool *nulls;
            int nelems;

            deconstruct_array(arr, TEXTOID, -1, false, TYPALIGN_INT,
                              &elems, &nulls, &nelems);

            if (nelems > 0)
            {
                bool first = true;

                /*
                 * A NULL element names no type and is skipped; the cast
                 * keeps an all-NULL array a valid empty text[], which
                 * matches no edge.
                 */
                appendStringInfoString(&edge_sql, " WHERE e.edge_type = ANY(ARRAY[");
                for (i = 0; i < nelems; i++)
                {
                    char *s, *q;
                    if (nulls[i]) continue;
                    if (!first) appendStringInfoChar(&edge_sql, ',');
                    first = false;
                    s = TextDatumGetCString(elems[i]);
                    q = quote_literal_cstr(s);
                    appendStringInfoString(&edge_sql, q);
                    pfree(q);
                    pfree(s);
                }
                appendStringInfoString(&edge_sql, "]::text[])");
            }
        }
        ret = SPI_execute(edge_sql.data, true, 0);
        pfree(edge_sql.data);

        edge_count = (ret == SPI_OK_SELECT) ? SPI_processed : 0;
        edges = (KSPEdge *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(KSPEdge), MCXT_ALLOC_HUGE);

        if (ret == SPI_OK_SELECT) {
            for (i = 0; i < edge_count; i++) {
                bool isnull;
                HeapTuple tuple = SPI_tuptable->vals[i];
                int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
                int64 to_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
                float8 w = DatumGetFloat8(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 3, &isnull));
                CHECK_FOR_INTERRUPTS();
                if (isnull) w = 1.0;

                edges[i].from_idx = -1;
                edges[i].to_idx = -1;
                edges[i].weight = w;

                for (j = 0; j < node_count; j++) {
                    if (node_ids[j] == from_id) edges[i].from_idx = j;
                    if (node_ids[j] == to_id) edges[i].to_idx = j;
                }
            }
        }

        SPI_finish();

        build_adj_list(node_count, edges, edge_count, &adj_start, &adj_list, &adj_edge);

        A = (KSPPath *) palloc_extended(k * sizeof(KSPPath), MCXT_ALLOC_HUGE);
        B = (KSPPath *) palloc_extended(B_cap * sizeof(KSPPath), MCXT_ALLOC_HUGE);
        forbidden_nodes = (bool *) palloc_extended(node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        forbidden_edges = (bool *) palloc_extended(edge_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        A[0] = dijkstra_sp(src_idx, dst_idx, node_count, edges, edge_count,
                           adj_start, adj_list, adj_edge,
                           forbidden_nodes, forbidden_edges);

        if (A[0].nodes == NULL) {
            pfree(A); pfree(B);
            pfree(forbidden_nodes); pfree(forbidden_edges);
            pfree(adj_start); pfree(adj_list); pfree(adj_edge);
            pfree(edges); pfree(node_ids);
            funcctx->max_calls = 0;
            SRF_RETURN_DONE(funcctx);
        }
        A_count = 1;

        for (i = 1; i < k; i++) {
            KSPPath *prev_path = &A[i - 1];
            int p;

            CHECK_FOR_INTERRUPTS();

            for (j = 0; j < prev_path->length - 1; j++) {
                int32 spur_node = prev_path->nodes[j];
                KSPPath spur_path;
                int q;

                memset(forbidden_nodes, 0, node_count * sizeof(bool));
                memset(forbidden_edges, 0, edge_count * sizeof(bool));

                for (p = 0; p < A_count; p++) {
                    CHECK_FOR_INTERRUPTS();
                    if (A[p].length > j + 1) {
                        bool match = true;
                        for (q = 0; q <= j; q++) {
                            if (A[p].nodes[q] != prev_path->nodes[q]) {
                                match = false;
                                break;
                            }
                        }
                        if (match) {
                            int32 u = A[p].nodes[j];
                            int32 v = A[p].nodes[j + 1];
                            for (q = 0; q < edge_count; q++) {
                                if ((edges[q].from_idx == u && edges[q].to_idx == v) ||
                                    (edges[q].from_idx == v && edges[q].to_idx == u))
                                    forbidden_edges[q] = true;
                            }
                        }
                    }
                }

                for (p = 0; p < j; p++)
                    forbidden_nodes[prev_path->nodes[p]] = true;

                spur_path = dijkstra_sp(spur_node, dst_idx, node_count, edges, edge_count,
                                       adj_start, adj_list, adj_edge,
                                       forbidden_nodes, forbidden_edges);

                if (spur_path.nodes != NULL) {
                    KSPPath candidate;
                    int32 total_len = j + spur_path.length;
                    float8 root_cost = 0.0;
                    bool duplicate = false;

                    candidate.nodes = (int32 *) palloc_extended(total_len * sizeof(int32), MCXT_ALLOC_HUGE);
                    candidate.length = total_len;

                    for (p = 0; p < j; p++)
                        candidate.nodes[p] = prev_path->nodes[p];
                    for (p = 0; p < spur_path.length; p++)
                        candidate.nodes[j + p] = spur_path.nodes[p];

                    for (p = 0; p < j; p++) {
                        int32 u = prev_path->nodes[p];
                        int32 v = prev_path->nodes[p + 1];
                        CHECK_FOR_INTERRUPTS();
                        for (q = 0; q < edge_count; q++) {
                            if ((edges[q].from_idx == u && edges[q].to_idx == v) ||
                                (edges[q].from_idx == v && edges[q].to_idx == u)) {
                                root_cost += edges[q].weight;
                                break;
                            }
                        }
                    }
                    candidate.cost = root_cost + spur_path.cost;

                    for (p = 0; p < B_count && !duplicate; p++) {
                        CHECK_FOR_INTERRUPTS();
                        if (B[p].length == candidate.length) {
                            bool same = true;
                            for (q = 0; q < candidate.length; q++) {
                                if (B[p].nodes[q] != candidate.nodes[q]) {
                                    same = false;
                                    break;
                                }
                            }
                            if (same) duplicate = true;
                        }
                    }

                    if (!duplicate) {
                        if (B_count >= B_cap) {
                            if (B_cap > INT_MAX / 2)
                                ereport(ERROR,
                                        (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                         errmsg("k-shortest-paths candidate set too large")));
                            B_cap *= 2;
                            B = (KSPPath *) repalloc_huge(B, B_cap * sizeof(KSPPath));
                        }
                        B[B_count++] = candidate;
                    } else {
                        pfree(candidate.nodes);
                    }

                    pfree(spur_path.nodes);
                }
            }

            if (B_count == 0) break;

            {
                int32 best_idx = 0;
                for (p = 1; p < B_count; p++) {
                    if (B[p].cost < B[best_idx].cost)
                        best_idx = p;
                }
                A[A_count++] = B[best_idx];
                B[best_idx] = B[B_count - 1];
                B_count--;
            }
        }

        /* Store just distances */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        distances = (float8 *) palloc_extended(Max(A_count, 1) * sizeof(float8), MCXT_ALLOC_HUGE);
        for (i = 0; i < A_count; i++)
            distances[i] = A[i].cost;

        tupdesc = CreateTemplateTupleDesc(2);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "path_id", INT4OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "distance", FLOAT8OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->user_fctx = distances;
        funcctx->max_calls = A_count;

        MemoryContextSwitchTo(oldcontext);

        for (i = 0; i < A_count; i++)
            pfree(A[i].nodes);
        for (i = 0; i < B_count; i++)
            pfree(B[i].nodes);
        pfree(A); pfree(B);
        pfree(forbidden_nodes); pfree(forbidden_edges);
        pfree(adj_start); pfree(adj_list); pfree(adj_edge);
        pfree(edges); pfree(node_ids);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        float8 *distances = (float8 *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int32GetDatum(idx + 1);
        values[1] = Float8GetDatum(distances[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
