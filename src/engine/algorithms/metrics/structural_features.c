/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Structural Feature Extraction
 * ==============================
 * Extract per-node structural features for graph machine learning.
 *
 * Computes a feature vector per node combining multiple structural
 * properties. Useful as input to external ML models.
 *
 * Provides:
 * - Node structural features: degree, clustering, centrality combo
 * - Graph-level features: summary statistics of the graph
 *
 * Use Cases:
 * - Feature engineering for graph neural networks
 * - Node classification input
 * - Graph-level classification
 *
 * References:
 * - Henderson et al. (2012): "RolX: structural role extraction"
 * - Narayanan et al. (2017): "graph2vec: Learning distributed representations"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/hsearch.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <string.h>
#include <math.h>
#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_structural_features);
PG_FUNCTION_INFO_V1(pdb_graph_features);

/* Hash entry mapping a node id to its dense index */
typedef struct
{
    int64 id;
    int32 idx;
} SFIdEntry;

/*
 * pdb_structural_features
 *
 * Extract structural features per node:
 * - degree, clustering coefficient, avg neighbor degree,
 *   eccentricity (largest breadth-first search (BFS) distance), closeness
 *
 * Returns (node_id, degree, clustering_coeff, avg_neighbor_degree,
 *          eccentricity, closeness).
 */
Datum
pdb_structural_features(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  degree;
        float8 clustering;
        float8 avg_nbr_degree;
        int32  eccentricity;
        float8 closeness;
    } SFEntry;

    typedef struct {
        SFEntry *entries;
        int count;
        int call_idx;
    } SFState;

    SFState *sfstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

        int n = 0;
        int64 *node_ids = NULL;
        bool *adj = NULL;
        int *deg = NULL;
        bool used_csr = false;

        /* Read the graph from the store when graphview_default() answers. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("structural_features", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_structural_features");
                deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = sizeof(SFIdEntry);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("sf_id_to_index", n, &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < n; i++)
                {
                    SFIdEntry *ent = (SFIdEntry *) hash_search(id_to_index, &node_ids[i],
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
                        SFIdEntry *ent = (SFIdEntry *) hash_search(id_to_index, &nb[kk],
                                                           HASH_FIND, NULL);
                        if (ent)
                        {
                            int idx = ent->idx;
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
            elog(ERROR, "struct_feat: failed to load nodes");

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_structural_features");
        deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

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
            elog(ERROR, "struct_feat: failed to load edges");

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
            if (fi >= 0 && ti >= 0 && !adj[fi * n + ti]) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
                deg[fi]++;
                deg[ti]++;
            }
        }

        SPI_finish();
        } /* end !used_csr */

        /* Compute features for each node */
        SFEntry *results = palloc_extended(n * sizeof(SFEntry), MCXT_ALLOC_HUGE);
        int *dist = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            results[i].node_id = node_ids[i];
            results[i].degree = deg[i];

            /* Clustering coefficient */
            if (deg[i] < 2) {
                results[i].clustering = 0.0;
            } else {
                int triangles = 0;
                for (j = 0; j < n; j++) {
                    CHECK_FOR_INTERRUPTS();
                    if (!adj[i * n + j]) continue;
                    for (int k = j + 1; k < n; k++) {
                        if (adj[i * n + k] && adj[j * n + k])
                            triangles++;
                    }
                }
                results[i].clustering = (2.0 * triangles) / ((double)deg[i] * (deg[i] - 1));
            }

            /* Average neighbor degree */
            double nbr_deg_sum = 0;
            for (j = 0; j < n; j++) {
                if (adj[i * n + j])
                    nbr_deg_sum += deg[j];
            }
            results[i].avg_nbr_degree = (deg[i] > 0) ? nbr_deg_sum / deg[i] : 0.0;

            /* BFS for eccentricity and closeness */
            for (j = 0; j < n; j++) dist[j] = -1;
            dist[i] = 0;
            int qh = 0, qt = 0;
            queue[qt++] = i;
            while (qh < qt) {
                int v = queue[qh++];
                CHECK_FOR_INTERRUPTS();
                for (j = 0; j < n; j++) {
                    if (adj[v * n + j] && dist[j] < 0) {
                        dist[j] = dist[v] + 1;
                        queue[qt++] = j;
                    }
                }
            }

            int max_dist = 0;
            double sum_dist = 0;
            int reachable = 0;
            for (j = 0; j < n; j++) {
                if (j != i && dist[j] > 0) {
                    if (dist[j] > max_dist) max_dist = dist[j];
                    sum_dist += dist[j];
                    reachable++;
                }
            }
            results[i].eccentricity = max_dist;
            results[i].closeness = (sum_dist > 0) ? (double)reachable / sum_dist : 0.0;
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        sfstate = palloc(sizeof(SFState));
        sfstate->entries = palloc_extended(n * sizeof(SFEntry), MCXT_ALLOC_HUGE);
        sfstate->count = n;
        sfstate->call_idx = 0;
        memcpy(sfstate->entries, results, n * sizeof(SFEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = sfstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    sfstate = (SFState *) funcctx->user_fctx;

    if (sfstate->call_idx < sfstate->count) {
        Datum values[6];
        bool nulls[6] = {false, false, false, false, false, false};
        HeapTuple tuple;
        int idx = sfstate->call_idx++;

        values[0] = Int64GetDatum(sfstate->entries[idx].node_id);
        values[1] = Int32GetDatum(sfstate->entries[idx].degree);
        values[2] = Float8GetDatum(sfstate->entries[idx].clustering);
        values[3] = Float8GetDatum(sfstate->entries[idx].avg_nbr_degree);
        values[4] = Int32GetDatum(sfstate->entries[idx].eccentricity);
        values[5] = Float8GetDatum(sfstate->entries[idx].closeness);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_graph_features
 *
 * Compute graph-level summary features.
 * Returns (num_nodes, num_edges, avg_degree, density, avg_clustering,
 *          diameter, avg_path_length).
 */
Datum
pdb_graph_features(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
    TupleDesc tupdesc;
    Datum values[7];
    bool nulls[7] = {false, false, false, false, false, false, false};
    HeapTuple tuple;
    MemoryContext caller_ctx = CurrentMemoryContext;
    int i, j;
    int n = 0;
    int64 *node_ids = NULL;
    bool *adj = NULL;
    int *deg = NULL;
    int unique_edges = 0;
    bool used_csr = false;

    /* Read the graph from the store when graphview_default() answers. */
    {
    GraphView *gv = graphview_default();
    /* a caller row security restricts: the masked view of what its
     * policies admit, where the store can give one */
    if (gv == NULL)
        gv = algo_view_under_row_security("graph_features", reads, lengthof(reads));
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
            adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_graph_features");
            deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

            memset(&hash_ctl, 0, sizeof(hash_ctl));
            hash_ctl.keysize = sizeof(int64);
            hash_ctl.entrysize = sizeof(SFIdEntry);
            hash_ctl.hcxt = CurrentMemoryContext;
            id_to_index = hash_create("gf_id_to_index", n, &hash_ctl,
                                      HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
            for (i = 0; i < n; i++)
            {
                SFIdEntry *ent = (SFIdEntry *) hash_search(id_to_index, &node_ids[i],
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
                    SFIdEntry *ent = (SFIdEntry *) hash_search(id_to_index, &nb[kk],
                                                       HASH_FIND, NULL);
                    if (ent)
                    {
                        int idx = ent->idx;
                        if (i != idx && !adj[i * n + idx])
                        {
                            adj[i * n + idx] = true;
                            adj[idx * n + i] = true;
                            deg[i]++;
                            deg[idx]++;
                            unique_edges++;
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
        elog(ERROR, "graph_feat: failed to load nodes");

    n = SPI_processed;
    node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

    for (i = 0; i < n; i++) {
        bool isnull;
        node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
    }

    adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_graph_features");
    deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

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
        elog(ERROR, "graph_feat: failed to load edges");

    int num_edges_raw = SPI_processed;
    for (i = 0; i < num_edges_raw; i++) {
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
        if (fi >= 0 && ti >= 0 && fi != ti && !adj[fi * n + ti]) {
            adj[fi * n + ti] = true;
            adj[ti * n + fi] = true;
            deg[fi]++;
            deg[ti]++;
            unique_edges++;
        }
    }

    SPI_finish();
    } /* end !used_csr */

    /* Compute aggregate features */
    double avg_deg = (n > 0) ? (2.0 * unique_edges) / n : 0;
    double density = (n > 1) ? (2.0 * unique_edges) / ((double)n * (n - 1)) : 0;

    /* Average clustering coefficient */
    double total_cc = 0;
    for (i = 0; i < n; i++) {
        CHECK_FOR_INTERRUPTS();
        if (deg[i] < 2) continue;
        int tri = 0;
        for (j = 0; j < n; j++) {
            CHECK_FOR_INTERRUPTS();
            if (!adj[i * n + j]) continue;
            for (int k = j + 1; k < n; k++) {
                if (adj[i * n + k] && adj[j * n + k])
                    tri++;
            }
        }
        total_cc += (2.0 * tri) / ((double)deg[i] * (deg[i] - 1));
    }
    double avg_cc = (n > 0) ? total_cc / n : 0;

    /* Diameter and average path length via BFS from all nodes */
    int *dist = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
    int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
    int diameter = 0;
    double total_path_len = 0;
    int path_count = 0;

    for (i = 0; i < n; i++) {
        CHECK_FOR_INTERRUPTS();
        for (j = 0; j < n; j++) dist[j] = -1;
        dist[i] = 0;
        int qh = 0, qt = 0;
        queue[qt++] = i;
        while (qh < qt) {
            int v = queue[qh++];
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) {
                if (adj[v * n + j] && dist[j] < 0) {
                    dist[j] = dist[v] + 1;
                    queue[qt++] = j;
                }
            }
        }
        for (j = 0; j < n; j++) {
            if (j != i && dist[j] > 0) {
                if (dist[j] > diameter) diameter = dist[j];
                total_path_len += dist[j];
                path_count++;
            }
        }
    }
    double avg_path = (path_count > 0) ? total_path_len / path_count : 0;

    if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
        elog(ERROR, "return type must be a row type");
    tupdesc = BlessTupleDesc(tupdesc);

    values[0] = Int32GetDatum(n);
    values[1] = Int32GetDatum(unique_edges);
    values[2] = Float8GetDatum(avg_deg);
    values[3] = Float8GetDatum(density);
    values[4] = Float8GetDatum(avg_cc);
    values[5] = Int32GetDatum(diameter);
    values[6] = Float8GetDatum(avg_path);

    tuple = heap_form_tuple(tupdesc, values, nulls);
    PG_RETURN_DATUM(HeapTupleGetDatum(tuple));
}
