/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Node Similarity Matrix
 * ======================
 * Compute all-pairs node similarity using various measures.
 *
 * Provides:
 * - Cosine similarity of adjacency rows (structural similarity)
 * - Role similarity: one minus the Euclidean distance between nodes'
 *   (degree, clustering coefficient, average neighbor degree) features
 *
 * Unlike the pairwise functions (pdb_jaccard_similarity etc.), these
 * load the graph once and score every pair of nodes from it.
 *
 * Use Cases:
 * - Finding structurally similar nodes
 * - Role detection in networks
 * - Input for hierarchical clustering
 *
 * References:
 * - Leicht, Holme & Newman (2006): "Vertex similarity in networks"
 * - Blondel et al. (2004): "A measure of similarity between graph vertices"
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

PG_FUNCTION_INFO_V1(pdb_cosine_similarity_matrix);
PG_FUNCTION_INFO_V1(pdb_role_similarity);

typedef struct {
    int64  node_a;
    int64  node_b;
    float8 similarity;
} SimEntry;

typedef struct {
    SimEntry *entries;
    int count;
    int call_idx;
} SimState;

/*
 * pdb_cosine_similarity_matrix
 *
 * Compute cosine similarity between adjacency vectors for all node pairs.
 * Only returns pairs with similarity >= threshold; a node with no
 * neighbors is in no pair.
 *
 * Parameters:
 *   threshold: minimum similarity to include (default 0.0)
 *
 * Returns (node_a, node_b, similarity) for all pairs above threshold.
 */
Datum
pdb_cosine_similarity_matrix(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;
    SimState *sstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        float8 threshold = PG_NARGS() > 0 ? PG_GETARG_FLOAT8(0) : 0.0;
        int i, j, k;

        funcctx = SRF_FIRSTCALL_INIT();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        int gid_cm = get_current_graph_id();
        StringInfoData nq_cm;
        initStringInfo(&nq_cm);
        appendStringInfoString(&nq_cm,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&nq_cm, "n", PDB_SCOPE_NODE, gid_cm);
        appendStringInfoString(&nq_cm,
            "ORDER BY n.node_id");
        if (SPI_execute(nq_cm.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "cosine_matrix: failed to load nodes");
        pfree(nq_cm.data);

        int n = SPI_processed;
        if (n == 0) {
            SPI_finish();
            oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
            sstate = palloc0(sizeof(SimState));
            funcctx->user_fctx = sstate;
            if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
                elog(ERROR, "return type must be a row type");
            funcctx->tuple_desc = BlessTupleDesc(tupdesc);
            MemoryContextSwitchTo(oldcontext);
            SRF_RETURN_DONE(funcctx);
        }

        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_cosine_similarity_matrix");
        int32 *degrees = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        StringInfoData eq_cm;
        initStringInfo(&eq_cm);
        appendStringInfoString(&eq_cm,
            "SELECT e.from_node, e.to_node FROM pdb_edges_undirected e ");
        pdb_scope_join(&eq_cm, "e", PDB_SCOPE_EDGE, gid_cm);
        if (SPI_execute(eq_cm.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "cosine_matrix: failed to load edges");
        pfree(eq_cm.data);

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
                degrees[fi]++;
                degrees[ti]++;
            }
        }

        SPI_finish();

        /* Compute norms */
        float8 *norms = palloc_extended(n * sizeof(float8), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++)
            norms[i] = sqrt((float8)degrees[i]);

        /* Compute all-pairs cosine similarity into an array sized for
         * every pair. */
        int max_pairs = n * (n - 1) / 2;
        SimEntry *entries = palloc(max_pairs * sizeof(SimEntry));
        int count = 0;

        for (i = 0; i < n; i++) {
            for (j = i + 1; j < n; j++) {
                float8 dot = 0;
                CHECK_FOR_INTERRUPTS();

                if (norms[i] < 1e-10 || norms[j] < 1e-10) continue;

                for (k = 0; k < n; k++) {
                    if (adj[i * n + k] && adj[j * n + k])
                        dot += 1.0;
                }

                {
                    float8 sim = dot / (norms[i] * norms[j]);
                    if (sim >= threshold) {
                        entries[count].node_a = node_ids[i];
                        entries[count].node_b = node_ids[j];
                        entries[count].similarity = sim;
                        count++;
                    }
                }
            }

            if (i % 20 == 0) CHECK_FOR_INTERRUPTS();
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        sstate = palloc(sizeof(SimState));
        sstate->entries = palloc_extended(count * sizeof(SimEntry), MCXT_ALLOC_HUGE);
        sstate->count = count;
        sstate->call_idx = 0;
        if (count > 0)
            memcpy(sstate->entries, entries, count * sizeof(SimEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = sstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    sstate = (SimState *) funcctx->user_fctx;

    if (sstate->call_idx < sstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = sstate->call_idx++;

        values[0] = Int64GetDatum(sstate->entries[idx].node_a);
        values[1] = Int64GetDatum(sstate->entries[idx].node_b);
        values[2] = Float8GetDatum(sstate->entries[idx].similarity);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_role_similarity
 *
 * Compute role similarity between nodes based on structural features.
 * Two nodes are role-similar if they have similar degree, clustering
 * coefficient, and neighbor degree distribution - even if distant.
 *
 * Parameters:
 *   threshold: minimum similarity to include (default 0.5)
 *
 * Returns (node_a, node_b, role_similarity) for the pairs at or above
 * threshold.
 */
Datum
pdb_role_similarity(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;
    SimState *sstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        float8 threshold = PG_NARGS() > 0 ? PG_GETARG_FLOAT8(0) : 0.5;
        int i, j, k;

        funcctx = SRF_FIRSTCALL_INIT();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        int gid_rs = get_current_graph_id();
        StringInfoData nq_rs;
        initStringInfo(&nq_rs);
        appendStringInfoString(&nq_rs,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&nq_rs, "n", PDB_SCOPE_NODE, gid_rs);
        appendStringInfoString(&nq_rs,
            "ORDER BY n.node_id");
        if (SPI_execute(nq_rs.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "role_sim: failed to load nodes");
        pfree(nq_rs.data);

        int n = SPI_processed;
        if (n == 0) {
            SPI_finish();
            oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
            sstate = palloc0(sizeof(SimState));
            funcctx->user_fctx = sstate;
            if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
                elog(ERROR, "return type must be a row type");
            funcctx->tuple_desc = BlessTupleDesc(tupdesc);
            MemoryContextSwitchTo(oldcontext);
            SRF_RETURN_DONE(funcctx);
        }

        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_role_similarity");
        int32 *degrees = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        StringInfoData eq_rs;
        initStringInfo(&eq_rs);
        appendStringInfoString(&eq_rs,
            "SELECT e.from_node, e.to_node FROM pdb_edges_undirected e ");
        pdb_scope_join(&eq_rs, "e", PDB_SCOPE_EDGE, gid_rs);
        if (SPI_execute(eq_rs.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "role_sim: failed to load edges");
        pfree(eq_rs.data);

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
                degrees[fi]++;
                degrees[ti]++;
            }
        }

        SPI_finish();

        /* Compute features: degree, clustering coeff, avg neighbor degree */
        float8 *features = palloc_extended(n * 3 * sizeof(float8), MCXT_ALLOC_HUGE);

        int max_deg = 0;
        for (i = 0; i < n; i++) {
            if (degrees[i] > max_deg) max_deg = degrees[i];
        }
        float8 norm_deg = max_deg > 0 ? (float8)max_deg : 1.0;

        for (i = 0; i < n; i++) {
            int tri = 0;
            float8 avg_nd = 0;

            /* Normalized degree */
            features[i * 3 + 0] = (float8)degrees[i] / norm_deg;

            /* Clustering coefficient */
            if (degrees[i] >= 2) {
                for (j = 0; j < n; j++) {
                    CHECK_FOR_INTERRUPTS();
                    if (!adj[i * n + j]) continue;
                    avg_nd += degrees[j];
                    for (k = j + 1; k < n; k++) {
                        if (adj[i * n + k] && adj[j * n + k])
                            tri++;
                    }
                }
                features[i * 3 + 1] = (2.0 * tri) / ((float8)degrees[i] * (degrees[i] - 1));
            } else {
                features[i * 3 + 1] = 0;
                for (j = 0; j < n; j++) {
                    if (adj[i * n + j]) avg_nd += degrees[j];
                }
            }

            /* Normalized avg neighbor degree */
            if (degrees[i] > 0)
                features[i * 3 + 2] = (avg_nd / degrees[i]) / norm_deg;
            else
                features[i * 3 + 2] = 0;
        }

        /* Compute role similarity as 1 - normalized_euclidean_distance */
        int max_pairs = n * (n - 1) / 2;
        SimEntry *entries = palloc(max_pairs * sizeof(SimEntry));
        int count = 0;

        for (i = 0; i < n; i++) {
            for (j = i + 1; j < n; j++) {
                float8 dist_sq = 0;
                float8 sim;
                CHECK_FOR_INTERRUPTS();

                for (k = 0; k < 3; k++) {
                    float8 d = features[i * 3 + k] - features[j * 3 + k];
                    dist_sq += d * d;
                }

                /* Max distance in 3D unit cube is sqrt(3) */
                sim = 1.0 - sqrt(dist_sq) / sqrt(3.0);
                if (sim < 0) sim = 0;

                if (sim >= threshold) {
                    entries[count].node_a = node_ids[i];
                    entries[count].node_b = node_ids[j];
                    entries[count].similarity = sim;
                    count++;
                }
            }
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        sstate = palloc(sizeof(SimState));
        sstate->entries = palloc_extended(count * sizeof(SimEntry), MCXT_ALLOC_HUGE);
        sstate->count = count;
        sstate->call_idx = 0;
        if (count > 0)
            memcpy(sstate->entries, entries, count * sizeof(SimEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = sstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    sstate = (SimState *) funcctx->user_fctx;

    if (sstate->call_idx < sstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = sstate->call_idx++;

        values[0] = Int64GetDatum(sstate->entries[idx].node_a);
        values[1] = Int64GetDatum(sstate->entries[idx].node_b);
        values[2] = Float8GetDatum(sstate->entries[idx].similarity);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
