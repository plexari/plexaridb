/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Centrality Ranking
 * ===================
 * Unified centrality ranking combining multiple measures.
 *
 * Provides a composite centrality score by normalizing and combining:
 * - Degree centrality (connectivity)
 * - Closeness centrality (accessibility)
 * - Betweenness centrality (brokerage)
 *
 * Also provides per-node centrality profiles.
 *
 * Use Cases:
 * - Identify most important/influential nodes
 * - Key player detection in social networks
 * - Critical infrastructure identification
 * - Network vulnerability assessment
 *
 * References:
 * - Freeman (1977): "A set of measures of centrality based on betweenness"
 * - Borgatti (2005): "Centrality and network flow"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/memutils.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <math.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */

PG_FUNCTION_INFO_V1(pdb_centrality_ranking);
PG_FUNCTION_INFO_V1(pdb_top_nodes);

typedef struct CRResult {
    int64 node_id;
    float8 degree_c;
    float8 closeness_c;
    float8 betweenness_c;
    float8 composite;
    int32 rank;
} CRResult;

typedef struct CRState {
    CRResult *results;
    int32 count;
} CRState;

/*
 * BFS shortest paths from source for betweenness calculation.
 */
static void
bfs_paths(int32 src, int32 node_count, int64 *edge_from, int64 *edge_to,
          int32 edge_count, int64 *node_ids, int32 *dist, int32 *sigma)
{
    int32 *queue;
    int32 q_front = 0, q_back = 0;
    int i, j;

    queue = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

    for (i = 0; i < node_count; i++) {
        dist[i] = -1;
        sigma[i] = 0;
    }
    dist[src] = 0;
    sigma[src] = 1;
    queue[q_back++] = src;

    while (q_front < q_back) {
        int32 u = queue[q_front++];
        int64 u_id = node_ids[u];

        for (i = 0; i < edge_count; i++) {
            int64 nbr_id = -1;
            int32 nbr_idx = -1;
            CHECK_FOR_INTERRUPTS();

            if (edge_from[i] == u_id)
                nbr_id = edge_to[i];
            else if (edge_to[i] == u_id)
                nbr_id = edge_from[i];
            else
                continue;

            for (j = 0; j < node_count; j++) {
                if (node_ids[j] == nbr_id) {
                    nbr_idx = j;
                    break;
                }
            }

            if (nbr_idx < 0) continue;

            if (dist[nbr_idx] < 0) {
                dist[nbr_idx] = dist[u] + 1;
                queue[q_back++] = nbr_idx;
                sigma[nbr_idx] = sigma[u];
            } else if (dist[nbr_idx] == dist[u] + 1) {
                sigma[nbr_idx] += sigma[u];
            }
        }
    }

    pfree(queue);
}

/*
 * pdb_centrality_ranking
 *
 * Compute unified centrality ranking for all nodes.
 *
 * Returns:
 *   SET OF (node_id, degree_centrality, closeness_centrality,
 *           betweenness_centrality, composite_score, rank)
 */
Datum
pdb_centrality_ranking(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        MemoryContext caller_ctx;
        TupleDesc tupdesc;
        int64 *node_ids;
        int32 node_count;
        int32 *degrees;
        int64 *edge_from, *edge_to;
        int32 edge_count;
        float8 *degree_c, *closeness_c, *betweenness_c, *composite;
        int32 *dist, *sigma;
        float8 *delta;
        float8 max_degree = 0, max_closeness = 0, max_betweenness = 0;
        CRResult *results;
        CRState *state;
        int i, j, ret;
        int gid = get_current_graph_id();
        StringInfoData q;

        funcctx = SRF_FIRSTCALL_INIT();
        caller_ctx = CurrentMemoryContext;

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&q,
            "ORDER BY n.node_id");
        ret = SPI_execute(q.data, true, 0);
        pfree(q.data);
        if (ret != SPI_OK_SELECT)
            elog(ERROR, "Failed to fetch nodes");

        node_count = SPI_processed;
        if (node_count == 0) {
            SPI_finish();
            funcctx->max_calls = 0;
            SRF_RETURN_DONE(funcctx);
        }

        node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
        degrees = (int32 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        for (i = 0; i < node_count; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
        }

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node "
            "FROM pdb_edges_undirected e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        ret = SPI_execute(q.data, true, 0);
        pfree(q.data);

        edge_count = (ret == SPI_OK_SELECT) ? SPI_processed : 0;
        edge_from = (int64 *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(int64), MCXT_ALLOC_HUGE);
        edge_to = (int64 *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(int64), MCXT_ALLOC_HUGE);

        if (ret == SPI_OK_SELECT) {
            for (i = 0; i < edge_count; i++) {
                bool isnull;
                HeapTuple tuple = SPI_tuptable->vals[i];
                CHECK_FOR_INTERRUPTS();
                edge_from[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
                edge_to[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));

                /* The view holds each relationship once from each end, so a row adds
                 * to its from end's degree only. */
                for (j = 0; j < node_count; j++) {
                    if (node_ids[j] == edge_from[i]) degrees[j]++;
                }
            }
        }

        SPI_finish();

        /* Compute centrality measures */
        degree_c = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        closeness_c = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        betweenness_c = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        composite = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        dist = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
        sigma = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
        delta = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE);

        /* Degree centrality */
        for (i = 0; i < node_count; i++) {
            degree_c[i] = (node_count > 1) ? (float8)degrees[i] / (node_count - 1) : 0.0;
        }

        /* Closeness + Betweenness (Brandes' algorithm) */
        for (i = 0; i < node_count; i++) {
            int32 reachable = 0;
            float8 total_dist = 0.0;

            CHECK_FOR_INTERRUPTS();

            bfs_paths(i, node_count, edge_from, edge_to, edge_count, node_ids, dist, sigma);

            /* Closeness: 1 / avg_distance */
            for (j = 0; j < node_count; j++) {
                if (dist[j] > 0) {
                    total_dist += dist[j];
                    reachable++;
                }
            }
            if (reachable > 0 && total_dist > 0)
                closeness_c[i] = (float8)reachable / total_dist;

            /* Betweenness accumulation */
            memset(delta, 0, node_count * sizeof(float8));

            /* Process nodes in reverse BFS order */
            {
                int32 *order = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
                int32 order_count = 0;

                /* BFS order */
                for (j = 0; j < node_count; j++)
                    if (dist[j] >= 0) order[order_count++] = j;

                /* Sort by distance descending */
                {
                    int32 a, b;
                    for (a = 0; a < order_count - 1; a++) {
                        CHECK_FOR_INTERRUPTS();
                        for (b = a + 1; b < order_count; b++) {
                            if (dist[order[a]] < dist[order[b]]) {
                                int32 tmp = order[a];
                                order[a] = order[b];
                                order[b] = tmp;
                            }
                        }
                    }
                }

                /* Back-propagate */
                for (j = 0; j < order_count; j++) {
                    int32 w = order[j];
                    int64 w_id = node_ids[w];
                    int k;

                    if (w == i) continue;

                    for (k = 0; k < edge_count; k++) {
                        int64 v_id = -1;
                        int32 v_idx = -1;
                        CHECK_FOR_INTERRUPTS();

                        if (edge_from[k] == w_id)
                            v_id = edge_to[k];
                        else if (edge_to[k] == w_id)
                            v_id = edge_from[k];
                        else
                            continue;

                        /* Find v_idx */
                        {
                            int m;
                            for (m = 0; m < node_count; m++) {
                                if (node_ids[m] == v_id) {
                                    v_idx = m;
                                    break;
                                }
                            }
                        }

                        if (v_idx >= 0 && dist[v_idx] == dist[w] - 1 && sigma[w] > 0) {
                            delta[v_idx] += ((float8)sigma[v_idx] / sigma[w]) * (1.0 + delta[w]);
                        }
                    }

                    if (w != i)
                        betweenness_c[w] += delta[w];
                }

                pfree(order);
            }
        }

        /* Normalize betweenness */
        if (node_count > 2) {
            float8 norm = 2.0 / ((node_count - 1) * (node_count - 2));
            for (i = 0; i < node_count; i++)
                betweenness_c[i] *= norm;
        }

        /* Find max values for normalization */
        for (i = 0; i < node_count; i++) {
            if (degree_c[i] > max_degree) max_degree = degree_c[i];
            if (closeness_c[i] > max_closeness) max_closeness = closeness_c[i];
            if (betweenness_c[i] > max_betweenness) max_betweenness = betweenness_c[i];
        }

        /* Composite score: equal weight normalized combination */
        for (i = 0; i < node_count; i++) {
            float8 d = (max_degree > 0) ? degree_c[i] / max_degree : 0;
            float8 c = (max_closeness > 0) ? closeness_c[i] / max_closeness : 0;
            float8 b = (max_betweenness > 0) ? betweenness_c[i] / max_betweenness : 0;
            composite[i] = (d + c + b) / 3.0;
        }

        /* Build results and sort by composite descending */
        results = (CRResult *) palloc_extended(node_count * sizeof(CRResult), MCXT_ALLOC_HUGE);
        for (i = 0; i < node_count; i++) {
            results[i].node_id = node_ids[i];
            results[i].degree_c = degree_c[i];
            results[i].closeness_c = closeness_c[i];
            results[i].betweenness_c = betweenness_c[i];
            results[i].composite = composite[i];
        }

        /* Sort by composite descending */
        for (i = 0; i < node_count - 1; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = i + 1; j < node_count; j++) {
                if (results[j].composite > results[i].composite) {
                    CRResult tmp = results[i];
                    results[i] = results[j];
                    results[j] = tmp;
                }
            }
        }

        for (i = 0; i < node_count; i++)
            results[i].rank = i + 1;

        /* Store in multi_call context */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = (CRState *) palloc(sizeof(CRState));
        state->count = node_count;
        state->results = (CRResult *) palloc_extended(node_count * sizeof(CRResult), MCXT_ALLOC_HUGE);
        memcpy(state->results, results, node_count * sizeof(CRResult));

        tupdesc = CreateTemplateTupleDesc(6);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "degree_centrality", FLOAT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 3, "closeness_centrality", FLOAT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 4, "betweenness_centrality", FLOAT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 5, "composite_score", FLOAT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 6, "rank", INT4OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->user_fctx = state;
        funcctx->max_calls = node_count;

        MemoryContextSwitchTo(oldcontext);

        pfree(results);
        pfree(delta);
        pfree(sigma);
        pfree(dist);
        pfree(composite);
        pfree(betweenness_c);
        pfree(closeness_c);
        pfree(degree_c);
        pfree(edge_from);
        pfree(edge_to);
        pfree(degrees);
        pfree(node_ids);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[6];
        bool nulls[6] = {false, false, false, false, false, false};
        HeapTuple tuple;
        CRState *state = (CRState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int64GetDatum(state->results[idx].node_id);
        values[1] = Float8GetDatum(state->results[idx].degree_c);
        values[2] = Float8GetDatum(state->results[idx].closeness_c);
        values[3] = Float8GetDatum(state->results[idx].betweenness_c);
        values[4] = Float8GetDatum(state->results[idx].composite);
        values[5] = Int32GetDatum(state->results[idx].rank);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_top_nodes
 *
 * Quick function to get the top-k most central nodes.
 * Uses degree centrality only for speed.
 *
 * Parameters:
 *   k: number of nodes to return (default 10)
 *
 * Returns:
 *   SET OF (node_id BIGINT, degree INTEGER, rank INTEGER)
 */
Datum
pdb_top_nodes(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        MemoryContext caller_ctx;
        TupleDesc tupdesc;
        int32 k = PG_NARGS() > 0 ? PG_GETARG_INT32(0) : 10;
        int64 *node_ids;
        int32 node_count;
        int32 *degrees;
        int32 result_count;
        int64 *result_ids;
        int32 *result_degs, *result_ranks;
        int i, j, ret;
        int gid = get_current_graph_id();
        StringInfoData q;

        funcctx = SRF_FIRSTCALL_INIT();
        caller_ctx = CurrentMemoryContext;

        if (k < 1) k = 1;

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&q,
            "ORDER BY n.node_id");
        ret = SPI_execute(q.data, true, 0);
        pfree(q.data);
        if (ret != SPI_OK_SELECT)
            elog(ERROR, "Failed to fetch nodes");

        node_count = SPI_processed;
        if (node_count == 0) {
            SPI_finish();
            funcctx->max_calls = 0;
            SRF_RETURN_DONE(funcctx);
        }

        node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
        degrees = (int32 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        for (i = 0; i < node_count; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
        }

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node "
            "FROM pdb_edges_undirected e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        ret = SPI_execute(q.data, true, 0);
        pfree(q.data);

        if (ret == SPI_OK_SELECT) {
            for (i = 0; i < (int) SPI_processed; i++) {
                bool isnull;
                HeapTuple tuple = SPI_tuptable->vals[i];
                int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
                CHECK_FOR_INTERRUPTS();

                /* The view holds each relationship once from each end, so a row adds
                 * to its from end's degree only. */
                for (j = 0; j < node_count; j++) {
                    if (node_ids[j] == from_id) degrees[j]++;
                }
            }
        }

        SPI_finish();

        /* Selection sort for top-k */
        result_count = (k < node_count) ? k : node_count;

        for (i = 0; i < result_count; i++) {
            int32 max_idx = i;
            CHECK_FOR_INTERRUPTS();
            for (j = i + 1; j < node_count; j++) {
                if (degrees[j] > degrees[max_idx])
                    max_idx = j;
            }
            if (max_idx != i) {
                int64 tmp_id = node_ids[i]; node_ids[i] = node_ids[max_idx]; node_ids[max_idx] = tmp_id;
                int32 tmp_deg = degrees[i]; degrees[i] = degrees[max_idx]; degrees[max_idx] = tmp_deg;
            }
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        result_ids = (int64 *) palloc_extended(result_count * sizeof(int64), MCXT_ALLOC_HUGE);
        result_degs = (int32 *) palloc_extended(result_count * sizeof(int32), MCXT_ALLOC_HUGE);
        result_ranks = (int32 *) palloc_extended(result_count * sizeof(int32), MCXT_ALLOC_HUGE);

        for (i = 0; i < result_count; i++) {
            result_ids[i] = node_ids[i];
            result_degs[i] = degrees[i];
            result_ranks[i] = i + 1;
        }

        tupdesc = CreateTemplateTupleDesc(3);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "degree", INT4OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 3, "rank", INT4OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        {
            void **ctx = (void **) palloc(3 * sizeof(void *));
            ctx[0] = result_ids;
            ctx[1] = result_degs;
            ctx[2] = result_ranks;
            funcctx->user_fctx = ctx;
        }
        funcctx->max_calls = result_count;

        MemoryContextSwitchTo(oldcontext);

        pfree(degrees);
        pfree(node_ids);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        void **ctx = (void **) funcctx->user_fctx;
        int64 *ids = (int64 *) ctx[0];
        int32 *degs = (int32 *) ctx[1];
        int32 *ranks = (int32 *) ctx[2];
        int32 idx = funcctx->call_cntr;

        values[0] = Int64GetDatum(ids[idx]);
        values[1] = Int32GetDatum(degs[idx]);
        values[2] = Int32GetDatum(ranks[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
