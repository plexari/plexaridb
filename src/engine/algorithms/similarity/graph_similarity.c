/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Similarity Metrics
 * =========================
 * Compute similarity metrics between graphs or subgraphs.
 *
 * Provides the inputs for comparing graphs, not a comparison itself:
 * 1. A fingerprint of graph-level metrics (pdb_graph_fingerprint)
 * 2. The sorted degree sequence (pdb_degree_sequence), which two
 *    isomorphic graphs share
 *
 * The caller compares two graphs' rows.
 *
 * Use Cases:
 * - Comparing network structures (before/after changes)
 * - Finding similar subgraphs
 * - Graph classification
 * - Change detection in evolving networks
 *
 * References:
 * - Koutra et al. (2013): "DeltaCon: A Principled Massive-Graph
 *   Similarity Function"
 * - Zager & Verghese (2008): "Graph Similarity Scoring and Matching"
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

PG_FUNCTION_INFO_V1(pdb_graph_fingerprint);
PG_FUNCTION_INFO_V1(pdb_degree_sequence);

typedef struct GFState {
    char **keys;
    float8 *values;
    int32 count;
} GFState;

typedef struct DSQState {
    int64 *node_ids;
    int32 *degrees;
    int32 count;
} DSQState;

/*
 * pdb_graph_fingerprint
 *
 * Compute a fingerprint of the graph structure as key-value pairs.
 * Useful for comparing graph snapshots or detecting structural changes.
 *
 * Returns:
 *   SET OF (metric TEXT, value DOUBLE PRECISION)
 *
 * Metrics include:
 * - node_count, edge_count
 * - avg_degree, max_degree, min_degree, degree_variance
 * - density
 * - degree_entropy (Shannon entropy of degree distribution)
 * - assortativity (degree correlation coefficient)
 */
Datum
pdb_graph_fingerprint(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        MemoryContext caller_ctx;
        TupleDesc tupdesc;
        int32 node_count = 0;
        int32 edge_count = 0;
        int32 *degrees = NULL;
        int i, j, ret;
        GFState *state;
        float8 avg_deg = 0.0, max_deg = 0.0, min_deg = 0.0;
        float8 density = 0.0, deg_var = 0.0, deg_entropy = 0.0;
        float8 assortativity = 0.0;

        funcctx = SRF_FIRSTCALL_INIT();
        caller_ctx = CurrentMemoryContext;

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        int gid = get_current_graph_id();

        /* Get node count */
        {
            StringInfoData q;
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT COUNT(*)::INTEGER FROM pdb_nodes n ");
            pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
            ret = SPI_execute(q.data, true, 0);
            pfree(q.data);
        }
        if (ret == SPI_OK_SELECT && SPI_processed > 0) {
            bool isnull;
            node_count = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 1, &isnull));
        }

        /* Get edge count */
        {
            StringInfoData q;
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT COUNT(*)::INTEGER FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            ret = SPI_execute(q.data, true, 0);
            pfree(q.data);
        }
        if (ret == SPI_OK_SELECT && SPI_processed > 0) {
            bool isnull;
            edge_count = DatumGetInt32(SPI_getbinval(SPI_tuptable->vals[0],
                            SPI_tuptable->tupdesc, 1, &isnull));
        }

        if (node_count > 0) {
            int64 *node_ids;

            /* Get degrees */
            {
                StringInfoData q;
                initStringInfo(&q);
                appendStringInfoString(&q,
                    "SELECT n.node_id FROM pdb_nodes n ");
                pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
                appendStringInfoString(&q,
                    "ORDER BY n.node_id");
                ret = SPI_execute(q.data, true, 0);
                pfree(q.data);
            }
            node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
            degrees = (int32 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

            for (i = 0; i < node_count; i++) {
                bool isnull;
                node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                SPI_tuptable->tupdesc, 1, &isnull));
            }

            {
                StringInfoData q;
                initStringInfo(&q);
                appendStringInfoString(&q,
                    "SELECT e.from_node, e.to_node "
                    "FROM pdb_edges_undirected e ");
                pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
                ret = SPI_execute(q.data, true, 0);
                pfree(q.data);
            }

            if (ret == SPI_OK_SELECT) {
                for (i = 0; i < (int) SPI_processed; i++) {
                    bool isnull;

                    CHECK_FOR_INTERRUPTS();
                    int64 from_id = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                    SPI_tuptable->tupdesc, 1, &isnull));

                    /* The view holds each relationship once from each end, so a row adds
                     * to its from end's degree only. */
                    for (j = 0; j < node_count; j++) {
                        if (node_ids[j] == from_id) degrees[j]++;
                    }
                }
            }

            /* Compute statistics */
            {
                float8 sum = 0.0;
                int32 maxd = 0, mind = INT32_MAX;

                for (i = 0; i < node_count; i++) {
                    sum += degrees[i];
                    if (degrees[i] > maxd) maxd = degrees[i];
                    if (degrees[i] < mind) mind = degrees[i];
                }

                avg_deg = sum / node_count;
                max_deg = maxd;
                min_deg = mind;

                /* Density */
                if (node_count > 1)
                    density = (float8)(2 * edge_count) / ((float8)node_count * (node_count - 1));

                /* Variance */
                for (i = 0; i < node_count; i++) {
                    float8 diff = degrees[i] - avg_deg;
                    deg_var += diff * diff;
                }
                deg_var /= node_count;

                /* Shannon entropy of degree distribution */
                {
                    int32 *deg_count;
                    int32 max_degree = (int32) max_deg;

                    deg_count = (int32 *) palloc_extended((max_degree + 1) * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
                    for (i = 0; i < node_count; i++)
                        deg_count[degrees[i]]++;

                    for (i = 0; i <= max_degree; i++) {
                        if (deg_count[i] > 0) {
                            float8 p = (float8) deg_count[i] / node_count;
                            deg_entropy -= p * log2(p);
                        }
                    }
                    pfree(deg_count);
                }

                /* Assortativity (degree correlation) */
                if (edge_count > 0) {
                    float8 sum_prod = 0.0, sum_sq = 0.0, sum_deg = 0.0;

                    {
                        StringInfoData q;
                        initStringInfo(&q);
                        appendStringInfoString(&q,
                            "SELECT e.from_node, e.to_node "
                            "FROM pdb_edges_undirected e ");
                        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
                        ret = SPI_execute(q.data, true, 0);
                        pfree(q.data);
                    }

                    if (ret == SPI_OK_SELECT) {
                        for (i = 0; i < (int) SPI_processed; i++) {
                            bool isnull;

                            CHECK_FOR_INTERRUPTS();
                            int64 from_id = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                            SPI_tuptable->tupdesc, 1, &isnull));
                            int64 to_id = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                            SPI_tuptable->tupdesc, 2, &isnull));
                            int32 deg_from = 0, deg_to = 0;

                            for (j = 0; j < node_count; j++) {
                                if (node_ids[j] == from_id) deg_from = degrees[j];
                                if (node_ids[j] == to_id) deg_to = degrees[j];
                            }

                            sum_prod += (float8)deg_from * deg_to;
                            sum_sq += (float8)(deg_from * deg_from + deg_to * deg_to);
                            sum_deg += (float8)(deg_from + deg_to);
                        }
                    }

                    {
                        /* The sums run over the view's rows, each
                         * relationship once in each direction, so M is the
                         * number of rows read. */
                        float8 M = (float8) SPI_processed;
                        float8 num = sum_prod / M - (sum_deg / (2.0 * M)) * (sum_deg / (2.0 * M));
                        float8 den = sum_sq / (2.0 * M) - (sum_deg / (2.0 * M)) * (sum_deg / (2.0 * M));

                        if (fabs(den) > 1e-10)
                            assortativity = num / den;
                    }
                }
            }

            pfree(node_ids);
        }

        SPI_finish();

        /* Build result: 9 metrics */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = (GFState *) palloc(sizeof(GFState));
        state->count = 9;
        state->keys = (char **) palloc(9 * sizeof(char *));
        state->values = (float8 *) palloc(9 * sizeof(float8));

        state->keys[0] = pstrdup("node_count");     state->values[0] = node_count;
        state->keys[1] = pstrdup("edge_count");     state->values[1] = edge_count;
        state->keys[2] = pstrdup("avg_degree");      state->values[2] = avg_deg;
        state->keys[3] = pstrdup("max_degree");      state->values[3] = max_deg;
        state->keys[4] = pstrdup("min_degree");      state->values[4] = min_deg;
        state->keys[5] = pstrdup("density");         state->values[5] = density;
        state->keys[6] = pstrdup("degree_variance"); state->values[6] = deg_var;
        state->keys[7] = pstrdup("degree_entropy");  state->values[7] = deg_entropy;
        state->keys[8] = pstrdup("assortativity");   state->values[8] = assortativity;

        tupdesc = CreateTemplateTupleDesc(2);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "metric", TEXTOID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "value", FLOAT8OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->user_fctx = state;
        funcctx->max_calls = state->count;

        MemoryContextSwitchTo(oldcontext);

        if (degrees) pfree(degrees);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        GFState *state = (GFState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = CStringGetTextDatum(state->keys[idx]);
        values[1] = Float8GetDatum(state->values[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_degree_sequence
 *
 * Return the sorted degree sequence (non-increasing) of the graph.
 * Useful for graph comparison and isomorphism heuristics.
 *
 * Returns:
 *   SET OF (node_id BIGINT, degree INTEGER)
 *   Ordered by degree DESC, then node_id ASC.
 */
Datum
pdb_degree_sequence(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        MemoryContext caller_ctx;
        TupleDesc tupdesc;
        int64 *node_ids;
        int32 node_count;
        int32 *degrees;
        int i, j, ret;
        DSQState *state;

        funcctx = SRF_FIRSTCALL_INIT();
        caller_ctx = CurrentMemoryContext;

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        int gid = get_current_graph_id();
        {
            StringInfoData q;
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
            appendStringInfoString(&q,
                "ORDER BY n.node_id");
            ret = SPI_execute(q.data, true, 0);
            pfree(q.data);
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
        }

        {
            StringInfoData q;
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node "
                "FROM pdb_edges_undirected e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            ret = SPI_execute(q.data, true, 0);
            pfree(q.data);
        }

        if (ret == SPI_OK_SELECT) {
            for (i = 0; i < (int) SPI_processed; i++) {
                bool isnull;

                CHECK_FOR_INTERRUPTS();
                int64 from_id = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                SPI_tuptable->tupdesc, 1, &isnull));

                /* The view holds each relationship once from each end, so a row adds
                 * to its from end's degree only. */
                for (j = 0; j < node_count; j++) {
                    if (node_ids[j] == from_id) degrees[j]++;
                }
            }
        }

        SPI_finish();

        /* Sort by degree descending, then node_id ascending, by bubble
         * sort. */
        for (i = 0; i < node_count - 1; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < node_count - 1 - i; j++) {
                if (degrees[j] < degrees[j+1] ||
                    (degrees[j] == degrees[j+1] && node_ids[j] > node_ids[j+1])) {
                    int32 tmp;
                    int64 tmp_id;
                    tmp = degrees[j]; degrees[j] = degrees[j+1]; degrees[j+1] = tmp;
                    tmp_id = node_ids[j]; node_ids[j] = node_ids[j+1]; node_ids[j+1] = tmp_id;
                }
            }
        }

        /* Store in multi_call context */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = (DSQState *) palloc(sizeof(DSQState));
        state->count = node_count;
        state->node_ids = (int64 *) palloc_extended(node_count * sizeof(int64), MCXT_ALLOC_HUGE);
        state->degrees = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);
        memcpy(state->node_ids, node_ids, node_count * sizeof(int64));
        memcpy(state->degrees, degrees, node_count * sizeof(int32));

        tupdesc = CreateTemplateTupleDesc(2);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "node_id", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "degree", INT4OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->user_fctx = state;
        funcctx->max_calls = node_count;

        MemoryContextSwitchTo(oldcontext);

        pfree(node_ids);
        pfree(degrees);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        DSQState *state = (DSQState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int64GetDatum(state->node_ids[idx]);
        values[1] = Int32GetDatum(state->degrees[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
