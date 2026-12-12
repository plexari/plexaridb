/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Edge Prediction Scoring
 * =======================
 * Compute comprehensive edge prediction scores for all non-edges.
 *
 * Combines multiple similarity metrics to produce a final
 * link prediction score for each potential edge.
 *
 * Provides:
 * - Edge score: combined link prediction metric
 * - Triad closure score: how likely a triad closes
 *
 * Use Cases:
 * - Recommendation systems (suggest connections)
 * - Knowledge graph completion
 * - Network evolution prediction
 *
 * References:
 * - Lü & Zhou (2011): "Link prediction in complex networks: A survey"
 * - Lichtenwalter et al. (2010): "New perspectives and methods in link prediction"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <string.h>
#include <math.h>
#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_edge_score);
PG_FUNCTION_INFO_V1(pdb_triad_closure_score);

/*
 * pdb_edge_score
 *
 * Compute link prediction scores for non-existing edges.
 * Combines: common neighbors, Jaccard, Adamic-Adar, and
 * preferential attachment into a weighted score.
 *
 * Returns top-k potential edges by score.
 * Returns (from_node, to_node, score, common_neighbors).
 */
Datum
pdb_edge_score(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  from_node;
        int64  to_node;
        float8 score;
        int32  common_nbrs;
    } ESEntry;

    typedef struct {
        ESEntry *entries;
        int count;
        int call_idx;
    } ESState;

    ESState *esstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        int top_k = PG_GETARG_INT32(0);

        if (top_k < 1) top_k = 10;
        if (top_k > 1000) top_k = 1000;

        funcctx = SRF_FIRSTCALL_INIT();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        if (({
        StringInfoData __q; int __r;
        initStringInfo(&__q);
        appendStringInfoString(&__q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&__q, "n", PDB_SCOPE_NODE, get_current_graph_id());
        appendStringInfoString(&__q,
            "ORDER BY n.node_id");
        __r = SPI_execute(__q.data, true, 0);
        pfree(__q.data);
        __r;
    }) != SPI_OK_SELECT)
            elog(ERROR, "edge_score: failed to load nodes");

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_edge_score");
        int *deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        if (({
        StringInfoData __q; int __r;
        initStringInfo(&__q);
        appendStringInfoString(&__q,
            "SELECT e.from_node, e.to_node FROM pdb_edges_undirected e ");
        pdb_scope_join(&__q, "e", PDB_SCOPE_EDGE, get_current_graph_id());
        __r = SPI_execute(__q.data, true, 0);
        pfree(__q.data);
        __r;
    }) != SPI_OK_SELECT)
            elog(ERROR, "edge_score: failed to load edges");

        int num_edges = SPI_processed;
        for (i = 0; i < num_edges; i++) {
            CHECK_FOR_INTERRUPTS();
            bool isnull;
            int64 fn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
            int64 tn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 2, &isnull));
            int fi = -1, ti = -1;
            for (j = 0; j < n; j++) {
                if (node_ids[j] == fn) fi = j;
                if (node_ids[j] == tn) ti = j;
                if (fi >= 0 && ti >= 0) break;
            }
            /* The view holds each relationship once from each end, so a row adds
             * to its from end's degree only. */
            if (fi >= 0 && ti >= 0) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
                deg[fi]++;
            }
        }

        SPI_finish();

        /* Score all non-edges */
        int max_pairs = n * (n - 1) / 2;
        ESEntry *all_scores = palloc(max_pairs * sizeof(ESEntry));
        int num_scores = 0;

        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = i + 1; j < n; j++) {
                CHECK_FOR_INTERRUPTS();
                if (adj[i * n + j]) continue; /* Skip existing edges */

                /* Common neighbors */
                int cn = 0;
                for (int k = 0; k < n; k++) {
                    if (adj[i * n + k] && adj[j * n + k])
                        cn++;
                }

                if (cn == 0 && deg[i] == 0 && deg[j] == 0) continue;

                /* Jaccard */
                int union_n = 0;
                for (int k = 0; k < n; k++) {
                    if (adj[i * n + k] || adj[j * n + k])
                        union_n++;
                }
                double jaccard = (union_n > 0) ? (double)cn / union_n : 0;

                /* Adamic-Adar */
                double aa = 0;
                for (int k = 0; k < n; k++) {
                    if (adj[i * n + k] && adj[j * n + k] && deg[k] > 1)
                        aa += 1.0 / log((double)deg[k]);
                }

                /* Preferential attachment */
                double pa = (double)deg[i] * deg[j];

                /* Combined score: a weighted sum in which Jaccard and the
                 * preferential-attachment ratio (over the largest squared
                 * degree) are scaled by n to sit near the other terms. */
                double max_pa = 1.0;
                for (int k = 0; k < n; k++) {
                    if (deg[k] * deg[k] > max_pa)
                        max_pa = deg[k] * deg[k];
                }

                double score = 0.3 * cn + 0.3 * jaccard * n + 0.2 * aa + 0.2 * (pa / max_pa) * n;

                all_scores[num_scores].from_node = node_ids[i];
                all_scores[num_scores].to_node = node_ids[j];
                all_scores[num_scores].score = score;
                all_scores[num_scores].common_nbrs = cn;
                num_scores++;
            }
        }

        /* Sort by score descending */
        for (i = 0; i < num_scores - 1; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = i + 1; j < num_scores; j++) {
                if (all_scores[j].score > all_scores[i].score) {
                    ESEntry tmp = all_scores[i];
                    all_scores[i] = all_scores[j];
                    all_scores[j] = tmp;
                }
            }
        }

        int result_count = (num_scores < top_k) ? num_scores : top_k;

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        esstate = palloc(sizeof(ESState));
        esstate->entries = palloc_extended(Max(result_count, 1) * sizeof(ESEntry), MCXT_ALLOC_HUGE);
        esstate->count = result_count;
        esstate->call_idx = 0;
        if (result_count > 0)
            memcpy(esstate->entries, all_scores, result_count * sizeof(ESEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = esstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    esstate = (ESState *) funcctx->user_fctx;

    if (esstate->call_idx < esstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = esstate->call_idx++;

        values[0] = Int64GetDatum(esstate->entries[idx].from_node);
        values[1] = Int64GetDatum(esstate->entries[idx].to_node);
        values[2] = Float8GetDatum(esstate->entries[idx].score);
        values[3] = Int32GetDatum(esstate->entries[idx].common_nbrs);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_triad_closure_score
 *
 * For each open triad (path u-v-w where u,w not connected),
 * compute the probability of triad closure based on
 * structural features of u, v, w.
 *
 * Returns (node_u, node_v_center, node_w, closure_score).
 */
Datum
pdb_triad_closure_score(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_u;
        int64  node_v;
        int64  node_w;
        float8 score;
    } TCEntry;

    typedef struct {
        TCEntry *entries;
        int count;
        int call_idx;
    } TCState;

    TCState *tcstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        int top_k = PG_GETARG_INT32(0);

        if (top_k < 1) top_k = 20;
        if (top_k > 1000) top_k = 1000;

        funcctx = SRF_FIRSTCALL_INIT();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        if (({
        StringInfoData __q; int __r;
        initStringInfo(&__q);
        appendStringInfoString(&__q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&__q, "n", PDB_SCOPE_NODE, get_current_graph_id());
        appendStringInfoString(&__q,
            "ORDER BY n.node_id");
        __r = SPI_execute(__q.data, true, 0);
        pfree(__q.data);
        __r;
    }) != SPI_OK_SELECT)
            elog(ERROR, "triad_close: failed to load nodes");

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_triad_closure_score");
        int *deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        if (({
        StringInfoData __q; int __r;
        initStringInfo(&__q);
        appendStringInfoString(&__q,
            "SELECT e.from_node, e.to_node FROM pdb_edges_undirected e ");
        pdb_scope_join(&__q, "e", PDB_SCOPE_EDGE, get_current_graph_id());
        __r = SPI_execute(__q.data, true, 0);
        pfree(__q.data);
        __r;
    }) != SPI_OK_SELECT)
            elog(ERROR, "triad_close: failed to load edges");

        int num_edges = SPI_processed;
        for (i = 0; i < num_edges; i++) {
            CHECK_FOR_INTERRUPTS();
            bool isnull;
            int64 fn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
            int64 tn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 2, &isnull));
            int fi = -1, ti = -1;
            for (j = 0; j < n; j++) {
                if (node_ids[j] == fn) fi = j;
                if (node_ids[j] == tn) ti = j;
                if (fi >= 0 && ti >= 0) break;
            }
            /* The view holds each relationship once from each end, so a row adds
             * to its from end's degree only. */
            if (fi >= 0 && ti >= 0) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
                deg[fi]++;
            }
        }

        SPI_finish();

        /* Find open triads and score them */
        int max_triads = n * n;
        if (max_triads > 10000) max_triads = 10000;
        TCEntry *all_triads = palloc(max_triads * sizeof(TCEntry));
        int num_triads = 0;

        for (i = 0; i < n && num_triads < max_triads; i++) {
            CHECK_FOR_INTERRUPTS();
            /* i is center of open triad */
            for (j = 0; j < n; j++) {
                if (!adj[i * n + j]) continue;
                for (int k = j + 1; k < n; k++) {
                    CHECK_FOR_INTERRUPTS();
                    if (!adj[i * n + k]) continue;
                    if (adj[j * n + k]) continue; /* Already closed */

                    if (num_triads >= max_triads) break;

                    /* Score: based on common neighbors of j,k and degree of center */
                    int cn = 0;
                    for (int l = 0; l < n; l++) {
                        if (adj[j * n + l] && adj[k * n + l])
                            cn++;
                    }

                    /* Closure score: more common neighbors + higher center degree = more likely */
                    double score = (double)cn + 0.5 * log((double)(deg[i] + 1));

                    all_triads[num_triads].node_u = node_ids[j];
                    all_triads[num_triads].node_v = node_ids[i];
                    all_triads[num_triads].node_w = node_ids[k];
                    all_triads[num_triads].score = score;
                    num_triads++;
                }
            }
        }

        /* Sort by score descending */
        for (i = 0; i < num_triads - 1; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = i + 1; j < num_triads; j++) {
                if (all_triads[j].score > all_triads[i].score) {
                    TCEntry tmp = all_triads[i];
                    all_triads[i] = all_triads[j];
                    all_triads[j] = tmp;
                }
            }
        }

        int result_count = (num_triads < top_k) ? num_triads : top_k;

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        tcstate = palloc(sizeof(TCState));
        tcstate->entries = palloc_extended(Max(result_count, 1) * sizeof(TCEntry), MCXT_ALLOC_HUGE);
        tcstate->count = result_count;
        tcstate->call_idx = 0;
        if (result_count > 0)
            memcpy(tcstate->entries, all_triads, result_count * sizeof(TCEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = tcstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    tcstate = (TCState *) funcctx->user_fctx;

    if (tcstate->call_idx < tcstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = tcstate->call_idx++;

        values[0] = Int64GetDatum(tcstate->entries[idx].node_u);
        values[1] = Int64GetDatum(tcstate->entries[idx].node_v);
        values[2] = Int64GetDatum(tcstate->entries[idx].node_w);
        values[3] = Float8GetDatum(tcstate->entries[idx].score);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
