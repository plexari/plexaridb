/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Diffusion Kernels
 * =======================
 * Compute diffusion-based similarity between graph nodes.
 *
 * Provides:
 * - Diffusion distance: distance based on heat kernel
 * - Commute time: expected round-trip time between nodes (via random walk)
 *
 * Use Cases:
 * - Node similarity beyond shortest paths
 * - Graph-based semi-supervised learning
 * - Manifold learning on graph structures
 *
 * References:
 * - Kondor & Lafferty (2002): "Diffusion kernels on graphs and other discrete structures"
 * - Fouss et al. (2007): "Random-walk computation of similarities between nodes"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/hsearch.h"
#include "lib/stringinfo.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <string.h>
#include <math.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_diffusion_distance);
PG_FUNCTION_INFO_V1(pdb_commute_time);

/* Hash entry mapping a node id to its dense index */
typedef struct
{
    int64 id;
    int32 idx;
} DkIdEntry;

/*
 * pdb_diffusion_distance
 *
 * Compute a diffusion distance from a source node to all other nodes.
 * Heat starts at the source and spreads over the graph Laplacian for one
 * unit of time, in 20 explicit steps; a node's distance is how much less
 * heat it holds than the source.  Many short paths to a node carry more
 * heat to it, so the distance reflects multi-path connectivity.
 *
 * Returns (node_id, diffusion_dist, hop_distance, ratio).
 */
Datum
pdb_diffusion_distance(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        float8 diff_dist;
        int32  hop_dist;
        float8 ratio;
    } DDEntry;

    typedef struct {
        DDEntry *entries;
        int count;
        int call_idx;
    } DDState;

    DDState *ddstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        int64 source = PG_GETARG_INT64(0);

        funcctx = SRF_FIRSTCALL_INIT();

        int n = 0;
        int64 *node_ids = NULL;
        int src_idx = -1;
        bool *adj = NULL;
        int *deg = NULL;
        bool used_csr = false;

        /* Read the graph through GraphView when the graph store can
         * serve it; otherwise the SQL below reads pdb_nodes and
         * pdb_edges. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("diffusion_distance", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_diffusion_distance");
                deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = sizeof(DkIdEntry);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("dk_id_to_index", n, &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < n; i++)
                {
                    DkIdEntry *ent = (DkIdEntry *) hash_search(id_to_index, &node_ids[i],
                                                               HASH_ENTER, &found);
                    if (!found) ent->idx = i;
                    if (node_ids[i] == source) src_idx = i;
                }

                if (src_idx < 0) {
                    hash_destroy(id_to_index);
                    elog(ERROR, "diff_dist: source node " INT64_FORMAT " not found", source);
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
                        DkIdEntry *ent = (DkIdEntry *) hash_search(id_to_index, &nb[kk],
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

        {
            int gid = get_current_graph_id();
            StringInfoData q; initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
            appendStringInfoString(&q,
                "ORDER BY n.node_id");
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "diff_dist: failed to load nodes");
            pfree(q.data);
        }

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        /* Find source index */
        for (i = 0; i < n; i++) {
            if (node_ids[i] == source) { src_idx = i; break; }
        }
        if (src_idx < 0)
            elog(ERROR, "diff_dist: source node " INT64_FORMAT " not found", source);

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_diffusion_distance");
        deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        {
            int gid = get_current_graph_id();
            StringInfoData q; initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "diff_dist: failed to load edges");
            pfree(q.data);
        }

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

        /* BFS for hop distances */
        int *hop_dist = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) hop_dist[i] = -1;
        hop_dist[src_idx] = 0;
        int qh = 0, qt = 0;
        queue[qt++] = src_idx;
        while (qh < qt) {
            int v = queue[qh++];
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) {
                if (adj[v * n + j] && hop_dist[j] < 0) {
                    hop_dist[j] = hop_dist[v] + 1;
                    queue[qt++] = j;
                }
            }
        }

        /* Heat diffusion from source: h(t) = exp(-t*L) * delta_source */
        double *heat = palloc_extended(n * sizeof(double), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        heat[src_idx] = 1.0;
        double t = 1.0;
        int steps = 20;
        double dt = t / steps;

        for (int step = 0; step < steps; step++) {
            CHECK_FOR_INTERRUPTS();
            double *new_heat = palloc_extended(n * sizeof(double), MCXT_ALLOC_HUGE);
            for (i = 0; i < n; i++) {
                double Lh = deg[i] * heat[i];
                CHECK_FOR_INTERRUPTS();
                for (j = 0; j < n; j++) {
                    if (adj[i * n + j])
                        Lh -= heat[j];
                }
                new_heat[i] = heat[i] - dt * Lh;
            }
            pfree(heat);
            heat = new_heat;
        }

        /* The distance reported is 1 - heat[i] / heat[source]: how much
         * less heat a node holds than the source after the diffusion, not
         * the textbook diffusion distance (the root of summed squared heat
         * differences between two nodes' diffusions). */
        double max_heat = heat[src_idx];
        if (max_heat < 1e-15) max_heat = 1e-15;

        DDEntry *results = palloc_extended(n * sizeof(DDEntry), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            results[i].node_id = node_ids[i];
            results[i].diff_dist = 1.0 - heat[i] / max_heat;
            results[i].hop_dist = hop_dist[i];
            if (hop_dist[i] > 0)
                results[i].ratio = results[i].diff_dist / hop_dist[i];
            else
                results[i].ratio = 0;
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        ddstate = palloc(sizeof(DDState));
        ddstate->entries = palloc_extended(n * sizeof(DDEntry), MCXT_ALLOC_HUGE);
        ddstate->count = n;
        ddstate->call_idx = 0;
        memcpy(ddstate->entries, results, n * sizeof(DDEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = ddstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    ddstate = (DDState *) funcctx->user_fctx;

    if (ddstate->call_idx < ddstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = ddstate->call_idx++;

        values[0] = Int64GetDatum(ddstate->entries[idx].node_id);
        values[1] = Float8GetDatum(ddstate->entries[idx].diff_dist);
        values[2] = Int32GetDatum(ddstate->entries[idx].hop_dist);
        values[3] = Float8GetDatum(ddstate->entries[idx].ratio);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_commute_time
 *
 * Compute expected commute time (round-trip random walk time) between
 * a source node and all other nodes.
 * C(s,t) = vol * R(s,t), with R the effective resistance, computed exactly
 * on the source's component; nodes outside it are NULL.
 *
 * Returns (node_id, commute_time, hitting_time_estimate, resistance).
 */
Datum
pdb_commute_time(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        float8 commute_time;
        float8 hitting_time;
        float8 resistance;
        bool   reached;
    } CTEntry;

    typedef struct {
        CTEntry *entries;
        int count;
        int call_idx;
    } CTState;

    CTState *ctstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        int64 source = PG_GETARG_INT64(0);

        funcctx = SRF_FIRSTCALL_INIT();

        int n = 0;
        int64 *node_ids = NULL;
        int src_idx = -1;
        bool *adj = NULL;
        int *deg = NULL;
        bool used_csr = false;

        /* Read the graph through GraphView when the graph store can
         * serve it; otherwise the SQL below reads pdb_nodes and
         * pdb_edges. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("commute_time", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_commute_time");
                deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = sizeof(DkIdEntry);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("ct_id_to_index", n, &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < n; i++)
                {
                    DkIdEntry *ent = (DkIdEntry *) hash_search(id_to_index, &node_ids[i],
                                                               HASH_ENTER, &found);
                    if (!found) ent->idx = i;
                    if (node_ids[i] == source) src_idx = i;
                }

                if (src_idx < 0) {
                    hash_destroy(id_to_index);
                    elog(ERROR, "commute_time: source node " INT64_FORMAT " not found", source);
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
                        DkIdEntry *ent = (DkIdEntry *) hash_search(id_to_index, &nb[kk],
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

        {
            int gid = get_current_graph_id();
            StringInfoData q; initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
            appendStringInfoString(&q,
                "ORDER BY n.node_id");
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "commute_time: failed to load nodes");
            pfree(q.data);
        }

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        for (i = 0; i < n; i++) {
            if (node_ids[i] == source) { src_idx = i; break; }
        }
        if (src_idx < 0)
            elog(ERROR, "commute_time: source node " INT64_FORMAT " not found", source);

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_commute_time");
        deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        {
            int gid = get_current_graph_id();
            StringInfoData q; initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "commute_time: failed to load edges");
            pfree(q.data);
        }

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

        /*
         * Exact, on the source's component: ground the Laplacian at the
         * source (drop its row and column), factor the grounded matrix Lg
         * (positive definite on a connected component) as R R^T, then
         *   resistance R(s,t)  = (Lg^-1)[t,t]
         *   hitting time h(t->s) solves Lg h = deg
         *   commute time       = vol * R(s,t), vol = 2|E| of the component.
         * A node outside the component is never reached: NULL.
         */
        int    *comp_idx = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);  /* node -> row of Lg, or -1 */
        int    *members = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int    *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        bool   *seen = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int     m = 0, qh = 0, qt = 0;
        double  vol = 0;

        queue[qt++] = src_idx;
        seen[src_idx] = true;
        while (qh < qt) {
            int v = queue[qh++];

            CHECK_FOR_INTERRUPTS();
            vol += deg[v];
            for (j = 0; j < n; j++)
                if (adj[v * n + j] && !seen[j]) { seen[j] = true; queue[qt++] = j; }
        }
        for (i = 0; i < n; i++) {
            comp_idx[i] = -1;
            if (seen[i] && i != src_idx) { comp_idx[i] = m; members[m++] = i; }
        }

        double *R = pdb_dense_alloc(CurrentMemoryContext, m, sizeof(double), true, "pdb_commute_time");   /* Lg, then its factor */
        double *hit = palloc_extended(m * sizeof(double), MCXT_ALLOC_HUGE);
        double *res = palloc_extended(m * sizeof(double), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        double *col = palloc_extended(m * sizeof(double), MCXT_ALLOC_HUGE);
        int a, b, k;

        for (a = 0; a < m; a++) {
            int v = members[a];

            CHECK_FOR_INTERRUPTS();
            R[a * m + a] = deg[v];
            for (b = 0; b < m; b++)
                if (adj[v * n + members[b]])
                    R[a * m + b] = -1.0;
        }
        /* Cholesky: the lower triangle of R becomes the factor */
        for (k = 0; k < m; k++) {
            double d = R[k * m + k];

            CHECK_FOR_INTERRUPTS();
            for (b = 0; b < k; b++) d -= R[k * m + b] * R[k * m + b];
            if (d <= 0)
                elog(ERROR, "commute_time: the grounded Laplacian is not positive definite");
            R[k * m + k] = sqrt(d);
            for (a = k + 1; a < m; a++) {
                CHECK_FOR_INTERRUPTS();
                double x = R[a * m + k];

                for (b = 0; b < k; b++) x -= R[a * m + b] * R[k * m + b];
                R[a * m + k] = x / R[k * m + k];
            }
        }
        /* h: forward then back substitution on deg */
        for (a = 0; a < m; a++) {
            CHECK_FOR_INTERRUPTS();
            double x = deg[members[a]];

            for (b = 0; b < a; b++) x -= R[a * m + b] * hit[b];
            hit[a] = x / R[a * m + a];
        }
        for (a = m - 1; a >= 0; a--) {
            CHECK_FOR_INTERRUPTS();
            double x = hit[a];

            for (b = a + 1; b < m; b++) x -= R[b * m + a] * hit[b];
            hit[a] = x / R[a * m + a];
        }
        /*
         * Lg^-1 = R^-T R^-1, so (Lg^-1)[k,k] is the squared norm of column
         * k of R^-1: solve R y = e_k (y is zero above row k).
         */
        for (k = 0; k < m; k++) {
            double s2 = 0;

            CHECK_FOR_INTERRUPTS();
            for (a = k; a < m; a++) {
                CHECK_FOR_INTERRUPTS();
                double x = (a == k) ? 1.0 : 0.0;

                for (b = k; b < a; b++) x -= R[a * m + b] * col[b];
                col[a] = x / R[a * m + a];
                s2 += col[a] * col[a];
            }
            res[k] = s2;
        }

        CTEntry *results = palloc_extended(n * sizeof(CTEntry), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            results[i].node_id = node_ids[i];
            results[i].reached = seen[i];
            if (i == src_idx || !seen[i]) {
                results[i].hitting_time = 0;
                results[i].resistance = 0;
                results[i].commute_time = 0;
            } else {
                a = comp_idx[i];
                results[i].hitting_time = hit[a];
                results[i].resistance = res[a];
                results[i].commute_time = vol * res[a];
            }
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        ctstate = palloc(sizeof(CTState));
        ctstate->entries = palloc_extended(n * sizeof(CTEntry), MCXT_ALLOC_HUGE);
        ctstate->count = n;
        ctstate->call_idx = 0;
        memcpy(ctstate->entries, results, n * sizeof(CTEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = ctstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    ctstate = (CTState *) funcctx->user_fctx;

    if (ctstate->call_idx < ctstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = ctstate->call_idx++;

        values[0] = Int64GetDatum(ctstate->entries[idx].node_id);
        values[1] = Float8GetDatum(ctstate->entries[idx].commute_time);
        values[2] = Float8GetDatum(ctstate->entries[idx].hitting_time);
        values[3] = Float8GetDatum(ctstate->entries[idx].resistance);
        /* A node the source never reaches has no finite commute time */
        if (!ctstate->entries[idx].reached)
            nulls[1] = nulls[2] = nulls[3] = true;

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
