/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Random Walk with Restart (Personalized PageRank)
 * ==================================================
 * Compute node proximity scores via random walk with restart.
 *
 * At each step, either:
 * - With probability (1-alpha): move to a random neighbor
 * - With probability alpha: restart from the source node
 *
 * The stationary distribution gives proximity/relevance scores
 * relative to the source node. This is equivalent to Personalized PageRank.
 *
 * Use Cases:
 * - Friend recommendation in social networks
 * - Related item suggestion
 * - Node proximity / relevance scoring
 * - Local community detection
 *
 * References:
 * - Tong, Faloutsos, Pan (2006): "Fast Random Walk with Restart"
 * - Haveliwala (2002): "Topic-Sensitive PageRank"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/memutils.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"
#include <math.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */

PG_FUNCTION_INFO_V1(pdb_random_walk_restart);
PG_FUNCTION_INFO_V1(pdb_personalized_pagerank);

typedef struct RWRResult {
    int64 node_id;
    float8 score;
} RWRResult;

typedef struct RWRState {
    RWRResult *results;
    int32 count;
} RWRState;

/*
 * pdb_random_walk_restart
 *
 * Simulate random walk with restart from a source node, edges followed in
 * both directions.  Returns visit frequency as proximity scores.  The
 * walk's random numbers come from a generator seeded by source_id, so the
 * same call on the same graph returns the same scores.
 *
 * Parameters:
 *   source_id: starting/restart node
 *   num_steps: total walk steps (default 10000)
 *   restart_prob: probability of restarting (default 0.15)
 *   top_k: number of results to return (default 10)
 *
 * Returns:
 *   SET OF (node_id BIGINT, score DOUBLE PRECISION)
 */
Datum
pdb_random_walk_restart(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        MemoryContext caller_ctx;
        TupleDesc tupdesc;
        int64 source_id = PG_GETARG_INT64(0);
        int32 num_steps = PG_NARGS() > 1 ? PG_GETARG_INT32(1) : 10000;
        float8 restart_prob = PG_NARGS() > 2 ? PG_GETARG_FLOAT8(2) : 0.15;
        int32 top_k = PG_NARGS() > 3 ? PG_GETARG_INT32(3) : 10;
        int64 *node_ids;
        int32 node_count;
        int64 *edge_from, *edge_to;
        int32 edge_count;
        int32 source_idx = -1;
        int32 *visit_count;
        int32 current_idx;
        uint32 rng_state;
        int32 result_count;
        RWRState *state;
        int i, j, ret;

        funcctx = SRF_FIRSTCALL_INIT();
        caller_ctx = CurrentMemoryContext;

        if (num_steps < 100) num_steps = 100;
        if (num_steps > 1000000) num_steps = 1000000;
        if (restart_prob < 0.01) restart_prob = 0.01;
        if (restart_prob > 0.99) restart_prob = 0.99;
        if (top_k < 1) top_k = 1;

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
            if (node_ids[i] == source_id) source_idx = i;
        }

        if (source_idx < 0) {
            SPI_finish();
            pfree(node_ids);
            funcctx->max_calls = 0;
            SRF_RETURN_DONE(funcctx);
        }

        {
            StringInfoData eq;
            int gid = get_current_graph_id();
            initStringInfo(&eq);
            appendStringInfoString(&eq,
                "SELECT e.from_node, e.to_node "
                "FROM pdb_edges e ");
            pdb_scope_join(&eq, "e", PDB_SCOPE_EDGE, gid);
            ret = SPI_execute(eq.data, true, 0);
            pfree(eq.data);
        }

        edge_count = (ret == SPI_OK_SELECT) ? SPI_processed : 0;
        edge_from = (int64 *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(int64), MCXT_ALLOC_HUGE);
        edge_to = (int64 *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(int64), MCXT_ALLOC_HUGE);

        if (ret == SPI_OK_SELECT) {
            for (i = 0; i < edge_count; i++) {
                bool isnull;
                HeapTuple tuple = SPI_tuptable->vals[i];
                edge_from[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
                edge_to[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
            }
        }

        SPI_finish();

        /* Simulate random walk with restart */
        visit_count = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        current_idx = source_idx;
        rng_state = (uint32) (12345 + (uint64) source_id + ((uint64) source_id >> 32));

        for (i = 0; i < num_steps; i++) {
            int64 current_id;
            int32 *neighbors;
            int32 nbr_count = 0;

            if (i % 10000 == 0) CHECK_FOR_INTERRUPTS();

            visit_count[current_idx]++;

            /* Restart? */
            {
                float8 r = (float8)((rng_state = rng_state * 1103515245 + 12345) >> 16 & 0x7FFF) / 32767.0;
                if (r < restart_prob) {
                    current_idx = source_idx;
                    continue;
                }
            }

            /* Find neighbors of current node */
            current_id = node_ids[current_idx];
            neighbors = (int32 *) palloc_extended(Max(edge_count, 1) * sizeof(int32), MCXT_ALLOC_HUGE);

            for (j = 0; j < edge_count; j++) {
                int64 nbr_id = -1;
                CHECK_FOR_INTERRUPTS();
                if (edge_from[j] == current_id)
                    nbr_id = edge_to[j];
                else if (edge_to[j] == current_id)
                    nbr_id = edge_from[j];

                if (nbr_id >= 0) {
                    int k;
                    for (k = 0; k < node_count; k++) {
                        if (node_ids[k] == nbr_id) {
                            neighbors[nbr_count++] = k;
                            break;
                        }
                    }
                }
            }

            if (nbr_count > 0) {
                int32 rand_idx = ((rng_state = rng_state * 1103515245 + 12345) >> 16 & 0x7FFF) % nbr_count;
                current_idx = neighbors[rand_idx];
            } else {
                current_idx = source_idx; /* dead end, restart */
            }

            pfree(neighbors);
        }

        /* Build sorted results */
        if (top_k > node_count) top_k = node_count;
        result_count = top_k;

        /* Selection sort for top_k */
        {
            int32 *sorted_idx = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
            for (i = 0; i < node_count; i++) sorted_idx[i] = i;

            for (i = 0; i < result_count; i++) {
                int32 max_pos = i;
                CHECK_FOR_INTERRUPTS();
                for (j = i + 1; j < node_count; j++) {
                    if (visit_count[sorted_idx[j]] > visit_count[sorted_idx[max_pos]])
                        max_pos = j;
                }
                if (max_pos != i) {
                    int32 tmp = sorted_idx[i];
                    sorted_idx[i] = sorted_idx[max_pos];
                    sorted_idx[max_pos] = tmp;
                }
            }

            /* Filter zero-visit nodes */
            while (result_count > 0 && visit_count[sorted_idx[result_count - 1]] == 0)
                result_count--;

            oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

            state = (RWRState *) palloc(sizeof(RWRState));
            state->count = result_count;
            state->results = (RWRResult *) palloc_extended(Max(result_count, 1) * sizeof(RWRResult), MCXT_ALLOC_HUGE);

            for (i = 0; i < result_count; i++) {
                state->results[i].node_id = node_ids[sorted_idx[i]];
                state->results[i].score = (float8)visit_count[sorted_idx[i]] / num_steps;
            }

            MemoryContextSwitchTo(oldcontext);
            pfree(sorted_idx);
        }

        /* The row descriptor is read on every later call, so it is built in
         * the multi-call context and not in this call's. */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
        tupdesc = CreateTemplateTupleDesc(2);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "score", FLOAT8OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        MemoryContextSwitchTo(oldcontext);

        funcctx->user_fctx = state;
        funcctx->max_calls = result_count;

        pfree(visit_count);
        pfree(edge_from);
        pfree(edge_to);
        pfree(node_ids);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        RWRState *state = (RWRState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int64GetDatum(state->results[idx].node_id);
        values[1] = Float8GetDatum(state->results[idx].score);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_personalized_pagerank
 *
 * Power iteration for personalized PageRank from a source node.
 * More accurate than simulation but slower for very large graphs.
 *
 * Parameters:
 *   source_id: personalization source
 *   damping: damping factor (default 0.85)
 *   max_iterations: convergence limit (default 50)
 *   tolerance: convergence threshold (default 0.0001)
 *   top_k: results to return (default 10)
 *
 * Returns:
 *   SET OF (node_id BIGINT, score DOUBLE PRECISION)
 */
Datum
pdb_personalized_pagerank(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        MemoryContext caller_ctx;
        TupleDesc tupdesc;
        int64 source_id = PG_GETARG_INT64(0);
        float8 damping = PG_NARGS() > 1 ? PG_GETARG_FLOAT8(1) : 0.85;
        int32 max_iter = PG_NARGS() > 2 ? PG_GETARG_INT32(2) : 50;
        float8 tol = PG_NARGS() > 3 ? PG_GETARG_FLOAT8(3) : 0.0001;
        int32 top_k = PG_NARGS() > 4 ? PG_GETARG_INT32(4) : 10;
        int64 *node_ids;
        int32 node_count;
        int32 *degrees;
        int32 *edge_from_idx, *edge_to_idx;
        int32 edge_count;
        int32 source_idx = -1;
        float8 *scores, *new_scores;
        int32 result_count;
        RWRState *state;
        int i, j, iter, ret;

        funcctx = SRF_FIRSTCALL_INIT();
        caller_ctx = CurrentMemoryContext;

        if (top_k < 1) top_k = 1;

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
        degrees = (int32 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        for (i = 0; i < node_count; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            if (node_ids[i] == source_id) source_idx = i;
        }

        if (source_idx < 0) {
            SPI_finish();
            pfree(node_ids);
            pfree(degrees);
            funcctx->max_calls = 0;
            SRF_RETURN_DONE(funcctx);
        }

        {
            StringInfoData eq;
            int gid = get_current_graph_id();
            initStringInfo(&eq);
            appendStringInfoString(&eq,
                "SELECT e.from_node, e.to_node "
                "FROM pdb_edges e ");
            pdb_scope_join(&eq, "e", PDB_SCOPE_EDGE, gid);
            ret = SPI_execute(eq.data, true, 0);
            pfree(eq.data);
        }

        edge_count = (ret == SPI_OK_SELECT) ? SPI_processed : 0;
        edge_from_idx = (int32 *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
        edge_to_idx = (int32 *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(int32), MCXT_ALLOC_HUGE);

        if (ret == SPI_OK_SELECT) {
            for (i = 0; i < edge_count; i++) {
                bool isnull;
                HeapTuple tuple = SPI_tuptable->vals[i];
                int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
                int64 to_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
                CHECK_FOR_INTERRUPTS();

                edge_from_idx[i] = -1;
                edge_to_idx[i] = -1;

                for (j = 0; j < node_count; j++) {
                    if (node_ids[j] == from_id) edge_from_idx[i] = j;
                    if (node_ids[j] == to_id) edge_to_idx[i] = j;
                }
            }

            /* Count degrees only over edges whose endpoints are both in the
             * node list.  Score distribution skips an edge with an endpoint
             * outside it, so counting that edge would lose probability mass
             * on every iteration. */
            for (i = 0; i < edge_count; i++) {
                if (edge_from_idx[i] >= 0 && edge_to_idx[i] >= 0) {
                    degrees[edge_from_idx[i]]++;
                    degrees[edge_to_idx[i]]++;
                }
            }
        }

        SPI_finish();

        /* Power iteration */
        scores = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        new_scores = (float8 *) palloc_extended(node_count * sizeof(float8), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        /* Initialize: all mass on source */
        scores[source_idx] = 1.0;

        for (iter = 0; iter < max_iter; iter++) {
            float8 diff = 0.0;

            CHECK_FOR_INTERRUPTS();

            memset(new_scores, 0, node_count * sizeof(float8));

            /* Distribute scores along edges */
            for (i = 0; i < edge_count; i++) {
                int32 u = edge_from_idx[i];
                int32 v = edge_to_idx[i];
                if (u >= 0 && v >= 0) {
                    if (degrees[u] > 0)
                        new_scores[v] += damping * scores[u] / degrees[u];
                    if (degrees[v] > 0)
                        new_scores[u] += damping * scores[v] / degrees[v];
                }
            }

            /* Add restart probability */
            for (i = 0; i < node_count; i++)
                new_scores[i] += (1.0 - damping) * (i == source_idx ? 1.0 : 0.0);

            /* Check convergence */
            for (i = 0; i < node_count; i++) {
                diff += fabs(new_scores[i] - scores[i]);
            }

            memcpy(scores, new_scores, node_count * sizeof(float8));

            if (diff < tol) break;
        }

        /* Build top_k results */
        if (top_k > node_count) top_k = node_count;
        result_count = top_k;

        {
            int32 *sorted_idx = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
            for (i = 0; i < node_count; i++) sorted_idx[i] = i;

            for (i = 0; i < result_count; i++) {
                int32 max_pos = i;
                CHECK_FOR_INTERRUPTS();
                for (j = i + 1; j < node_count; j++) {
                    if (scores[sorted_idx[j]] > scores[sorted_idx[max_pos]])
                        max_pos = j;
                }
                if (max_pos != i) {
                    int32 tmp = sorted_idx[i];
                    sorted_idx[i] = sorted_idx[max_pos];
                    sorted_idx[max_pos] = tmp;
                }
            }

            while (result_count > 0 && scores[sorted_idx[result_count - 1]] < 1e-10)
                result_count--;

            oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

            state = (RWRState *) palloc(sizeof(RWRState));
            state->count = result_count;
            state->results = (RWRResult *) palloc_extended(Max(result_count, 1) * sizeof(RWRResult), MCXT_ALLOC_HUGE);

            for (i = 0; i < result_count; i++) {
                state->results[i].node_id = node_ids[sorted_idx[i]];
                state->results[i].score = scores[sorted_idx[i]];
            }

            MemoryContextSwitchTo(oldcontext);
            pfree(sorted_idx);
        }

        /* The row descriptor is read on every later call, so it is built in
         * the multi-call context and not in this call's. */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
        tupdesc = CreateTemplateTupleDesc(2);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "score", FLOAT8OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        MemoryContextSwitchTo(oldcontext);

        funcctx->user_fctx = state;
        funcctx->max_calls = result_count;

        pfree(new_scores);
        pfree(scores);
        pfree(edge_from_idx);
        pfree(edge_to_idx);
        pfree(degrees);
        pfree(node_ids);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        RWRState *state = (RWRState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int64GetDatum(state->results[idx].node_id);
        values[1] = Float8GetDatum(state->results[idx].score);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
