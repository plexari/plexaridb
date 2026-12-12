/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * KNN Graph Construction
 * ======================
 * Construct K-Nearest Neighbor graphs from the existing graph structure.
 *
 * The KNN (K-nearest-neighbor) graph connects each node to the K nodes
 * most similar to it, by the Jaccard similarity of their neighbor sets.
 * This is a key operation in Neo4j GDS for similarity-based analysis.
 *
 * Provides:
 * - KNN graph: construct edges to K most similar nodes
 * - Filtered KNN: construct KNN with similarity threshold
 *
 * Use Cases:
 * - Community detection preprocessing
 * - Recommendation systems
 * - Feature extraction for ML pipelines
 * - Graph-based clustering
 *
 * References:
 * - Neo4j GDS KNN specification
 * - Cover & Hart (1967): "Nearest Neighbor Pattern Classification"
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
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_knn_graph);
PG_FUNCTION_INFO_V1(pdb_filtered_knn);

/*
 * pdb_knn_graph
 *
 * For each node, find its K nearest neighbors based on
 * Jaccard similarity of their neighbor sets.
 *
 * Parameters:
 *   k: number of nearest neighbors (default 5)
 *
 * Returns (node_id, neighbor_id, similarity, knn_rank).
 */
Datum
pdb_knn_graph(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int64  neighbor_id;
        float8 similarity;
        int32  knn_rank;
    } KNNEntry;

    typedef struct {
        KNNEntry *entries;
        int count;
        int call_idx;
    } KNNState;

    KNNState *kstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int k = PG_NARGS() > 0 ? PG_GETARG_INT32(0) : 5;
        int i, j, m;

        funcctx = SRF_FIRSTCALL_INIT();

        if (k < 1) k = 1;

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
            if (SPI_execute(nq.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "knn: failed to load nodes");
            pfree(nq.data);
        }

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_knn_graph");
        int *deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        {
            StringInfoData eq;
            initStringInfo(&eq);
            appendStringInfoString(&eq,
                "SELECT e.from_node, e.to_node FROM pdb_edges_undirected e ");
            pdb_scope_join(&eq, "e", PDB_SCOPE_EDGE, gid);
            if (SPI_execute(eq.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "knn: failed to load edges");
            pfree(eq.data);
        }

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
            if (fi >= 0 && ti >= 0 && !adj[fi * n + ti]) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
                deg[fi]++;
                deg[ti]++;
            }
        }

        SPI_finish();

        /* Keep k between 1 and n - 1 */
        if (k >= n) k = n - 1;
        if (k < 1 && n > 1) k = 1;

        /* Compute Jaccard similarity for all pairs and select top-k per node */
        float8 *sims = palloc_extended(n * sizeof(float8), MCXT_ALLOC_HUGE);
        int *indices = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);

        int max_entries = n * k;
        if (max_entries == 0) max_entries = 1;

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        kstate = palloc(sizeof(KNNState));
        kstate->entries = palloc(max_entries * sizeof(KNNEntry));
        kstate->call_idx = 0;

        int entry_idx = 0;

        for (i = 0; i < n; i++) {
            int valid = 0;

            CHECK_FOR_INTERRUPTS();

            for (j = 0; j < n; j++) {
                CHECK_FOR_INTERRUPTS();
                if (j == i) continue;

                /* Jaccard similarity of the neighbor sets, leaving the two
                 * nodes themselves out of both */
                int inter = 0, uni = 0;
                for (m = 0; m < n; m++) {
                    if (m == i || m == j) continue;
                    bool ni = adj[i * n + m];
                    bool nj = adj[j * n + m];
                    if (ni && nj) inter++;
                    if (ni || nj) uni++;
                }

                sims[valid] = (uni > 0) ? (float8)inter / uni : 0;
                indices[valid] = j;
                valid++;
            }

            /* Sort by similarity (descending) - selection sort for top k */
            for (int ki = 0; ki < k && ki < valid; ki++) {
                int best = ki;
                CHECK_FOR_INTERRUPTS();
                for (j = ki + 1; j < valid; j++) {
                    if (sims[j] > sims[best])
                        best = j;
                }
                if (best != ki) {
                    float8 ts = sims[ki]; sims[ki] = sims[best]; sims[best] = ts;
                    int ti = indices[ki]; indices[ki] = indices[best]; indices[best] = ti;
                }

                kstate->entries[entry_idx].node_id = node_ids[i];
                kstate->entries[entry_idx].neighbor_id = node_ids[indices[ki]];
                kstate->entries[entry_idx].similarity = sims[ki];
                kstate->entries[entry_idx].knn_rank = ki + 1;
                entry_idx++;
            }
        }

        kstate->count = entry_idx;

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = kstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    kstate = (KNNState *) funcctx->user_fctx;

    if (kstate->call_idx < kstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = kstate->call_idx++;

        values[0] = Int64GetDatum(kstate->entries[idx].node_id);
        values[1] = Int64GetDatum(kstate->entries[idx].neighbor_id);
        values[2] = Float8GetDatum(kstate->entries[idx].similarity);
        values[3] = Int32GetDatum(kstate->entries[idx].knn_rank);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_filtered_knn
 *
 * Construct a filtered KNN graph: include a pair when either node has the
 * other in its top K and their similarity is at least min_similarity.
 * is_mutual says whether each has the other in its top K.
 *
 * Parameters:
 *   k: number of nearest neighbors (default 5)
 *   min_similarity: minimum similarity threshold (default 0.0)
 *
 * Returns (node_a, node_b, similarity, is_mutual).
 */
Datum
pdb_filtered_knn(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_a;
        int64  node_b;
        float8 similarity;
        bool   is_mutual;
    } FKNNEntry;

    typedef struct {
        FKNNEntry *entries;
        int count;
        int call_idx;
    } FKNNState;

    FKNNState *fstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int k = PG_NARGS() > 0 ? PG_GETARG_INT32(0) : 5;
        float8 min_sim = PG_NARGS() > 1 ? PG_GETARG_FLOAT8(1) : 0.0;
        int i, j, m;

        funcctx = SRF_FIRSTCALL_INIT();

        if (k < 1) k = 1;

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
            if (SPI_execute(nq.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "fknn: failed to load nodes");
            pfree(nq.data);
        }

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_filtered_knn");

        {
            StringInfoData eq;
            initStringInfo(&eq);
            appendStringInfoString(&eq,
                "SELECT e.from_node, e.to_node FROM pdb_edges_undirected e ");
            pdb_scope_join(&eq, "e", PDB_SCOPE_EDGE, gid);
            if (SPI_execute(eq.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "fknn: failed to load edges");
            pfree(eq.data);
        }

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
            if (fi >= 0 && ti >= 0 && !adj[fi * n + ti]) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
            }
        }

        SPI_finish();

        if (k >= n) k = n - 1;
        if (k < 1 && n > 1) k = 1;

        /* Compute Jaccard similarity matrix */
        float8 *sim_matrix = pdb_dense_alloc(caller_ctx, n, sizeof(float8), true, "pdb_filtered_knn");
        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = i + 1; j < n; j++) {
                int inter = 0, uni = 0;
                CHECK_FOR_INTERRUPTS();
                for (m = 0; m < n; m++) {
                    if (m == i || m == j) continue;
                    bool ni = adj[i * n + m];
                    bool nj = adj[j * n + m];
                    if (ni && nj) inter++;
                    if (ni || nj) uni++;
                }
                float8 sim = (uni > 0) ? (float8)inter / uni : 0;
                sim_matrix[i * n + j] = sim;
                sim_matrix[j * n + i] = sim;
            }
        }

        /* Find top-k per node */
        bool *is_knn = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_filtered_knn");
        int *sorted = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        float8 *sorted_sim = palloc_extended(n * sizeof(float8), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            int valid = 0;

            CHECK_FOR_INTERRUPTS();

            for (j = 0; j < n; j++) {
                if (j == i) continue;
                sorted[valid] = j;
                sorted_sim[valid] = sim_matrix[i * n + j];
                valid++;
            }

            /* Partial sort for top k */
            for (int ki = 0; ki < k && ki < valid; ki++) {
                int best = ki;
                CHECK_FOR_INTERRUPTS();
                for (j = ki + 1; j < valid; j++) {
                    if (sorted_sim[j] > sorted_sim[best])
                        best = j;
                }
                if (best != ki) {
                    float8 ts = sorted_sim[ki]; sorted_sim[ki] = sorted_sim[best]; sorted_sim[best] = ts;
                    int ti = sorted[ki]; sorted[ki] = sorted[best]; sorted[best] = ti;
                }
                is_knn[i * n + sorted[ki]] = true;
            }
        }

        /* Build result: unique pairs with mutual flag */
        int result_count = 0;
        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = i + 1; j < n; j++) {
                if ((is_knn[i * n + j] || is_knn[j * n + i]) &&
                    sim_matrix[i * n + j] >= min_sim) {
                    result_count++;
                }
            }
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        fstate = palloc(sizeof(FKNNState));
        fstate->entries = palloc_extended(result_count * sizeof(FKNNEntry), MCXT_ALLOC_HUGE);
        fstate->count = result_count;
        fstate->call_idx = 0;

        int idx = 0;
        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = i + 1; j < n; j++) {
                if ((is_knn[i * n + j] || is_knn[j * n + i]) &&
                    sim_matrix[i * n + j] >= min_sim) {
                    fstate->entries[idx].node_a = node_ids[i];
                    fstate->entries[idx].node_b = node_ids[j];
                    fstate->entries[idx].similarity = sim_matrix[i * n + j];
                    fstate->entries[idx].is_mutual = is_knn[i * n + j] && is_knn[j * n + i];
                    idx++;
                }
            }
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = fstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    fstate = (FKNNState *) funcctx->user_fctx;

    if (fstate->call_idx < fstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = fstate->call_idx++;

        values[0] = Int64GetDatum(fstate->entries[idx].node_a);
        values[1] = Int64GetDatum(fstate->entries[idx].node_b);
        values[2] = Float8GetDatum(fstate->entries[idx].similarity);
        values[3] = BoolGetDatum(fstate->entries[idx].is_mutual);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
