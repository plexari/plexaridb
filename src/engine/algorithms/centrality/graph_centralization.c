/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Centralization
 * ====================
 * Compute Freeman centralization indices for the graph.
 *
 * Centralization measures how much the graph revolves around a single node.
 * It compares the actual centrality distribution to the most centralized
 * possible graph (star graph) of the same size.
 *
 * Provides:
 * - Degree centralization: based on degree centrality
 * - Betweenness centralization: based on betweenness centrality
 * - Closeness centralization: based on closeness centrality
 *
 * Values range from 0 (all nodes equal) to 1 (star graph).
 *
 * Use Cases:
 * - Network power structure analysis
 * - Identifying hub-and-spoke vs mesh topologies
 * - Comparing network structures
 *
 * References:
 * - Freeman (1979): "Centrality in social networks: Conceptual clarification"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <math.h>
#include <string.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_degree_centralization);
PG_FUNCTION_INFO_V1(pdb_centralization_report);

/*
 * BFS shortest paths from source for closeness/betweenness
 */
static void
centralization_bfs(int src, bool *adj, int n, int *dist, int *sigma, int *pred_count)
{
    int *queue;
    int head = 0, tail = 0;
    int i;

    queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);

    for (i = 0; i < n; i++) {
        dist[i] = -1;
        sigma[i] = 0;
        pred_count[i] = 0;
    }

    dist[src] = 0;
    sigma[src] = 1;
    queue[tail++] = src;

    while (head < tail) {
        int u = queue[head++];
        CHECK_FOR_INTERRUPTS();
        for (i = 0; i < n; i++) {
            if (!adj[u * n + i]) continue;
            if (dist[i] < 0) {
                dist[i] = dist[u] + 1;
                queue[tail++] = i;
            }
            if (dist[i] == dist[u] + 1) {
                sigma[i] += sigma[u];
                pred_count[i]++;
            }
        }
    }

    pfree(queue);
}

/*
 * pdb_degree_centralization
 *
 * Compute Freeman degree centralization.
 * C_D = sum(max_degree - degree_i) / ((n-1)*(n-2))
 *
 * Returns DOUBLE PRECISION in [0, 1].
 */
Datum
pdb_degree_centralization(PG_FUNCTION_ARGS)
{
    static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
    GraphView  *gv = graphview_default();
    int64      *node_ids;
    int32      *degrees;
    GraphPair  *pairs;
    int32       n = 0;
    int32       npairs = 0;
    int32       i;

    (void) fcinfo;

    /*
     * Freeman's measure is defined on a simple graph: a node's degree is
     * its count of distinct neighbours, a relationship repeated or
     * reciprocated counting once and a self-loop not at all, so no degree
     * passes n - 1 and the result stays in [0, 1].  The pairs read alike
     * from the store and through SQL (graphview_undirected_pairs); for a
     * caller row security restricts, from the masked view of what its
     * policies admit.
     */
    if (gv == NULL)
        gv = algo_view_under_row_security("degree_centralization", reads, lengthof(reads));
    node_ids = graphview_sorted_nodes(gv, &n);
    if (n <= 2)
        PG_RETURN_FLOAT8(0.0);
    degrees = (int32 *) palloc_extended((Size) n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    pairs = graphview_undirected_pairs(gv, node_ids, n, false, &npairs);
    for (i = 0; i < npairs; i++)
    {
        degrees[pairs[i].a]++;
        degrees[pairs[i].b]++;
    }

    /* Find max degree */
    int32 max_deg = 0;
    for (i = 0; i < n; i++) {
        if (degrees[i] > max_deg) max_deg = degrees[i];
    }

    /* Compute centralization */
    float8 sum_diff = 0;
    for (i = 0; i < n; i++) {
        sum_diff += (max_deg - degrees[i]);
    }

    /* Maximum possible for star graph: (n-1)*(n-2) */
    float8 max_possible = (float8)(n - 1) * (n - 2);

    if (max_possible < 1e-15)
        PG_RETURN_FLOAT8(0.0);

    PG_RETURN_FLOAT8(sum_diff / max_possible);
}

/*
 * pdb_centralization_report
 *
 * Compute degree, closeness, and betweenness centralization in one pass.
 *
 * Returns (metric, value) rows:
 * - degree_centralization
 * - closeness_centralization
 * - betweenness_centralization
 */
Datum
pdb_centralization_report(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        char   *metric;
        float8  value;
    } CentralizationEntry;

    typedef struct {
        CentralizationEntry *entries;
        int count;
        int call_idx;
    } CState;

    CState *cstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        int gid = get_current_graph_id();
        StringInfoData q;

        funcctx = SRF_FIRSTCALL_INIT();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&q,
            "ORDER BY n.node_id");
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "centralization: failed to load nodes");
        pfree(q.data);

        int n = SPI_processed;
        if (n <= 2) {
            SPI_finish();
            oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
            cstate = palloc(sizeof(CState));
            cstate->count = 3;
            cstate->call_idx = 0;
            cstate->entries = palloc(3 * sizeof(CentralizationEntry));
            cstate->entries[0].metric = pstrdup("degree_centralization");
            cstate->entries[0].value = 0.0;
            cstate->entries[1].metric = pstrdup("closeness_centralization");
            cstate->entries[1].value = 0.0;
            cstate->entries[2].metric = pstrdup("betweenness_centralization");
            cstate->entries[2].value = 0.0;
            if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
                elog(ERROR, "return type must be a row type");
            funcctx->tuple_desc = BlessTupleDesc(tupdesc);
            funcctx->user_fctx = cstate;
            funcctx->max_calls = cstate->count;
            MemoryContextSwitchTo(oldcontext);
            goto percall;  /* Skip main computation — graph too small */
        }

        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_centralization_report");
        int32 *degrees = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges_undirected e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "centralization: failed to load edges");
        pfree(q.data);

        int num_edges = SPI_processed;
        for (i = 0; i < num_edges; i++) {
            bool isnull;
            int64 fn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
            int64 tn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 2, &isnull));
            int fi = -1, ti = -1;
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) {
                if (node_ids[j] == fn) fi = j;
                if (node_ids[j] == tn) ti = j;
                if (fi >= 0 && ti >= 0) break;
            }
            /* a simple graph, as pdb_degree_centralization reads it: a
             * self-loop is no neighbour (and no shortest path uses one) */
            if (fi >= 0 && ti >= 0 && fi != ti && !adj[fi * n + ti]) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
                degrees[fi]++;
                degrees[ti]++;
            }
        }

        SPI_finish();

        /* Degree centralization */
        int32 max_deg = 0;
        float8 deg_sum_diff = 0;
        for (i = 0; i < n; i++) {
            if (degrees[i] > max_deg) max_deg = degrees[i];
        }
        for (i = 0; i < n; i++) {
            deg_sum_diff += (max_deg - degrees[i]);
        }
        float8 deg_centralization = deg_sum_diff / ((float8)(n - 1) * (n - 2));

        /* BFS from each node for closeness + betweenness */
        float8 *closeness = palloc_extended(n * sizeof(float8), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        float8 *betweenness = palloc_extended(n * sizeof(float8), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int *dist = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *sigma = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *pred_count = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            int total_dist = 0;
            int reachable = 0;

            centralization_bfs(i, adj, n, dist, sigma, pred_count);

            for (j = 0; j < n; j++) {
                if (j != i && dist[j] > 0) {
                    total_dist += dist[j];
                    reachable++;
                }
            }

            if (reachable > 0 && total_dist > 0)
                closeness[i] = (float8)reachable / total_dist;

            /* Accumulate betweenness by Brandes' back-propagation: each
             * node's dependency on source i, in reverse BFS order. */
            {
                float8 *delta = palloc_extended(n * sizeof(float8), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
                int *order = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
                int order_count = 0;
                int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
                int qh = 0, qt = 0;

                /* BFS order */
                memset(dist, -1, n * sizeof(int));
                memset(sigma, 0, n * sizeof(int));
                dist[i] = 0;
                sigma[i] = 1;
                queue[qt++] = i;

                while (qh < qt) {
                    int u = queue[qh++];
                    CHECK_FOR_INTERRUPTS();
                    order[order_count++] = u;
                    for (j = 0; j < n; j++) {
                        if (!adj[u * n + j]) continue;
                        if (dist[j] < 0) {
                            dist[j] = dist[u] + 1;
                            queue[qt++] = j;
                        }
                        if (dist[j] == dist[u] + 1) {
                            sigma[j] += sigma[u];
                        }
                    }
                }

                /* Back-propagation */
                memset(delta, 0, n * sizeof(float8));
                {
                    int k;
                    for (k = order_count - 1; k >= 0; k--) {
                        int w = order[k];
                        CHECK_FOR_INTERRUPTS();
                        for (j = 0; j < n; j++) {
                            if (adj[w * n + j] && dist[j] == dist[w] - 1) {
                                delta[j] += ((float8)sigma[j] / sigma[w]) * (1.0 + delta[w]);
                            }
                        }
                        if (w != i)
                            betweenness[w] += delta[w];
                    }
                }

                pfree(delta);
                pfree(order);
                pfree(queue);
            }

            if (i % 20 == 0) CHECK_FOR_INTERRUPTS();
        }

        /* Normalize betweenness */
        for (i = 0; i < n; i++) {
            betweenness[i] /= 2.0;  /* Undirected: counted twice */
        }

        /* Closeness centralization */
        float8 max_close = 0;
        float8 close_sum_diff = 0;
        for (i = 0; i < n; i++) {
            if (closeness[i] > max_close) max_close = closeness[i];
        }
        for (i = 0; i < n; i++) {
            close_sum_diff += (max_close - closeness[i]);
        }
        /* Max for star: (n-1)*(n-2)/(2n-3) for closeness */
        float8 close_max = (float8)(n - 1) * (n - 2) / (2.0 * n - 3.0);
        float8 close_centralization = (close_max > 1e-15) ? close_sum_diff / close_max : 0.0;

        /* Betweenness centralization */
        float8 max_betw = 0;
        float8 betw_sum_diff = 0;
        for (i = 0; i < n; i++) {
            if (betweenness[i] > max_betw) max_betw = betweenness[i];
        }
        for (i = 0; i < n; i++) {
            betw_sum_diff += (max_betw - betweenness[i]);
        }
        /* The star's sum of differences: (n-1) * (n-1)(n-2)/2 */
        float8 betw_max = (float8)(n - 1) * (n - 1) * (n - 2) / 2.0;
        float8 betw_centralization = (betw_max > 1e-15) ? betw_sum_diff / betw_max : 0.0;

        /* Clamp */
        if (deg_centralization > 1.0) deg_centralization = 1.0;
        if (close_centralization > 1.0) close_centralization = 1.0;
        if (betw_centralization > 1.0) betw_centralization = 1.0;

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        cstate = palloc(sizeof(CState));
        cstate->count = 3;
        cstate->call_idx = 0;
        cstate->entries = palloc(3 * sizeof(CentralizationEntry));

        cstate->entries[0].metric = pstrdup("degree_centralization");
        cstate->entries[0].value = deg_centralization;
        cstate->entries[1].metric = pstrdup("closeness_centralization");
        cstate->entries[1].value = close_centralization;
        cstate->entries[2].metric = pstrdup("betweenness_centralization");
        cstate->entries[2].value = betw_centralization;

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = cstate;

        MemoryContextSwitchTo(oldcontext);
    }

percall:
    funcctx = SRF_PERCALL_SETUP();
    cstate = (CState *) funcctx->user_fctx;

    if (cstate->call_idx < cstate->count) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        int idx = cstate->call_idx++;

        values[0] = CStringGetTextDatum(cstate->entries[idx].metric);
        values[1] = Float8GetDatum(cstate->entries[idx].value);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
