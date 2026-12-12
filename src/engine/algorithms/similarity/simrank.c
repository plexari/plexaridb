/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * SimRank - Structural Node Similarity
 * ======================================
 * Compute pairwise structural similarity between nodes based on
 * the intuition that "two nodes are similar if they are related
 * to similar nodes."
 *
 * SimRank(a, b) = C / (|N(a)| * |N(b)|) * sum_{i in N(a)} sum_{j in N(b)} SimRank(i, j)
 * SimRank(a, a) = 1
 *
 * where C is a decay factor (default 0.8) and N(x) is the neighbor set.
 *
 * Algorithm: iterate the recurrence a fixed number of times
 * (max_iterations); there is no convergence test.
 *
 * Complexity: O(V^2 * d^2 * iterations) where d = average degree
 *
 * Use Cases:
 * - Recommendation systems (find structurally similar items)
 * - Duplicate detection
 * - Role discovery in social networks
 * - Entity resolution
 *
 * References:
 * - Jeh & Widom (2002): "SimRank: A measure of structural-context similarity"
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
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_simrank);
PG_FUNCTION_INFO_V1(pdb_simrank_pair);

typedef struct SREdge {
    int32 from_idx;
    int32 to_idx;
} SREdge;

typedef struct SRState {
    int64 *from_ids;
    int64 *to_ids;
    float8 *scores;
    int32 count;
} SRState;

/*
 * Get neighbors of node_idx into a pre-allocated array.
 * Returns neighbor count.
 */
static int32
get_neighbors(int32 node_idx, SREdge *edges, int32 edge_count,
              int32 *neighbors, int32 max_neighbors)
{
    int32 count = 0;
    int i;

    for (i = 0; i < edge_count && count < max_neighbors; i++) {
        /* Skip dangling edges where one endpoint is not in pdb_nodes.
         * Using a -1 index would cause out-of-bounds memory access
         * in the SimRank matrix. */
        if (edges[i].from_idx < 0 || edges[i].to_idx < 0)
            continue;
        if (edges[i].from_idx == node_idx)
            neighbors[count++] = edges[i].to_idx;
        else if (edges[i].to_idx == node_idx)
            neighbors[count++] = edges[i].from_idx;
    }
    return count;
}

/*
 * pdb_simrank
 *
 * Compute SimRank similarity between all pairs of nodes.
 * Only returns pairs with similarity > threshold.
 *
 * Parameters:
 *   decay: DOUBLE PRECISION - decay factor (default 0.8)
 *   max_iterations: INTEGER - maximum iterations (default 10)
 *   threshold: DOUBLE PRECISION - minimum similarity to report (default 0.01)
 *
 * Returns:
 *   SET OF (node_a BIGINT, node_b BIGINT, similarity DOUBLE PRECISION)
 */
Datum
pdb_simrank(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        MemoryContext caller_ctx;
        TupleDesc tupdesc;
        float8 decay = PG_NARGS() > 0 ? PG_GETARG_FLOAT8(0) : 0.8;
        int32 max_iter = PG_NARGS() > 1 ? PG_GETARG_INT32(1) : 10;
        float8 threshold = PG_NARGS() > 2 ? PG_GETARG_FLOAT8(2) : 0.01;
        int64 *node_ids;
        int32 node_count;
        SREdge *edges;
        int32 edge_count;
        float8 *sim, *sim_new;
        int32 *neighbors_a, *neighbors_b;
        int32 result_count = 0;
        int32 result_cap;
        int64 *from_res, *to_res;
        float8 *score_res;
        int i, j, iter, ret;
        SRState *state;

        funcctx = SRF_FIRSTCALL_INIT();
        caller_ctx = CurrentMemoryContext;

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        int gid = get_current_graph_id();
        {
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
            funcctx->max_calls = 0;
            SRF_RETURN_DONE(funcctx);
        }

        node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < node_count; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
        }

        {
            StringInfoData eq;
            initStringInfo(&eq);
            appendStringInfoString(&eq,
                "SELECT e.from_node, e.to_node "
                "FROM pdb_edges_undirected e ");
            pdb_scope_join(&eq, "e", PDB_SCOPE_EDGE, gid);
            ret = SPI_execute(eq.data, true, 0);
            pfree(eq.data);
        }

        edge_count = (ret == SPI_OK_SELECT) ? SPI_processed : 0;
        edges = (SREdge *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(SREdge), MCXT_ALLOC_HUGE);

        if (ret == SPI_OK_SELECT) {
            for (i = 0; i < edge_count; i++) {
                bool isnull;
                HeapTuple tuple = SPI_tuptable->vals[i];
                int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
                int64 to_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
                CHECK_FOR_INTERRUPTS();

                edges[i].from_idx = -1;
                edges[i].to_idx = -1;

                for (j = 0; j < node_count; j++) {
                    if (node_ids[j] == from_id) edges[i].from_idx = j;
                    if (node_ids[j] == to_id) edges[i].to_idx = j;
                }
            }
        }

        SPI_finish();

        /* Initialize SimRank matrix */
        sim = (float8 *) pdb_dense_alloc(CurrentMemoryContext, node_count, sizeof(float8), true, "pdb_simrank");
        sim_new = (float8 *) pdb_dense_alloc(CurrentMemoryContext, node_count, sizeof(float8), true, "pdb_simrank");
        neighbors_a = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
        neighbors_b = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

        /* SimRank(a, a) = 1 */
        for (i = 0; i < node_count; i++)
            sim[i * node_count + i] = 1.0;

        /* Iterate */
        for (iter = 0; iter < max_iter; iter++) {
            CHECK_FOR_INTERRUPTS();

            /* Copy current to new */
            memcpy(sim_new, sim, pdb_dense_bytes(node_count, sizeof(float8), "pdb_simrank"));

            for (i = 0; i < node_count; i++) {
                int32 deg_a = get_neighbors(i, edges, edge_count, neighbors_a, node_count);
                if (deg_a == 0) continue;

                for (j = i + 1; j < node_count; j++) {
                    int32 deg_b = get_neighbors(j, edges, edge_count, neighbors_b, node_count);
                    float8 sum = 0.0;
                    int a, b;

                    if (deg_b == 0) continue;

                    for (a = 0; a < deg_a; a++) {
                        CHECK_FOR_INTERRUPTS();
                        for (b = 0; b < deg_b; b++) {
                            int32 na = neighbors_a[a];
                            int32 nb = neighbors_b[b];
                            sum += sim[na * node_count + nb];
                        }
                    }

                    sim_new[i * node_count + j] = decay * sum / ((float8)deg_a * deg_b);
                    sim_new[j * node_count + i] = sim_new[i * node_count + j];
                }
            }

            /* Ensure diagonal stays 1 */
            for (i = 0; i < node_count; i++)
                sim_new[i * node_count + i] = 1.0;

            /* Swap */
            {
                float8 *tmp = sim;
                sim = sim_new;
                sim_new = tmp;
            }
        }

        /* Collect results above threshold */
        result_cap = node_count * (node_count - 1) / 2;
        from_res = (int64 *) palloc(Max(result_cap, 1) * sizeof(int64));
        to_res = (int64 *) palloc(Max(result_cap, 1) * sizeof(int64));
        score_res = (float8 *) palloc(Max(result_cap, 1) * sizeof(float8));

        for (i = 0; i < node_count; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = i + 1; j < node_count; j++) {
                float8 s = sim[i * node_count + j];
                if (s > threshold && result_count < result_cap) {
                    from_res[result_count] = node_ids[i];
                    to_res[result_count] = node_ids[j];
                    score_res[result_count] = s;
                    result_count++;
                }
            }
        }

        /* Store results */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = (SRState *) palloc(sizeof(SRState));
        state->count = result_count;
        state->from_ids = (int64 *) palloc_extended(Max(result_count, 1) * sizeof(int64), MCXT_ALLOC_HUGE);
        state->to_ids = (int64 *) palloc_extended(Max(result_count, 1) * sizeof(int64), MCXT_ALLOC_HUGE);
        state->scores = (float8 *) palloc_extended(Max(result_count, 1) * sizeof(float8), MCXT_ALLOC_HUGE);

        memcpy(state->from_ids, from_res, result_count * sizeof(int64));
        memcpy(state->to_ids, to_res, result_count * sizeof(int64));
        memcpy(state->scores, score_res, result_count * sizeof(float8));

        tupdesc = CreateTemplateTupleDesc(3);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_a", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "node_b", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 3, "similarity", FLOAT8OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->user_fctx = state;
        funcctx->max_calls = result_count;

        MemoryContextSwitchTo(oldcontext);

        pfree(sim);
        pfree(sim_new);
        pfree(neighbors_a);
        pfree(neighbors_b);
        pfree(from_res);
        pfree(to_res);
        pfree(score_res);
        pfree(edges);
        pfree(node_ids);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        SRState *state = (SRState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int64GetDatum(state->from_ids[idx]);
        values[1] = Int64GetDatum(state->to_ids[idx]);
        values[2] = Float8GetDatum(state->scores[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_simrank_pair
 *
 * Compute SimRank similarity between two specific nodes.
 *
 * Parameters:
 *   node_a_id, node_b_id: the two nodes
 *   decay: DOUBLE PRECISION - decay factor (default 0.8)
 *   max_iterations: INTEGER - max iterations (default 10)
 *
 * Returns:
 *   DOUBLE PRECISION - SimRank similarity (0 to 1).
 */
Datum
pdb_simrank_pair(PG_FUNCTION_ARGS)
{
    int64 node_a_id = PG_GETARG_INT64(0);
    int64 node_b_id = PG_GETARG_INT64(1);
    float8 decay = PG_NARGS() > 2 ? PG_GETARG_FLOAT8(2) : 0.8;
    int32 max_iter = PG_NARGS() > 3 ? PG_GETARG_INT32(3) : 10;
    MemoryContext caller_ctx;
    int64 *node_ids;
    int32 node_count;
    SREdge *edges;
    int32 edge_count;
    int32 node_a_idx = -1, node_b_idx = -1;
    float8 *sim, *sim_new;
    int32 *neighbors_a, *neighbors_b;
    float8 result;
    int i, j, iter, ret;

    if (node_a_id == node_b_id)
        PG_RETURN_FLOAT8(1.0);

    caller_ctx = CurrentMemoryContext;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    int gid2 = get_current_graph_id();
    {
        StringInfoData nq2;
        initStringInfo(&nq2);
        appendStringInfoString(&nq2,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&nq2, "n", PDB_SCOPE_NODE, gid2);
        appendStringInfoString(&nq2,
            "ORDER BY n.node_id");
        ret = SPI_execute(nq2.data, true, 0);
        pfree(nq2.data);
    }
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "Failed to fetch nodes");

    node_count = SPI_processed;
    if (node_count == 0) {
        SPI_finish();
        PG_RETURN_FLOAT8(0.0);
    }

    node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
        if (node_ids[i] == node_a_id) node_a_idx = i;
        if (node_ids[i] == node_b_id) node_b_idx = i;
    }

    if (node_a_idx < 0 || node_b_idx < 0) {
        SPI_finish();
        PG_RETURN_FLOAT8(0.0);
    }

    {
        StringInfoData eq2;
        initStringInfo(&eq2);
        appendStringInfoString(&eq2,
            "SELECT e.from_node, e.to_node "
            "FROM pdb_edges_undirected e ");
        pdb_scope_join(&eq2, "e", PDB_SCOPE_EDGE, gid2);
        ret = SPI_execute(eq2.data, true, 0);
        pfree(eq2.data);
    }

    edge_count = (ret == SPI_OK_SELECT) ? SPI_processed : 0;
    edges = (SREdge *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(SREdge), MCXT_ALLOC_HUGE);

    if (ret == SPI_OK_SELECT) {
        for (i = 0; i < edge_count; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            int64 to_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
            CHECK_FOR_INTERRUPTS();

            edges[i].from_idx = -1;
            edges[i].to_idx = -1;

            for (j = 0; j < node_count; j++) {
                if (node_ids[j] == from_id) edges[i].from_idx = j;
                if (node_ids[j] == to_id) edges[i].to_idx = j;
            }
        }
    }

    SPI_finish();

    /* Full SimRank computation (for correctness, compute full matrix) */
    sim = (float8 *) pdb_dense_alloc(CurrentMemoryContext, node_count, sizeof(float8), true, "pdb_simrank_pair");
    sim_new = (float8 *) pdb_dense_alloc(CurrentMemoryContext, node_count, sizeof(float8), true, "pdb_simrank_pair");
    neighbors_a = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
    neighbors_b = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

    for (i = 0; i < node_count; i++)
        sim[i * node_count + i] = 1.0;

    for (iter = 0; iter < max_iter; iter++) {
        CHECK_FOR_INTERRUPTS();

        memcpy(sim_new, sim, pdb_dense_bytes(node_count, sizeof(float8), "pdb_simrank_pair"));

        for (i = 0; i < node_count; i++) {
            int32 deg_a = get_neighbors(i, edges, edge_count, neighbors_a, node_count);
            if (deg_a == 0) continue;

            for (j = i + 1; j < node_count; j++) {
                int32 deg_b = get_neighbors(j, edges, edge_count, neighbors_b, node_count);
                float8 sum = 0.0;
                int a, b;

                if (deg_b == 0) continue;

                for (a = 0; a < deg_a; a++) {
                    CHECK_FOR_INTERRUPTS();
                    for (b = 0; b < deg_b; b++) {
                        sum += sim[neighbors_a[a] * node_count + neighbors_b[b]];
                    }
                }

                sim_new[i * node_count + j] = decay * sum / ((float8)deg_a * deg_b);
                sim_new[j * node_count + i] = sim_new[i * node_count + j];
            }
        }

        for (i = 0; i < node_count; i++)
            sim_new[i * node_count + i] = 1.0;

        {
            float8 *tmp = sim;
            sim = sim_new;
            sim_new = tmp;
        }
    }

    result = sim[node_a_idx * node_count + node_b_idx];

    pfree(sim);
    pfree(sim_new);
    pfree(neighbors_a);
    pfree(neighbors_b);
    pfree(edges);
    pfree(node_ids);

    PG_RETURN_FLOAT8(result);
}
