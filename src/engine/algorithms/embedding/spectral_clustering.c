/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Spectral Clustering
 * ===================
 * Partition the graph using spectral methods based on the Laplacian.
 *
 * Uses the Fiedler vector (second smallest eigenvector of the Laplacian)
 * to partition nodes.
 *
 * Provides:
 * - Fiedler vector: the second eigenvector, by inverse iteration
 * - Spectral partition: k equal runs of the nodes in Fiedler order
 *
 * Use Cases:
 * - Graph bisection and partitioning
 * - Image segmentation
 * - VLSI circuit layout
 *
 * References:
 * - Fiedler (1973): "Algebraic connectivity of graphs"
 * - Shi & Malik (2000): "Normalized cuts and image segmentation"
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
#include <math.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_fiedler_vector);
PG_FUNCTION_INFO_V1(pdb_spectral_partition);

/*
 * fiedler_compute
 *
 * Fill v[0..n-1] with the unit Fiedler vector of the undirected graph
 * given by the dense adjacency adj (n x n) and its degrees.
 */
static void
fiedler_compute(int n, const bool *adj, const int *deg, const int64 *node_ids,
                int max_iter, double *v)
{
    int i, j;

    /*
     * The Fiedler vector: the eigenvector of the second-smallest
     * Laplacian eigenvalue.  On a connected graph, M = L + 11^T/n is
     * positive definite with L's eigenvectors (1 maps to 1), so inverse
     * iteration on M, kept orthogonal to 1, converges to it at the rate
     * lambda2/lambda3.  On a disconnected graph lambda2 is 0 and its
     * eigenvectors only separate components: the vector returned is the
     * one separating the largest component from the rest.
     */
    double *w = palloc_extended(n * sizeof(double), MCXT_ALLOC_HUGE);
    int    *comp = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
    int    *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
    int     ncomp = 0, big = 0, big_size = 0;

    for (i = 0; i < n; i++) comp[i] = -1;
    for (i = 0; i < n; i++) {
        int qh = 0, qt = 0, size = 0;

        if (comp[i] >= 0) continue;
        comp[i] = ncomp;
        queue[qt++] = i;
        while (qh < qt) {
            int u = queue[qh++];

            CHECK_FOR_INTERRUPTS();
            size++;
            for (j = 0; j < n; j++)
                if (adj[u * n + j] && comp[j] < 0) { comp[j] = ncomp; queue[qt++] = j; }
        }
        if (size > big_size) { big_size = size; big = ncomp; }
        ncomp++;
    }

    if (ncomp > 1) {
        for (i = 0; i < n; i++)
            v[i] = (comp[i] == big) ? 1.0 / big_size : -1.0 / (n - big_size);
    } else if (n > 1) {
        double *M = pdb_dense_alloc(CurrentMemoryContext, n, sizeof(double), false, "spectral partition");
        double  inv_n = 1.0 / n;
        int     k;

        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++)
                M[i * n + j] = (adj[i * n + j] ? -1.0 : 0.0) + inv_n;
            M[i * n + i] = deg[i] + inv_n;
        }
        /* Cholesky: the lower triangle of M becomes the factor C */
        for (k = 0; k < n; k++) {
            double d = M[k * n + k];

            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < k; j++) d -= M[k * n + j] * M[k * n + j];
            if (d <= 0)
                elog(ERROR, "fiedler_vector: the shifted Laplacian is not positive definite");
            M[k * n + k] = sqrt(d);
            for (i = k + 1; i < n; i++) {
                CHECK_FOR_INTERRUPTS();
                double x = M[i * n + k];

                for (j = 0; j < k; j++) x -= M[i * n + j] * M[k * n + j];
                M[i * n + k] = x / M[k * n + k];
            }
        }

        /* A start with no component along 1 and none forced to zero */
        for (i = 0; i < n; i++) v[i] = (i % 2 ? 1.0 : -1.0) + 0.01 * i;
        for (int iter = 0; iter < max_iter; iter++) {
            double mean = 0, norm = 0, diff = 0;

            CHECK_FOR_INTERRUPTS();
            for (i = 0; i < n; i++) mean += v[i];
            mean /= n;
            for (i = 0; i < n; i++) { v[i] -= mean; norm += v[i] * v[i]; }
            norm = sqrt(norm);
            if (norm < 1e-300) break;
            for (i = 0; i < n; i++) v[i] /= norm;

            /* w = M^-1 v: solve C y = v, then C^T w = y */
            for (i = 0; i < n; i++) {
                CHECK_FOR_INTERRUPTS();
                double x = v[i];

                for (j = 0; j < i; j++) x -= M[i * n + j] * w[j];
                w[i] = x / M[i * n + i];
            }
            for (i = n - 1; i >= 0; i--) {
                CHECK_FOR_INTERRUPTS();
                double x = w[i];

                for (j = i + 1; j < n; j++) x -= M[j * n + i] * w[j];
                w[i] = x / M[i * n + i];
            }
            mean = 0; norm = 0;
            for (i = 0; i < n; i++) mean += w[i];
            mean /= n;
            for (i = 0; i < n; i++) { w[i] -= mean; norm += w[i] * w[i]; }
            norm = sqrt(norm);
            if (norm < 1e-300) break;
            for (i = 0; i < n; i++) {
                double x = w[i] / norm;

                diff += fabs(x - v[i]);
                v[i] = x;
            }
            if (diff < 1e-12 * n) break;
        }
    } else {
        for (i = 0; i < n; i++) v[i] = 0;
    }

    /*
     * Unit length, and a fixed sign: the entry of the lowest node id
     * (among the nonzero ones) is negative, whatever order the nodes
     * were read in.
     */
    {
        double norm = 0;
        int    lead = -1;

        for (i = 0; i < n; i++) norm += v[i] * v[i];
        norm = sqrt(norm);
        if (norm > 0)
            for (i = 0; i < n; i++) v[i] /= norm;
        for (i = 0; i < n; i++)
            if (fabs(v[i]) > 1e-9 && (lead < 0 || node_ids[i] < node_ids[lead]))
                lead = i;
        if (lead >= 0 && v[lead] > 0)
            for (i = 0; i < n; i++) v[i] = -v[i];
    }
}

/*
 * pdb_fiedler_vector
 *
 * Compute the Fiedler vector by inverse iteration (see the body).
 * The Fiedler vector is the eigenvector of the second smallest
 * eigenvalue of the graph Laplacian.
 *
 * Returns (node_id, fiedler_value, partition).
 */
Datum
pdb_fiedler_vector(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        float8 fiedler_value;
        int32  partition;
    } FVEntry;

    typedef struct {
        FVEntry *entries;
        int count;
        int call_idx;
    } FVState;

    FVState *fvstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        int max_iter = PG_GETARG_INT32(0);
        int gid = get_current_graph_id();
        StringInfoData q;

        if (max_iter < 10) max_iter = 100;
        if (max_iter > 1000) max_iter = 1000;

        funcctx = SRF_FIRSTCALL_INIT();

        int n = 0;
        int64 *node_ids = NULL;
        bool *adj = NULL;
        int *deg = NULL;
        bool used_csr = false;

        /* Read the graph from the store through GraphView when it can
         * answer for this snapshot; otherwise the SQL path below does. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("fiedler_vector", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_fiedler_vector");
                deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = 2 * sizeof(int64);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("fiedler_id_to_index", n, &hash_ctl,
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
            elog(ERROR, "fiedler: failed to load nodes");
        pfree(q.data);

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_fiedler_vector");
        deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "fiedler: failed to load edges");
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

        double *v = palloc_extended(n * sizeof(double), MCXT_ALLOC_HUGE);

        fiedler_compute(n, adj, deg, node_ids, max_iter, v);

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        fvstate = palloc(sizeof(FVState));
        fvstate->entries = palloc_extended(n * sizeof(FVEntry), MCXT_ALLOC_HUGE);
        fvstate->count = n;
        fvstate->call_idx = 0;

        for (i = 0; i < n; i++) {
            fvstate->entries[i].node_id = node_ids[i];
            fvstate->entries[i].fiedler_value = v[i];
            fvstate->entries[i].partition = (v[i] >= 0) ? 1 : 2;
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = fvstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    fvstate = (FVState *) funcctx->user_fctx;

    if (fvstate->call_idx < fvstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = fvstate->call_idx++;

        values[0] = Int64GetDatum(fvstate->entries[idx].node_id);
        values[1] = Float8GetDatum(fvstate->entries[idx].fiedler_value);
        values[2] = Int32GetDatum(fvstate->entries[idx].partition);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_spectral_partition
 *
 * Partition the graph into k parts of equal size: the nodes ordered by
 * their Fiedler value, the order cut into k runs.
 *
 * Returns (node_id, partition_id, cut_edges, partition_size).
 */
Datum
pdb_spectral_partition(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  partition_id;
        int32  cut_edges;
        int32  partition_size;
    } SPEntry;

    typedef struct {
        SPEntry *entries;
        int count;
        int call_idx;
    } SPState;

    SPState *spstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        int k_parts = PG_GETARG_INT32(0);
        int gid = get_current_graph_id();
        StringInfoData q;

        if (k_parts < 2) k_parts = 2;
        if (k_parts > 8) k_parts = 8;

        funcctx = SRF_FIRSTCALL_INIT();

        int n = 0;
        int64 *node_ids = NULL;
        bool *adj = NULL;
        int *deg = NULL;
        bool used_csr = false;

        /* Read the graph from the store through GraphView when it can
         * answer for this snapshot; otherwise the SQL path below does. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("spectral_partition", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_spectral_partition");
                deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = 2 * sizeof(int64);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("specpart_id_to_index", n, &hash_ctl,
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
            elog(ERROR, "spectral_part: failed to load nodes");
        pfree(q.data);

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_spectral_partition");
        deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "spectral_part: failed to load edges");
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

        /* Order the nodes by their Fiedler value and cut the order into
           k parts of equal size */
        double *v = palloc_extended(n * sizeof(double), MCXT_ALLOC_HUGE);

        fiedler_compute(n, adj, deg, node_ids, 1000, v);

        /* Sort nodes by Fiedler value, assign partitions */
        int *order = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) order[i] = i;
        for (i = 0; i < n - 1; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = i + 1; j < n; j++) {
                /* Ties go to the lower node id, whatever the load order */
                if (v[order[j]] < v[order[i]] ||
                    (v[order[j]] == v[order[i]] &&
                     node_ids[order[j]] < node_ids[order[i]])) {
                    int tmp = order[i]; order[i] = order[j]; order[j] = tmp;
                }
            }
        }

        int *partition = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int part_size = (n + k_parts - 1) / k_parts;
        for (i = 0; i < n; i++) {
            partition[order[i]] = (i / part_size) + 1;
            if (partition[order[i]] > k_parts) partition[order[i]] = k_parts;
        }

        /* Count cut edges and partition sizes */
        int *p_size = palloc_extended((k_parts + 1) * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int *p_cuts = palloc_extended((k_parts + 1) * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        for (i = 0; i < n; i++)
            p_size[partition[i]]++;

        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = i + 1; j < n; j++) {
                if (adj[i * n + j] && partition[i] != partition[j]) {
                    p_cuts[partition[i]]++;
                    p_cuts[partition[j]]++;
                }
            }
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        spstate = palloc(sizeof(SPState));
        spstate->entries = palloc_extended(n * sizeof(SPEntry), MCXT_ALLOC_HUGE);
        spstate->count = n;
        spstate->call_idx = 0;

        for (i = 0; i < n; i++) {
            spstate->entries[i].node_id = node_ids[i];
            spstate->entries[i].partition_id = partition[i];
            spstate->entries[i].cut_edges = p_cuts[partition[i]];
            spstate->entries[i].partition_size = p_size[partition[i]];
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = spstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    spstate = (SPState *) funcctx->user_fctx;

    if (spstate->call_idx < spstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = spstate->call_idx++;

        values[0] = Int64GetDatum(spstate->entries[idx].node_id);
        values[1] = Int32GetDatum(spstate->entries[idx].partition_id);
        values[2] = Int32GetDatum(spstate->entries[idx].cut_edges);
        values[3] = Int32GetDatum(spstate->entries[idx].partition_size);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
