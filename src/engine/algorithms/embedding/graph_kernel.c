/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Kernels
 * =============
 * Compute graph similarity using kernel methods for machine learning.
 *
 * Graph kernels measure similarity between graphs or substructures
 * within a graph. They form the basis for graph-level ML tasks.
 *
 * Provides:
 * - Weisfeiler-Lehman subtree kernel features
 * - Random walk kernel similarity
 *
 * Use Cases:
 * - Graph classification (molecular property prediction)
 * - Graph similarity search
 * - Anomaly detection in graph databases
 *
 * References:
 * - Shervashidze et al. (2011): "Weisfeiler-Lehman Graph Kernels"
 * - Vishwanathan et al. (2010): "Graph Kernels"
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
#include <string.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_wl_features);
PG_FUNCTION_INFO_V1(pdb_walk_kernel);

/*
 * Simple hash function for WL labeling
 */
static uint32
wl_hash(int *labels, int count, int base_label)
{
    uint32 h = (uint32)base_label;
    for (int i = 0; i < count; i++) {
        h = h * 31 + (uint32)labels[i];
    }
    return h;
}

/*
 * pdb_wl_features
 *
 * Compute Weisfeiler-Lehman subtree kernel features.
 * Each iteration refines node labels based on neighborhood structure.
 * The resulting label histogram is a feature vector for the graph.
 *
 * Returns (iteration, label_hash, count).
 */
Datum
pdb_wl_features(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    FuncCallContext *funcctx;

    typedef struct {
        int32  iteration;
        int32  label_hash;
        int32  count;
    } WLEntry;

    typedef struct {
        WLEntry *entries;
        int count;
        int call_idx;
    } WLState;

    WLState *wlstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        int wl_iterations = PG_GETARG_INT32(0);
        int gid = get_current_graph_id();
        StringInfoData q;

        if (wl_iterations < 1) wl_iterations = 3;
        if (wl_iterations > 10) wl_iterations = 10;

        funcctx = SRF_FIRSTCALL_INIT();

        int n = 0;
        int64 *node_ids = NULL;
        int *deg = NULL;
        bool *adj = NULL;
        bool used_csr = false;

        /* Read the graph from the store through GraphView when it can
         * answer for this snapshot; otherwise the SQL path below does. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("wl_features", reads, lengthof(reads));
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
                deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_wl_features");

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = 2 * sizeof(int64);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("wl_id_to_index", n, &hash_ctl,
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
                                deg[i]++;
                                deg[idx]++;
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

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&q,
            "ORDER BY n.node_id");
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "wl_features: failed to load nodes");
        pfree(q.data);

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_wl_features");

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "wl_features: failed to load edges");
        pfree(q.data);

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
        } /* end !used_csr */

        (void)node_ids;

        /* WL iteration: initial labels = degree */
        int *labels = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *new_labels = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *neighbor_labels = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++)
            labels[i] = deg[i];

        /* Collect features: (iteration, label, count) */
        int max_features = (wl_iterations + 1) * n;
        WLEntry *results = palloc(max_features * sizeof(WLEntry));
        int result_count = 0;

        /* Iteration 0: initial label histogram */
        for (i = 0; i < n; i++) {
            /* Check whether this label already exists */
            bool found = false;
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < result_count; j++) {
                if (results[j].iteration == 0 && results[j].label_hash == labels[i]) {
                    results[j].count++;
                    found = true;
                    break;
                }
            }
            if (!found && result_count < max_features) {
                results[result_count].iteration = 0;
                results[result_count].label_hash = labels[i];
                results[result_count].count = 1;
                result_count++;
            }
        }

        /* WL iterations */
        for (int iter = 1; iter <= wl_iterations; iter++) {
            for (i = 0; i < n; i++) {
                CHECK_FOR_INTERRUPTS();

                /* Gather sorted neighbor labels */
                int ndeg = 0;
                for (j = 0; j < n; j++) {
                    if (adj[i * n + j])
                        neighbor_labels[ndeg++] = labels[j];
                }
                /* Sort neighbor labels */
                for (int a = 0; a < ndeg - 1; a++) {
                    CHECK_FOR_INTERRUPTS();
                    for (int b = a + 1; b < ndeg; b++) {
                        if (neighbor_labels[b] < neighbor_labels[a]) {
                            int tmp = neighbor_labels[a];
                            neighbor_labels[a] = neighbor_labels[b];
                            neighbor_labels[b] = tmp;
                        }
                    }
                }
                new_labels[i] = (int)wl_hash(neighbor_labels, ndeg, labels[i]);
            }
            memcpy(labels, new_labels, n * sizeof(int));

            /* Add histogram for this iteration */
            for (i = 0; i < n; i++) {
                bool found = false;
                CHECK_FOR_INTERRUPTS();
                for (j = 0; j < result_count; j++) {
                    if (results[j].iteration == iter && results[j].label_hash == labels[i]) {
                        results[j].count++;
                        found = true;
                        break;
                    }
                }
                if (!found && result_count < max_features) {
                    results[result_count].iteration = iter;
                    results[result_count].label_hash = labels[i];
                    results[result_count].count = 1;
                    result_count++;
                }
            }
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        wlstate = palloc(sizeof(WLState));
        wlstate->entries = palloc_extended(result_count * sizeof(WLEntry), MCXT_ALLOC_HUGE);
        wlstate->count = result_count;
        wlstate->call_idx = 0;
        memcpy(wlstate->entries, results, result_count * sizeof(WLEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = wlstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    wlstate = (WLState *) funcctx->user_fctx;

    if (wlstate->call_idx < wlstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = wlstate->call_idx++;

        values[0] = Int32GetDatum(wlstate->entries[idx].iteration);
        values[1] = Int32GetDatum(wlstate->entries[idx].label_hash);
        values[2] = Int32GetDatum(wlstate->entries[idx].count);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_walk_kernel
 *
 * Compute random walk kernel features for each node.
 * The walk kernel counts walks of different lengths starting from each node.
 *
 * Returns (node_id, walk_length, walk_count).
 */
Datum
pdb_walk_kernel(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  walk_length;
        int64  walk_count;
    } WKEntry;

    typedef struct {
        WKEntry *entries;
        int count;
        int call_idx;
    } WKState;

    WKState *wkstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        int max_length = PG_GETARG_INT32(0);
        int gid = get_current_graph_id();
        StringInfoData q;

        if (max_length < 1) max_length = 3;
        if (max_length > 10) max_length = 10;

        funcctx = SRF_FIRSTCALL_INIT();

        int n = 0;
        int64 *node_ids = NULL;
        bool *adj = NULL;
        bool used_csr = false;

        /* Read the graph from the store through GraphView when it can
         * answer for this snapshot; otherwise the SQL path below does. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("walk_kernel", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_walk_kernel");

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = 2 * sizeof(int64);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("wk_id_to_index", n, &hash_ctl,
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
                            adj[i * n + idx] = true;
                            adj[idx * n + i] = true;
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

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&q,
            "ORDER BY n.node_id");
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "walk_kernel: failed to load nodes");
        pfree(q.data);

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_walk_kernel");

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "walk_kernel: failed to load edges");
        pfree(q.data);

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
            if (fi >= 0 && ti >= 0) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
            }
        }

        SPI_finish();
        } /* end !used_csr */

        /* Count walks of each length from each node using matrix power */
        /* walks[i] = number of walks of current length starting from i */
        int64 *cur = pdb_dense_alloc(CurrentMemoryContext, n, sizeof(int64), false, "pdb_walk_kernel");
        int64 *next = pdb_dense_alloc(CurrentMemoryContext, n, sizeof(int64), false, "pdb_walk_kernel");

        /* Initialize: walks of length 0 = identity */
        memset(cur, 0, pdb_dense_bytes(n, sizeof(int64), "pdb_walk_kernel"));
        for (i = 0; i < n; i++)
            cur[i * n + i] = 1;

        int total_entries = n * max_length;
        WKEntry *results = palloc(total_entries * sizeof(WKEntry));
        int result_count = 0;

        for (int len = 1; len <= max_length; len++) {
            /* Matrix multiply: next = cur * adj */
            memset(next, 0, pdb_dense_bytes(n, sizeof(int64), "pdb_walk_kernel"));
            for (i = 0; i < n; i++) {
                CHECK_FOR_INTERRUPTS();
                for (j = 0; j < n; j++) {
                    CHECK_FOR_INTERRUPTS();
                    if (cur[i * n + j] == 0) continue;
                    for (int k = 0; k < n; k++) {
                        if (adj[j * n + k])
                            next[i * n + k] += cur[i * n + j];
                    }
                }
            }

            /* Sum walks from each source node */
            for (i = 0; i < n; i++) {
                int64 total = 0;
                CHECK_FOR_INTERRUPTS();
                for (j = 0; j < n; j++)
                    total += next[i * n + j];
                results[result_count].node_id = node_ids[i];
                results[result_count].walk_length = len;
                results[result_count].walk_count = total;
                result_count++;
            }

            /* Swap cur and next */
            int64 *tmp = cur;
            cur = next;
            next = tmp;
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        wkstate = palloc(sizeof(WKState));
        wkstate->entries = palloc_extended(result_count * sizeof(WKEntry), MCXT_ALLOC_HUGE);
        wkstate->count = result_count;
        wkstate->call_idx = 0;
        memcpy(wkstate->entries, results, result_count * sizeof(WKEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = wkstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    wkstate = (WKState *) funcctx->user_fctx;

    if (wkstate->call_idx < wkstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = wkstate->call_idx++;

        values[0] = Int64GetDatum(wkstate->entries[idx].node_id);
        values[1] = Int32GetDatum(wkstate->entries[idx].walk_length);
        values[2] = Int64GetDatum(wkstate->entries[idx].walk_count);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
