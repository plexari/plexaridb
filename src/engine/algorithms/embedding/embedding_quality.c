/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Network Embedding Quality Assessment
 * =====================================
 * Evaluate the quality of graph embeddings and layout algorithms.
 *
 * Provides:
 * - Embedding distortion: measure how well distances are preserved
 * - Neighborhood preservation: check if neighbors stay close in embedding
 *
 * Use Cases:
 * - Evaluating graph visualization layouts
 * - Comparing dimensionality reduction methods
 * - Tuning embedding parameters
 *
 * References:
 * - Kruskal (1964): "Multidimensional scaling by optimizing goodness of fit"
 * - Venna & Kaski (2006): "Neighborhood preservation in nonlinear projection methods"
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

PG_FUNCTION_INFO_V1(pdb_embedding_distortion);
PG_FUNCTION_INFO_V1(pdb_neighborhood_preservation);

/*
 * Turn v, holding a start vector, into an approximate eigenvector of the
 * graph Laplacian L = D - A for its smallest nonzero eigenvalue, or for
 * the next one when `after` holds the first (unit length) and v is kept
 * orthogonal to it.  Power iteration finds the largest eigenvalues, so it
 * runs 50 rounds on M = shift * I - L: shift = 2 * max degree is at least
 * L's largest eigenvalue, so M orders L's eigenvectors in reverse.  The
 * constant vector, L's eigenvector for 0, is projected out every round.
 */
static void
laplacian_low_eigenvector(int n, const bool *adj, const int *deg,
                          double *v, const double *after)
{
    double  shift = 0;
    double *Mv = palloc_extended(n * sizeof(double), MCXT_ALLOC_HUGE);
    int     i, j, iter;

    for (i = 0; i < n; i++)
        shift = Max(shift, 2.0 * deg[i]);

    for (iter = 0; iter < 50; iter++) {
        double mean = 0, proj = 0, norm = 0;

        CHECK_FOR_INTERRUPTS();
        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            Mv[i] = (shift - deg[i]) * v[i];
            for (j = 0; j < n; j++)
                if (adj[(Size) i * n + j]) Mv[i] += v[j];
        }
        for (i = 0; i < n; i++) mean += Mv[i];
        mean /= n;
        for (i = 0; i < n; i++) Mv[i] -= mean;
        if (after) {
            for (i = 0; i < n; i++) proj += Mv[i] * after[i];
            for (i = 0; i < n; i++) Mv[i] -= proj * after[i];
        }
        for (i = 0; i < n; i++) norm += Mv[i] * Mv[i];
        norm = sqrt(norm);
        if (norm > 0)
            for (i = 0; i < n; i++) v[i] = Mv[i] / norm;
    }
    pfree(Mv);
}

/*
 * pdb_embedding_distortion
 *
 * Compute per-node distortion between graph distance and a simple
 * embedding distance (using spectral coordinates). Measures how well
 * the graph structure is preserved in a low-dimensional space.
 *
 * Returns (node_id, avg_distortion, max_distortion, stress_contribution).
 */
Datum
pdb_embedding_distortion(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        float8 avg_distortion;
        float8 max_distortion;
        float8 stress;
    } EDEntry;

    typedef struct {
        EDEntry *entries;
        int count;
        int call_idx;
    } EDState;

    EDState *edstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        int gid = get_current_graph_id();
        StringInfoData q;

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
            gv = algo_view_under_row_security("embedding_distortion", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_embedding_distortion");
                deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = 2 * sizeof(int64);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("eqd_id_to_index", n, &hash_ctl,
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
            elog(ERROR, "embed_dist: failed to load nodes");
        pfree(q.data);

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_embedding_distortion");
        deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "embed_dist: failed to load edges");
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

        /* BFS for graph distances */
        int *graph_dist = pdb_dense_alloc(CurrentMemoryContext, n, sizeof(int), false, "pdb_embedding_distortion");
        int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) graph_dist[i * n + j] = -1;
            graph_dist[i * n + i] = 0;
            int qh = 0, qt = 0;
            queue[qt++] = i;
            while (qh < qt) {
                int v = queue[qh++];
                CHECK_FOR_INTERRUPTS();
                for (j = 0; j < n; j++) {
                    if (adj[v * n + j] && graph_dist[i * n + j] < 0) {
                        graph_dist[i * n + j] = graph_dist[i * n + v] + 1;
                        queue[qt++] = j;
                    }
                }
            }
        }

        /* Two coordinates per node: the Laplacian's eigenvectors for its
         * two smallest nonzero eigenvalues (laplacian_low_eigenvector). */
        double *coord_x = palloc_extended(n * sizeof(double), MCXT_ALLOC_HUGE);
        double *coord_y = palloc_extended(n * sizeof(double), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) coord_x[i] = (double)i / n - 0.5;
        laplacian_low_eigenvector(n, adj, deg, coord_x, NULL);
        for (i = 0; i < n; i++) coord_y[i] = sin(2.0 * M_PI * i / n);
        laplacian_low_eigenvector(n, adj, deg, coord_y, coord_x);

        /* Compute distortion per node */
        EDEntry *results = palloc_extended(n * sizeof(EDEntry), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            results[i].node_id = node_ids[i];
            double total_dist = 0, max_dist = 0, stress = 0;
            int count = 0;

            for (j = 0; j < n; j++) {
                if (j == i || graph_dist[i * n + j] <= 0) continue;

                double gd = graph_dist[i * n + j];
                double dx = coord_x[i] - coord_x[j];
                double dy = coord_y[i] - coord_y[j];
                double ed = sqrt(dx * dx + dy * dy);

                /* Normalize embedding distance to graph distance scale */
                double distortion = fabs(gd - ed * gd) / gd;
                total_dist += distortion;
                if (distortion > max_dist) max_dist = distortion;
                stress += (gd - ed * gd) * (gd - ed * gd);
                count++;
            }

            results[i].avg_distortion = (count > 0) ? total_dist / count : 0;
            results[i].max_distortion = max_dist;
            results[i].stress = (count > 0) ? stress / count : 0;
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        edstate = palloc(sizeof(EDState));
        edstate->entries = palloc_extended(n * sizeof(EDEntry), MCXT_ALLOC_HUGE);
        edstate->count = n;
        edstate->call_idx = 0;
        memcpy(edstate->entries, results, n * sizeof(EDEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = edstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    edstate = (EDState *) funcctx->user_fctx;

    if (edstate->call_idx < edstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = edstate->call_idx++;

        values[0] = Int64GetDatum(edstate->entries[idx].node_id);
        values[1] = Float8GetDatum(edstate->entries[idx].avg_distortion);
        values[2] = Float8GetDatum(edstate->entries[idx].max_distortion);
        values[3] = Float8GetDatum(edstate->entries[idx].stress);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_neighborhood_preservation
 *
 * For each node, measure how well its k-nearest graph neighbors
 * are preserved in the spectral embedding space.
 * precision = fraction of graph k-NN that appear in embedding k-NN.
 *
 * Returns (node_id, precision_at_k, recall_at_k, degree).
 */
Datum
pdb_neighborhood_preservation(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        float8 precision;
        float8 recall;
        int32  degree;
    } NPEntry;

    typedef struct {
        NPEntry *entries;
        int count;
        int call_idx;
    } NPState;

    NPState *npstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        int gid = get_current_graph_id();
        StringInfoData q;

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
            gv = algo_view_under_row_security("neighborhood_preservation", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_neighborhood_preservation");
                deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = 2 * sizeof(int64);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("nbrpres_id_to_index", n, &hash_ctl,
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
            elog(ERROR, "nbr_preserve: failed to load nodes");
        pfree(q.data);

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_neighborhood_preservation");
        deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "nbr_preserve: failed to load edges");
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

        /* The first coordinate of the distortion function's embedding */
        double *coord_x = palloc_extended(n * sizeof(double), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) coord_x[i] = (double)i / n - 0.5;
        laplacian_low_eigenvector(n, adj, deg, coord_x, NULL);

        /* For each node, check if graph neighbors are embedding-close */
        NPEntry *results = palloc_extended(n * sizeof(NPEntry), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            results[i].node_id = node_ids[i];
            results[i].degree = deg[i];

            if (deg[i] == 0) {
                results[i].precision = 0.0;
                results[i].recall = 0.0;
                continue;
            }

            int k = deg[i]; /* Use degree as k */

            /* Sort other nodes by embedding distance from i */
            int *sorted_by_embed = palloc_extended((n - 1) * sizeof(int), MCXT_ALLOC_HUGE);
            double *embed_dist = palloc_extended((n - 1) * sizeof(double), MCXT_ALLOC_HUGE);
            int cnt = 0;
            for (j = 0; j < n; j++) {
                if (j == i) continue;
                sorted_by_embed[cnt] = j;
                embed_dist[cnt] = fabs(coord_x[i] - coord_x[j]);
                cnt++;
            }
            /* Sort */
            for (int a = 0; a < cnt - 1; a++) {
                CHECK_FOR_INTERRUPTS();
                for (int b = a + 1; b < cnt; b++) {
                    if (embed_dist[b] < embed_dist[a]) {
                        double tmp_d = embed_dist[a];
                        embed_dist[a] = embed_dist[b];
                        embed_dist[b] = tmp_d;
                        int tmp_i = sorted_by_embed[a];
                        sorted_by_embed[a] = sorted_by_embed[b];
                        sorted_by_embed[b] = tmp_i;
                    }
                }
            }

            /* Check overlap between graph k-NN and embedding k-NN */
            int kk = (k < cnt) ? k : cnt;
            int matches = 0;
            for (int a = 0; a < kk; a++) {
                if (adj[i * n + sorted_by_embed[a]])
                    matches++;
            }

            results[i].precision = (kk > 0) ? (double)matches / kk : 0;
            results[i].recall = (deg[i] > 0) ? (double)matches / deg[i] : 0;

            pfree(sorted_by_embed);
            pfree(embed_dist);
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        npstate = palloc(sizeof(NPState));
        npstate->entries = palloc_extended(n * sizeof(NPEntry), MCXT_ALLOC_HUGE);
        npstate->count = n;
        npstate->call_idx = 0;
        memcpy(npstate->entries, results, n * sizeof(NPEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = npstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    npstate = (NPState *) funcctx->user_fctx;

    if (npstate->call_idx < npstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = npstate->call_idx++;

        values[0] = Int64GetDatum(npstate->entries[idx].node_id);
        values[1] = Float8GetDatum(npstate->entries[idx].precision);
        values[2] = Float8GetDatum(npstate->entries[idx].recall);
        values[3] = Int32GetDatum(npstate->entries[idx].degree);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
