/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Edge Metrics
 * ============
 * Compute per-edge structural metrics.
 *
 * Provides:
 * - Edge embeddedness: fraction of mutual neighbors for each edge
 * - Edge clustering coefficient: triangle density around each edge
 *
 * Edge metrics complement node metrics for understanding local structure.
 *
 * Use Cases:
 * - Identifying strong vs weak ties (Granovetter)
 * - Edge importance ranking
 * - Community boundary detection
 *
 * References:
 * - Granovetter (1973): "The Strength of Weak Ties"
 * - Onnela et al. (2007): "Structure and tie strengths in mobile networks"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/hsearch.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <math.h>
#include <string.h>
#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_edge_embeddedness);
PG_FUNCTION_INFO_V1(pdb_edge_clustering);

/* Hash entry mapping a node id to its dense index */
typedef struct
{
    int64 id;
    int32 idx;
} IdIdxEntry;

/*
 * pdb_edge_embeddedness
 *
 * For each edge (u,v), compute the embeddedness:
 * |N(u) ∩ N(v)| / |N(u) ∪ N(v) \ {u,v}|
 *
 * High embeddedness = strong tie (embedded in dense community).
 * Low embeddedness = weak tie (bridge between communities).
 *
 * Returns (from_node, to_node, common_neighbors, embeddedness).
 */
Datum
pdb_edge_embeddedness(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
    FuncCallContext *funcctx;

    typedef struct {
        int64  from_node;
        int64  to_node;
        int32  common;
        float8 embeddedness;
    } EEEntry;

    typedef struct {
        EEEntry *entries;
        int count;
        int call_idx;
    } EEState;

    EEState *eestate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j, k;

        funcctx = SRF_FIRSTCALL_INIT();

        int n = 0;
        int64 *node_ids = NULL;
        bool *adj = NULL;
        int *ef = NULL;
        int *et = NULL;
        int edge_count = 0;
        bool used_csr = false;

        /* Read the graph from the store when graphview_default() answers. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("edge_embeddedness", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_edge_embeddedness");
                ef = pdb_dense_alloc(CurrentMemoryContext, n, sizeof(int), false, "pdb_edge_embeddedness");
                et = pdb_dense_alloc(CurrentMemoryContext, n, sizeof(int), false, "pdb_edge_embeddedness");

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = sizeof(IdIdxEntry);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("embed_id_to_index", n, &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < n; i++)
                {
                    IdIdxEntry *ent = (IdIdxEntry *) hash_search(id_to_index, &node_ids[i],
                                                                 HASH_ENTER, &found);
                    if (!found) ent->idx = i;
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
                        IdIdxEntry *ent = (IdIdxEntry *) hash_search(id_to_index, &nb[kk],
                                                                     HASH_FIND, NULL);
                        if (ent)
                        {
                            int idx = ent->idx;
                            if (i < idx && !adj[i * n + idx])
                            {
                                adj[i * n + idx] = true;
                                adj[idx * n + i] = true;
                                ef[edge_count] = i;
                                et[edge_count] = idx;
                                edge_count++;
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
            elog(ERROR, "embed: failed to load nodes");

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_edge_embeddedness");
        /* Read after SPI_finish: in the caller's context, as adj is. */
        ef = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_edge_embeddedness");
        et = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_edge_embeddedness");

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
            elog(ERROR, "embed: failed to load edges");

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
            /* Undirected: an edge stored high-to-low is the same edge */
            if (fi > ti) { int t_ = fi; fi = ti; ti = t_; }
            if (fi >= 0 && fi != ti && !adj[fi * n + ti]) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
                ef[edge_count] = fi;
                et[edge_count] = ti;
                edge_count++;
            }
        }

        SPI_finish();
        } /* end !used_csr */

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        eestate = palloc(sizeof(EEState));
        eestate->entries = palloc_extended(edge_count * sizeof(EEEntry), MCXT_ALLOC_HUGE);
        eestate->count = edge_count;
        eestate->call_idx = 0;

        for (i = 0; i < edge_count; i++) {
            int u = ef[i], v = et[i];
            int common_count = 0, union_count = 0;

            CHECK_FOR_INTERRUPTS();

            for (k = 0; k < n; k++) {
                if (k == u || k == v) continue;
                bool nu = adj[u * n + k];
                bool nv = adj[v * n + k];
                if (nu && nv) common_count++;
                if (nu || nv) union_count++;
            }

            eestate->entries[i].from_node = node_ids[u];
            eestate->entries[i].to_node = node_ids[v];
            eestate->entries[i].common = common_count;
            eestate->entries[i].embeddedness = (union_count > 0) ?
                (float8)common_count / union_count : 0;
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = eestate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    eestate = (EEState *) funcctx->user_fctx;

    if (eestate->call_idx < eestate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = eestate->call_idx++;

        values[0] = Int64GetDatum(eestate->entries[idx].from_node);
        values[1] = Int64GetDatum(eestate->entries[idx].to_node);
        values[2] = Int32GetDatum(eestate->entries[idx].common);
        values[3] = Float8GetDatum(eestate->entries[idx].embeddedness);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_edge_clustering
 *
 * Edge clustering coefficient: fraction of triangles containing
 * this edge relative to the maximum possible.
 *
 * ECC(u,v) = (z_uv + 1) / (min(d_u - 1, d_v - 1))
 * where z_uv is the number of triangles containing edge (u,v).
 *
 * Returns (from_node, to_node, triangles, edge_clustering_coeff).
 */
Datum
pdb_edge_clustering(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
    FuncCallContext *funcctx;

    typedef struct {
        int64  from_node;
        int64  to_node;
        int32  triangles;
        float8 ecc;
    } ECEntry;

    typedef struct {
        ECEntry *entries;
        int count;
        int call_idx;
    } ECState;

    ECState *ecstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j, k;
        int n = 0;
        int64 *node_ids = NULL;
        int32 *degrees = NULL;
        bool *adj = NULL;
        int *ef = NULL;
        int *et = NULL;
        int edge_count = 0;
        bool used_csr = false;

        funcctx = SRF_FIRSTCALL_INIT();

        /* Read the graph from the store when graphview_default() answers. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("edge_clustering", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_edge_clustering");
                ef = pdb_dense_alloc(CurrentMemoryContext, n, sizeof(int), false, "pdb_edge_clustering");
                et = pdb_dense_alloc(CurrentMemoryContext, n, sizeof(int), false, "pdb_edge_clustering");

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = sizeof(IdIdxEntry);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("edge_cc_id_to_index", n, &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < n; i++)
                {
                    IdIdxEntry *ent = (IdIdxEntry *) hash_search(id_to_index, &node_ids[i],
                                                                 HASH_ENTER, &found);
                    if (!found) ent->idx = i;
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
                        IdIdxEntry *ent = (IdIdxEntry *) hash_search(id_to_index, &nb[kk],
                                                                     HASH_FIND, NULL);
                        if (ent)
                        {
                            int idx = ent->idx;
                            if (i < idx && !adj[i * n + idx])
                            {
                                adj[i * n + idx] = true;
                                adj[idx * n + i] = true;
                                degrees[i]++;
                                degrees[idx]++;
                                ef[edge_count] = i;
                                et[edge_count] = idx;
                                edge_count++;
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
            elog(ERROR, "edge_cc: failed to load nodes");

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        degrees = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_edge_clustering");
        /* Read after SPI_finish: in the caller's context, as adj is. */
        ef = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_edge_clustering");
        et = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_edge_clustering");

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
            elog(ERROR, "edge_cc: failed to load edges");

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
            /* Undirected: an edge stored high-to-low is the same edge */
            if (fi > ti) { int t_ = fi; fi = ti; ti = t_; }
            if (fi >= 0 && fi != ti && !adj[fi * n + ti]) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
                degrees[fi]++;
                degrees[ti]++;
                ef[edge_count] = fi;
                et[edge_count] = ti;
                edge_count++;
            }
        }

        SPI_finish();
        } /* end !used_csr */

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        ecstate = palloc(sizeof(ECState));
        ecstate->entries = palloc_extended(edge_count * sizeof(ECEntry), MCXT_ALLOC_HUGE);
        ecstate->count = edge_count;
        ecstate->call_idx = 0;

        for (i = 0; i < edge_count; i++) {
            int u = ef[i], v = et[i];
            int tri = 0;
            int min_d;
            float8 ecc_val;

            CHECK_FOR_INTERRUPTS();

            for (k = 0; k < n; k++) {
                if (adj[u * n + k] && adj[v * n + k])
                    tri++;
            }

            min_d = (degrees[u] < degrees[v]) ? degrees[u] : degrees[v];

            /* ECC = (z + 1) / (min(du-1, dv-1)) */
            ecc_val = (min_d > 1) ? (float8)(tri + 1) / (min_d - 1) : 1.0;

            ecstate->entries[i].from_node = node_ids[u];
            ecstate->entries[i].to_node = node_ids[v];
            ecstate->entries[i].triangles = tri;
            ecstate->entries[i].ecc = ecc_val;
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = ecstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    ecstate = (ECState *) funcctx->user_fctx;

    if (ecstate->call_idx < ecstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = ecstate->call_idx++;

        values[0] = Int64GetDatum(ecstate->entries[idx].from_node);
        values[1] = Int64GetDatum(ecstate->entries[idx].to_node);
        values[2] = Int32GetDatum(ecstate->entries[idx].triangles);
        values[3] = Float8GetDatum(ecstate->entries[idx].ecc);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
