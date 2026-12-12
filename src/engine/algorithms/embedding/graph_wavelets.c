/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Wavelet Analysis
 * ======================
 * Spectral graph wavelets for multi-scale analysis.
 *
 * Provides:
 * - Wavelet coefficients: per-node wavelet at given scale
 * - Multi-scale features: wavelet energy across scales
 *
 * Use Cases:
 * - Multi-scale community detection
 * - Anomaly detection at different resolutions
 * - Signal processing on graphs
 *
 * References:
 * - Hammond, Vandergheynst, Gribonval (2011): "Wavelets on graphs via spectral graph theory"
 * - Tremblay & Borgnat (2014): "Graph wavelets for multiscale community mining"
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

PG_FUNCTION_INFO_V1(pdb_wavelet_coefficients);
PG_FUNCTION_INFO_V1(pdb_wavelet_energy);

/*
 * pdb_wavelet_coefficients
 *
 * Compute graph wavelet coefficients at a given scale s with the wavelet
 * kernel g(L) = L * exp(-s * L), where L is the Laplacian, approximated
 * by a Chebyshev polynomial expansion in L.
 *
 * Returns (node_id, wavelet_value, scale).
 */
Datum
pdb_wavelet_coefficients(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        float8 wavelet_value;
        float8 scale;
    } WCEntry;

    typedef struct {
        WCEntry *entries;
        int count;
        int call_idx;
    } WCState;

    WCState *wcstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        float8 scale = PG_GETARG_FLOAT8(0);
        int gid = get_current_graph_id();
        StringInfoData q;

        if (scale < 0.01) scale = 0.01;
        if (scale > 100.0) scale = 100.0;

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
            gv = algo_view_under_row_security("wavelet_coefficients", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_wavelet_coefficients");
                deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = 2 * sizeof(int64);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("wcoef_id_to_index", n, &hash_ctl,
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
            elog(ERROR, "wavelet_coeff: failed to load nodes");
        pfree(q.data);

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_wavelet_coefficients");
        deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "wavelet_coeff: failed to load edges");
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

        /* Compute the wavelet g(L) * delta, with g(x) = x * exp(-s*x).
         * Use Chebyshev approximation with K terms.
         * L = D - A (unnormalized Laplacian)
         * Computes T_0(x) = I, T_1(x) = L_scaled, T_k = 2*L_scaled*T_{k-1} - T_{k-2}
         * where L_scaled = (2/lambda_max)*L - I for Chebyshev range [-1,1]
         */
        int K = 10; /* Chebyshev order */

        /* Estimate lambda_max via power iteration on L */
        double *v = palloc_extended(n * sizeof(double), MCXT_ALLOC_HUGE);
        double *Lv = palloc_extended(n * sizeof(double), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) v[i] = 1.0 / sqrt(n);

        double lambda_max = 1.0;
        for (int iter = 0; iter < 30; iter++) {
            CHECK_FOR_INTERRUPTS();
            /* Lv = D*v - A*v */
            for (i = 0; i < n; i++) {
                CHECK_FOR_INTERRUPTS();
                Lv[i] = deg[i] * v[i];
                for (j = 0; j < n; j++) {
                    if (adj[i * n + j])
                        Lv[i] -= v[j];
                }
            }
            /* Rayleigh quotient */
            double num = 0, den = 0;
            for (i = 0; i < n; i++) {
                num += v[i] * Lv[i];
                den += v[i] * v[i];
            }
            lambda_max = (den > 0) ? num / den : 1.0;
            /* Normalize */
            double norm = 0;
            for (i = 0; i < n; i++) norm += Lv[i] * Lv[i];
            norm = sqrt(norm);
            if (norm > 0)
                for (i = 0; i < n; i++) v[i] = Lv[i] / norm;
        }
        if (lambda_max < 1.0) lambda_max = 1.0;

        /* Chebyshev coefficients for g(x) = x * exp(-scale * x) (wavelet kernel) */
        double *cheb_coeff = palloc(K * sizeof(double));
        int M = 100; /* quadrature points */
        for (int k = 0; k < K; k++) {
            double sum = 0;
            CHECK_FOR_INTERRUPTS();
            for (int m = 0; m < M; m++) {
                double theta = M_PI * (m + 0.5) / M;
                double x = (cos(theta) + 1.0) * lambda_max / 2.0; /* map [-1,1] to [0, lambda_max] */
                double gx = x * exp(-scale * x); /* wavelet kernel */
                sum += gx * cos(k * theta);
            }
            cheb_coeff[k] = (2.0 / M) * sum;
            if (k == 0) cheb_coeff[k] /= 2.0;
        }

        /* Apply Chebyshev filter to each node (delta signal) */
        double *result_vals = palloc_extended(n * sizeof(double), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();

            /* delta_i signal */
            double *T_prev = palloc_extended(n * sizeof(double), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO); /* T_0 = I * delta */
            double *T_curr = palloc_extended(n * sizeof(double), MCXT_ALLOC_HUGE);
            double *T_next = palloc_extended(n * sizeof(double), MCXT_ALLOC_HUGE);

            T_prev[i] = 1.0; /* delta at node i */

            /* T_1 = L_scaled * delta = (2/lambda_max)*L*delta - delta */
            for (j = 0; j < n; j++) {
                double Ldelta_j = 0;
                if (j == i) Ldelta_j = deg[j]; /* L * delta_i at j */
                if (adj[j * n + i]) Ldelta_j -= 1.0;
                T_curr[j] = (2.0 / lambda_max) * Ldelta_j - T_prev[j];
            }

            /* Accumulate */
            double *accum = palloc_extended(n * sizeof(double), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
            for (j = 0; j < n; j++) {
                accum[j] = cheb_coeff[0] * T_prev[j];
                if (K > 1) accum[j] += cheb_coeff[1] * T_curr[j];
            }

            for (int k = 2; k < K; k++) {
                /* T_next = 2 * L_scaled * T_curr - T_prev */
                for (j = 0; j < n; j++) {
                    double LT = deg[j] * T_curr[j];
                    CHECK_FOR_INTERRUPTS();
                    for (int l = 0; l < n; l++) {
                        if (adj[j * n + l])
                            LT -= T_curr[l];
                    }
                    T_next[j] = 2.0 * ((2.0 / lambda_max) * LT - T_curr[j]) - T_prev[j];
                }
                for (j = 0; j < n; j++) {
                    accum[j] += cheb_coeff[k] * T_next[j];
                    T_prev[j] = T_curr[j];
                    T_curr[j] = T_next[j];
                }
            }

            result_vals[i] = accum[i]; /* diagonal element = wavelet at node i */

            pfree(T_prev);
            pfree(T_curr);
            pfree(T_next);
            pfree(accum);
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        wcstate = palloc(sizeof(WCState));
        wcstate->entries = palloc_extended(n * sizeof(WCEntry), MCXT_ALLOC_HUGE);
        wcstate->count = n;
        wcstate->call_idx = 0;

        for (i = 0; i < n; i++) {
            wcstate->entries[i].node_id = node_ids[i];
            wcstate->entries[i].wavelet_value = result_vals[i];
            wcstate->entries[i].scale = scale;
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = wcstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    wcstate = (WCState *) funcctx->user_fctx;

    if (wcstate->call_idx < wcstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = wcstate->call_idx++;

        values[0] = Int64GetDatum(wcstate->entries[idx].node_id);
        values[1] = Float8GetDatum(wcstate->entries[idx].wavelet_value);
        values[2] = Float8GetDatum(wcstate->entries[idx].scale);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_wavelet_energy
 *
 * Compute wavelet energy per node across multiple scales.
 * Energy = sum of squared wavelet coefficients at each scale.
 * Reports the dominant scale (scale with most energy).
 *
 * Returns (node_id, total_energy, dominant_scale, num_scales).
 */
Datum
pdb_wavelet_energy(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        float8 total_energy;
        float8 dominant_scale;
        int32  num_scales;
    } WEEntry;

    typedef struct {
        WEEntry *entries;
        int count;
        int call_idx;
    } WEState;

    WEState *westate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        int num_scales = PG_GETARG_INT32(0);
        int gid = get_current_graph_id();
        StringInfoData q;

        if (num_scales < 2) num_scales = 3;
        if (num_scales > 10) num_scales = 10;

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
            gv = algo_view_under_row_security("wavelet_energy", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_wavelet_energy");
                deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = 2 * sizeof(int64);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("wenergy_id_to_index", n, &hash_ctl,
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
            elog(ERROR, "wavelet_energy: failed to load nodes");
        pfree(q.data);

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_wavelet_energy");
        deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "wavelet_energy: failed to load edges");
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

        /* Compute energy at multiple scales using heat diffusion */
        /* num_scales scales, spaced logarithmically from 0.1 to 10 */
        double *scales = palloc_extended(num_scales * sizeof(double), MCXT_ALLOC_HUGE);
        for (i = 0; i < num_scales; i++) {
            scales[i] = 0.1 * pow(10.0, (double)i / (num_scales - 1) * 2.0); /* 0.1 to 10.0 */
        }

        double *energy_per_scale = palloc(n * num_scales * sizeof(double));

        for (int s = 0; s < num_scales; s++) {
            double sc = scales[s];
            /* Simple heat diffusion approximation: (I - s*L/steps)^steps */
            int steps = 5;
            double dt = sc / steps;

            for (i = 0; i < n; i++) {
                CHECK_FOR_INTERRUPTS();

                double *heat = palloc_extended(n * sizeof(double), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
                heat[i] = 1.0; /* delta at node i */

                for (int step = 0; step < steps; step++) {
                    double *new_heat = palloc_extended(n * sizeof(double), MCXT_ALLOC_HUGE);
                    for (j = 0; j < n; j++) {
                        double Lh = deg[j] * heat[j];
                        CHECK_FOR_INTERRUPTS();
                        for (int l = 0; l < n; l++) {
                            if (adj[j * n + l])
                                Lh -= heat[l];
                        }
                        new_heat[j] = heat[j] - dt * Lh;
                    }
                    pfree(heat);
                    heat = new_heat;
                }

                energy_per_scale[i * num_scales + s] = heat[i] * heat[i]; /* squared coefficient */
                pfree(heat);
            }
        }

        /* Compute total energy and dominant scale per node */
        WEEntry *results = palloc_extended(n * sizeof(WEEntry), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            results[i].node_id = node_ids[i];
            results[i].num_scales = num_scales;

            double total = 0;
            double best_energy = -1;
            int best_scale = 0;
            for (j = 0; j < num_scales; j++) {
                double e = energy_per_scale[i * num_scales + j];
                total += e;
                if (e > best_energy) {
                    best_energy = e;
                    best_scale = j;
                }
            }
            results[i].total_energy = total;
            results[i].dominant_scale = scales[best_scale];
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        westate = palloc(sizeof(WEState));
        westate->entries = palloc_extended(n * sizeof(WEEntry), MCXT_ALLOC_HUGE);
        westate->count = n;
        westate->call_idx = 0;
        memcpy(westate->entries, results, n * sizeof(WEEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = westate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    westate = (WEState *) funcctx->user_fctx;

    if (westate->call_idx < westate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = westate->call_idx++;

        values[0] = Int64GetDatum(westate->entries[idx].node_id);
        values[1] = Float8GetDatum(westate->entries[idx].total_energy);
        values[2] = Float8GetDatum(westate->entries[idx].dominant_scale);
        values[3] = Int32GetDatum(westate->entries[idx].num_scales);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
