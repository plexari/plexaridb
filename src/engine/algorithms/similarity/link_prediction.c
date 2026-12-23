/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Link Prediction Scoring
 * ========================
 * Compute combined link prediction scores for non-existing edges.
 *
 * Evaluates the likelihood of a future connection between two nodes
 * using multiple structural metrics:
 * - Common Neighbors count
 * - Jaccard coefficient
 * - Adamic-Adar index
 * - Preferential Attachment score
 * - Resource Allocation index
 *
 * These are combined into a weighted sum, which is not normalized: the
 * common-neighbor, Adamic-Adar and resource-allocation terms are
 * unbounded.
 *
 * Use Cases:
 * - Social network friend recommendation
 * - Knowledge graph completion
 * - Protein interaction prediction
 * - Citation network analysis
 *
 * References:
 * - Liben-Nowell & Kleinberg (2003): "The link prediction problem for social networks"
 * - Lu & Zhou (2011): "Link prediction in complex networks: A survey"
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

PG_FUNCTION_INFO_V1(pdb_link_prediction);
PG_FUNCTION_INFO_V1(pdb_link_prediction_pair);

typedef struct LPEdge {
    int32 from_idx;
    int32 to_idx;
} LPEdge;

typedef struct LPResult {
    int64 node_a;
    int64 node_b;
    float8 score;
} LPResult;

typedef struct LPState {
    LPResult *results;
    int32 count;
} LPState;

/*
 * Compute link prediction score between two nodes.
 */
static float8
compute_lp_score(int32 a, int32 b, bool *adj_matrix, int32 *degrees,
                 int32 node_count)
{
    int32 common = 0;
    float8 adamic_adar = 0.0;
    float8 resource_alloc = 0.0;
    float8 jaccard, pref_attach;
    float8 union_size;
    int i;

    /* Common neighbors + Adamic-Adar + Resource Allocation */
    for (i = 0; i < node_count; i++) {
        if (adj_matrix[a * node_count + i] && adj_matrix[b * node_count + i]) {
            common++;
            if (degrees[i] > 1)
                adamic_adar += 1.0 / log((float8)degrees[i]);
            if (degrees[i] > 0)
                resource_alloc += 1.0 / degrees[i];
        }
    }

    /* Jaccard */
    union_size = degrees[a] + degrees[b] - common;
    jaccard = (union_size > 0) ? (float8)common / union_size : 0.0;

    /* Preferential Attachment */
    pref_attach = (float8)degrees[a] * degrees[b];

    /* Composite score: Jaccard and Adamic-Adar weigh 0.3 each, resource
     * allocation 0.2, the common-neighbor count and log(1 + preferential
     * attachment) 0.1 each.  The sum is not normalized. */
    return 0.3 * jaccard + 0.3 * adamic_adar + 0.2 * resource_alloc +
           0.1 * (float8)common + 0.1 * log1p(pref_attach);
}

/*
 * pdb_link_prediction
 *
 * Predict missing links: for each non-existing edge, compute a
 * likelihood score. Returns the top-k most likely missing links.
 *
 * Parameters:
 *   top_k: INTEGER - number of predictions to return, 0 or more (default 10)
 *
 * Returns:
 *   SET OF (node_a BIGINT, node_b BIGINT, score DOUBLE PRECISION)
 */
Datum
pdb_link_prediction(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        MemoryContext caller_ctx;
        TupleDesc tupdesc;
        int32 top_k = PG_NARGS() > 0 ? PG_GETARG_INT32(0) : 10;
        int64 *node_ids;
        int32 node_count;
        LPEdge *edges;
        int32 edge_count;
        int32 *degrees;
        bool *adj_matrix;
        LPResult *candidates;
        int32 candidate_count = 0;
        int32 result_count;
        int i, j, ret;
        LPState *state;

        funcctx = SRF_FIRSTCALL_INIT();
        caller_ctx = CurrentMemoryContext;

        /* top_k becomes the number of rows copied to the result. */
        if (top_k < 0)
            ereport(ERROR,
                    (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                     errmsg("link_prediction: top_k must not be negative")));

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        int gid = get_current_graph_id();
        StringInfoData nq_lp;
        initStringInfo(&nq_lp);
        appendStringInfoString(&nq_lp,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&nq_lp, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&nq_lp,
            "ORDER BY n.node_id");
        ret = SPI_execute(nq_lp.data, true, 0);
        pfree(nq_lp.data);
        if (ret != SPI_OK_SELECT)
            elog(ERROR, "Failed to fetch nodes");

        node_count = SPI_processed;
        if (node_count <= 1) {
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

        {
            StringInfoData eq_lp;
            initStringInfo(&eq_lp);
            appendStringInfoString(&eq_lp,
                "SELECT e.from_node, e.to_node "
                "FROM pdb_edges_undirected e ");
            pdb_scope_join(&eq_lp, "e", PDB_SCOPE_EDGE, gid);
            ret = SPI_execute(eq_lp.data, true, 0);
            pfree(eq_lp.data);
        }

        edge_count = (ret == SPI_OK_SELECT) ? SPI_processed : 0;
        edges = (LPEdge *) MemoryContextAllocExtended(caller_ctx, Max(edge_count, 1) * sizeof(LPEdge), MCXT_ALLOC_HUGE);

        /* Build adjacency matrix */
        adj_matrix = (bool *) pdb_dense_alloc(caller_ctx, node_count, sizeof(bool), true, "pdb_link_prediction");

        if (ret == SPI_OK_SELECT) {
            for (i = 0; i < edge_count; i++) {
                bool isnull;
                HeapTuple tuple = SPI_tuptable->vals[i];
                int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
                int64 to_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
                CHECK_FOR_INTERRUPTS();

                edges[i].from_idx = -1;
                edges[i].to_idx = -1;

                /* The view holds each relationship once from each end, so a row adds
                 * to its from end's degree only. */
                for (j = 0; j < node_count; j++) {
                    if (node_ids[j] == from_id) { edges[i].from_idx = j; degrees[j]++; }
                    if (node_ids[j] == to_id) edges[i].to_idx = j;
                }

                if (edges[i].from_idx >= 0 && edges[i].to_idx >= 0) {
                    adj_matrix[edges[i].from_idx * node_count + edges[i].to_idx] = true;
                    adj_matrix[edges[i].to_idx * node_count + edges[i].from_idx] = true;
                }
            }
        }

        SPI_finish();

        /* Score all non-existing edges */
        {
            int32 max_candidates = node_count * (node_count - 1) / 2;
            candidates = (LPResult *) palloc(Max(max_candidates, 1) * sizeof(LPResult));

            for (i = 0; i < node_count; i++) {
                CHECK_FOR_INTERRUPTS();

                for (j = i + 1; j < node_count; j++) {
                    CHECK_FOR_INTERRUPTS();
                    if (!adj_matrix[i * node_count + j]) {
                        float8 score = compute_lp_score(i, j, adj_matrix, degrees, node_count);
                        if (score > 0 && candidate_count < max_candidates) {
                            candidates[candidate_count].node_a = node_ids[i];
                            candidates[candidate_count].node_b = node_ids[j];
                            candidates[candidate_count].score = score;
                            candidate_count++;
                        }
                    }
                }
            }
        }

        /* Sort by score descending (selection sort for top_k) */
        result_count = (top_k < candidate_count) ? top_k : candidate_count;

        for (i = 0; i < result_count; i++) {
            int32 max_idx = i;
            CHECK_FOR_INTERRUPTS();
            for (j = i + 1; j < candidate_count; j++) {
                if (candidates[j].score > candidates[max_idx].score)
                    max_idx = j;
            }
            if (max_idx != i) {
                LPResult tmp = candidates[i];
                candidates[i] = candidates[max_idx];
                candidates[max_idx] = tmp;
            }
        }

        /* Store results */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = (LPState *) palloc(sizeof(LPState));
        state->count = result_count;
        state->results = (LPResult *) palloc_extended(Max(result_count, 1) * sizeof(LPResult), MCXT_ALLOC_HUGE);
        memcpy(state->results, candidates, result_count * sizeof(LPResult));

        tupdesc = CreateTemplateTupleDesc(3);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_a", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "node_b", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 3, "score", FLOAT8OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->user_fctx = state;
        funcctx->max_calls = result_count;

        MemoryContextSwitchTo(oldcontext);

        pfree(candidates);
        pfree(adj_matrix);
        pfree(degrees);
        pfree(edges);
        pfree(node_ids);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        LPState *state = (LPState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int64GetDatum(state->results[idx].node_a);
        values[1] = Int64GetDatum(state->results[idx].node_b);
        values[2] = Float8GetDatum(state->results[idx].score);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_link_prediction_pair
 *
 * Compute the link prediction score for a specific pair of nodes.
 *
 * Parameters:
 *   node_a_id, node_b_id: the two nodes
 *
 * Returns:
 *   DOUBLE PRECISION - composite prediction score.
 */
Datum
pdb_link_prediction_pair(PG_FUNCTION_ARGS)
{
    int64 node_a_id = PG_GETARG_INT64(0);
    int64 node_b_id = PG_GETARG_INT64(1);
    MemoryContext caller_ctx;
    int64 *node_ids;
    int32 node_count;
    int32 *degrees;
    bool *adj_matrix;
    int32 node_a_idx = -1, node_b_idx = -1;
    float8 score;
    int i, j, ret;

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
    degrees = (int32 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    adj_matrix = (bool *) pdb_dense_alloc(caller_ctx, node_count, sizeof(bool), true, "pdb_link_prediction_pair");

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

    if (ret == SPI_OK_SELECT) {
        for (i = 0; i < (int) SPI_processed; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            int64 to_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
            int32 from_idx = -1, to_idx = -1;
            CHECK_FOR_INTERRUPTS();

            /* The view holds each relationship once from each end, so a row adds
             * to its from end's degree only. */
            for (j = 0; j < node_count; j++) {
                if (node_ids[j] == from_id) { from_idx = j; degrees[j]++; }
                if (node_ids[j] == to_id) to_idx = j;
            }

            if (from_idx >= 0 && to_idx >= 0) {
                adj_matrix[from_idx * node_count + to_idx] = true;
                adj_matrix[to_idx * node_count + from_idx] = true;
            }
        }
    }

    SPI_finish();

    score = compute_lp_score(node_a_idx, node_b_idx, adj_matrix, degrees, node_count);

    pfree(adj_matrix);
    pfree(degrees);
    pfree(node_ids);

    PG_RETURN_FLOAT8(score);
}
