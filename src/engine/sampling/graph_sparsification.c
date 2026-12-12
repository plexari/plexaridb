/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Sparsification
 * ====================
 * Create sparser approximations of graphs while preserving structure.
 *
 * Provides:
 * - Random edge sampling: keep each edge with probability p
 * - A quality estimate: how the graph's measures would change at a given p
 *
 * Sparsification is essential for scaling graph algorithms to large networks.
 *
 * Use Cases:
 * - Preprocessing large graphs for faster algorithm execution
 * - Graph visualization (reduce visual clutter)
 * - Approximate computation on dense graphs
 *
 * References:
 * - Spielman & Srivastava (2011): "Graph Sparsification by Effective Resistances"
 * - Benczúr & Karger (1996): "Approximating s-t minimum cuts in Õ(n²) time"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/hsearch.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include "lib/stringinfo.h"
#include <math.h>
#include <string.h>

#include "plexaridb.h"   /* get_current_graph_id() for scoping reads */
#include "graphview.h"   /* GraphView: whole-graph reads from the store */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_random_edge_sparsify);
PG_FUNCTION_INFO_V1(pdb_sparsification_quality);

typedef struct {
    int64  from_node;
    int64  to_node;
    float8 weight;
} SpEdge;

typedef struct {
    SpEdge *edges;
    int     count;
    int     call_idx;
} SpState;

static unsigned int
sp_rand(unsigned int *seed)
{
    *seed = (*seed * 1103515245 + 12345) & 0x7fffffff;
    return *seed;
}

static float8
sp_rand_float(unsigned int *seed)
{
    return (float8)sp_rand(seed) / 0x7fffffff;
}

/*
 * pdb_random_edge_sparsify
 *
 * Create a sparse approximation by keeping each edge with probability p.
 * Reweights kept edges by 1/p to preserve expected cut values.
 *
 * Parameters:
 *   keep_probability: probability of keeping each edge (default 0.5)
 *   seed: random seed (default 42)
 *
 * Returns (from_node, to_node, weight) for kept edges.
 */
Datum
pdb_random_edge_sparsify(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;
    SpState *sstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        float8 keep_prob = PG_NARGS() > 0 ? PG_GETARG_FLOAT8(0) : 0.5;
        unsigned int rng_seed = PG_NARGS() > 1 ? (unsigned int)PG_GETARG_INT32(1) : 42;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

        if (keep_prob <= 0.0) keep_prob = 0.01;
        if (keep_prob > 1.0) keep_prob = 1.0;

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        {
            StringInfoData q;
            int gid = get_current_graph_id();
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
            appendStringInfoString(&q,
                "ORDER BY n.node_id");
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "sparsify: failed to load nodes");
            pfree(q.data);
        }

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        {
            StringInfoData q;
            int gid = get_current_graph_id();
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node, e.weight FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "sparsify: failed to load edges");
            pfree(q.data);
        }

        int num_edges = SPI_processed;

        /* Deduplicate to undirected edges, then sample */
        bool *seen = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_random_edge_sparsify");
        SpEdge *kept = MemoryContextAllocExtended(caller_ctx, Max(num_edges, 1) * sizeof(SpEdge), MCXT_ALLOC_HUGE);
        int kept_count = 0;

        for (i = 0; i < num_edges; i++) {
            bool isnull;
            int64 fn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
            int64 tn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 2, &isnull));
            float8 w = DatumGetFloat4(SPI_getbinval(SPI_tuptable->vals[i],
                                                     SPI_tuptable->tupdesc, 3, &isnull));
            int fi = -1, ti = -1;
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) {
                if (node_ids[j] == fn) fi = j;
                if (node_ids[j] == tn) ti = j;
                if (fi >= 0 && ti >= 0) break;
            }
            if (fi >= 0 && ti >= 0 && !seen[fi * n + ti]) {
                seen[fi * n + ti] = true;
                seen[ti * n + fi] = true;

                /* Sample this edge */
                if (sp_rand_float(&rng_seed) < keep_prob) {
                    kept[kept_count].from_node = fn;
                    kept[kept_count].to_node = tn;
                    kept[kept_count].weight = w / keep_prob;  /* Reweight */
                    kept_count++;
                }
            }
        }

        SPI_finish();

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        sstate = palloc(sizeof(SpState));
        sstate->edges = palloc_extended(kept_count * sizeof(SpEdge), MCXT_ALLOC_HUGE);
        sstate->count = kept_count;
        sstate->call_idx = 0;
        if (kept_count > 0)
            memcpy(sstate->edges, kept, kept_count * sizeof(SpEdge));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = sstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    sstate = (SpState *) funcctx->user_fctx;

    if (sstate->call_idx < sstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = sstate->call_idx++;

        values[0] = Int64GetDatum(sstate->edges[idx].from_node);
        values[1] = Int64GetDatum(sstate->edges[idx].to_node);
        values[2] = Float8GetDatum(sstate->edges[idx].weight);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_sparsification_quality
 *
 * Measure how well a sparsification preserves graph properties.
 * Compares original graph metrics with what a sparsified version would look like.
 *
 * Returns (metric, original, sparsified_estimate) showing how well
 * key properties are preserved at a given keep probability.
 *
 * Parameters:
 *   keep_probability: edge retention probability (default 0.5)
 */
Datum
pdb_sparsification_quality(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        char   *metric;
        float8  original;
        float8  estimated;
    } QualEntry;

    typedef struct {
        QualEntry *entries;
        int count;
        int call_idx;
    } QualState;

    QualState *qstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        float8 keep_prob = PG_NARGS() > 0 ? PG_GETARG_FLOAT8(0) : 0.5;
        int i, j, k;

        funcctx = SRF_FIRSTCALL_INIT();

        if (keep_prob <= 0) keep_prob = 0.01;
        if (keep_prob > 1) keep_prob = 1;

        int n = 0;
        int64 *node_ids = NULL;
        int32 *degrees = NULL;
        bool *adj = NULL;
        int undirected = 0;
        bool used_csr = false;

        /* Read the graph store when graphview_default() serves this
         * snapshot; otherwise read the tables through SPI below. */
        {
        GraphView *gv = graphview_default();
        if (gv != NULL)
        {
            int64 *all_nodes;
            int32  all_n = 0;

            all_nodes = graphview_get_all_nodes(gv, &all_n);
            if (all_nodes && all_n > 0)
            {
                HASHCTL hash_ctl;
                HTAB *id_to_index;
                bool found;

                n = all_n;
                node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
                memcpy(node_ids, all_nodes, n * sizeof(int64));
                pfree(all_nodes);
                degrees = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_sparsification_quality");

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = 2 * sizeof(int64);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("sparsq_id_to_index", n, &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < n; i++)
                {
                    int64 *ent = (int64 *) hash_search(id_to_index, &node_ids[i],
                                                       HASH_ENTER, &found);
                    if (!found) ent[1] = i;
                }

                for (i = 0; i < n; i++)
                {
                    int32 nc = 0;
                    int64 *nb = graphview_get_neighbors(gv, node_ids[i], &nc);
                    int kk;
                    CHECK_FOR_INTERRUPTS();
                    if (!nb) continue;
                    for (kk = 0; kk < nc; kk++)
                    {
                        int64 *ent = (int64 *) hash_search(id_to_index, &nb[kk],
                                                           HASH_FIND, NULL);
                        if (ent)
                        {
                            int idx = ent[1];
                            if (!adj[i * n + idx])
                            {
                                adj[i * n + idx] = true;
                                adj[idx * n + i] = true;
                                degrees[i]++;
                                degrees[idx]++;
                                undirected++;
                            }
                        }
                    }
                }

                hash_destroy(id_to_index);
                used_csr = true;
            }
            else if (all_nodes)
            {
                pfree(all_nodes);
            }
        }
        }  /* end GraphView gv scope */

        if (!used_csr) {
        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        {
            StringInfoData q;
            int gid = get_current_graph_id();
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
            appendStringInfoString(&q,
                "ORDER BY n.node_id");
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "sparsify_quality: failed to load nodes");
            pfree(q.data);
        }

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        degrees = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_sparsification_quality");

        {
            StringInfoData q;
            int gid = get_current_graph_id();
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "sparsify_quality: failed to load edges");
            pfree(q.data);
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
                degrees[fi]++;
                degrees[ti]++;
                undirected++;
            }
        }

        SPI_finish();
        } /* end !used_csr */

        /* Compute original metrics */
        float8 orig_avg_deg = 0;
        int64 orig_triangles = 0;
        float8 orig_density = (n > 1) ? (2.0 * undirected) / ((float8)n * (n - 1)) : 0;

        for (i = 0; i < n; i++)
            orig_avg_deg += degrees[i];
        orig_avg_deg /= (n > 0 ? n : 1);

        for (i = 0; i < n; i++) {
            for (j = i + 1; j < n; j++) {
                CHECK_FOR_INTERRUPTS();
                if (!adj[i * n + j]) continue;
                for (k = j + 1; k < n; k++) {
                    if (adj[i * n + k] && adj[j * n + k])
                        orig_triangles++;
                }
            }
        }

        /* Estimated metrics after sparsification */
        float8 est_edges = undirected * keep_prob;
        float8 est_avg_deg = orig_avg_deg * keep_prob;
        float8 est_density = orig_density * keep_prob;
        float8 est_triangles = orig_triangles * keep_prob * keep_prob * keep_prob;

        /* Build results */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        qstate = palloc(sizeof(QualState));
        qstate->count = 4;
        qstate->call_idx = 0;
        qstate->entries = palloc(4 * sizeof(QualEntry));

        qstate->entries[0].metric = pstrdup("edges");
        qstate->entries[0].original = undirected;
        qstate->entries[0].estimated = est_edges;

        qstate->entries[1].metric = pstrdup("avg_degree");
        qstate->entries[1].original = orig_avg_deg;
        qstate->entries[1].estimated = est_avg_deg;

        qstate->entries[2].metric = pstrdup("density");
        qstate->entries[2].original = orig_density;
        qstate->entries[2].estimated = est_density;

        qstate->entries[3].metric = pstrdup("triangles");
        qstate->entries[3].original = orig_triangles;
        qstate->entries[3].estimated = est_triangles;

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = qstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    qstate = (QualState *) funcctx->user_fctx;

    if (qstate->call_idx < qstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = qstate->call_idx++;

        values[0] = CStringGetTextDatum(qstate->entries[idx].metric);
        values[1] = Float8GetDatum(qstate->entries[idx].original);
        values[2] = Float8GetDatum(qstate->entries[idx].estimated);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
