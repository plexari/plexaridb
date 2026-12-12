/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Persistent Homology for Graphs
 * ===============================
 * Topological data analysis on graph filtrations.
 *
 * Provides:
 * - Persistence diagram: birth/death of topological features
 * - Betti numbers: count of connected components and cycles at each threshold
 *
 * Use Cases:
 * - Topological shape analysis of networks
 * - Multi-scale structure detection
 * - Graph classification via persistence features
 *
 * References:
 * - Edelsbrunner et al. (2002): "Topological Persistence and Simplification"
 * - Petri et al. (2013): "Topological Strata of Weighted Complex Networks"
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

PG_FUNCTION_INFO_V1(pdb_persistence_diagram);
PG_FUNCTION_INFO_V1(pdb_betti_numbers);

/*
 * pdb_persistence_diagram
 *
 * Compute persistence diagram using edge-weight filtration.
 * Each edge weighs 1 / (1 + the endpoints' common neighbors), and edges
 * are added in increasing weight.  Merges of connected components give
 * the H0 features; an edge that closes a cycle gives an H1 feature.
 *
 * Returns (feature_id, birth, death, persistence, dimension).
 * dimension 0 = connected components, dimension 1 = cycles.
 */
Datum
pdb_persistence_diagram(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    FuncCallContext *funcctx;

    typedef struct {
        int32  feature_id;
        float8 birth;
        float8 death;
        float8 persistence;
        int32  dimension;
    } PDEntry;

    typedef struct {
        PDEntry *entries;
        int count;
        int call_idx;
    } PDState;

    PDState *pdstate;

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
        int *ef = NULL;
        int *et = NULL;
        int unique_edges = 0;
        bool used_csr = false;

        /* Read the graph from the store through GraphView when it can
         * answer for this snapshot; otherwise the SQL path below does. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("persistence_diagram", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_persistence_diagram");
                ef = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_persistence_diagram");
                et = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_persistence_diagram");

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = 2 * sizeof(int64);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("ph_id_to_index", n, &hash_ctl,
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
                            if (i != idx && !adj[i * n + idx])
                            {
                                adj[i * n + idx] = true;
                                adj[idx * n + i] = true;
                                ef[unique_edges] = i;
                                et[unique_edges] = idx;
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

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&q,
            "ORDER BY n.node_id");
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "persist_diag: failed to load nodes");
        pfree(q.data);

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_persistence_diagram");
        ef = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_persistence_diagram");
        et = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_persistence_diagram");

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "persist_diag: failed to load edges");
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
            if (fi >= 0 && ti >= 0 && fi != ti && !adj[fi * n + ti]) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
                ef[unique_edges] = fi;
                et[unique_edges] = ti;
                unique_edges++;
            }
        }

        SPI_finish();
        } /* end !used_csr */

        /* Weigh each edge by the endpoints' common neighbors */
        double *edge_weight = palloc_extended(unique_edges * sizeof(double), MCXT_ALLOC_HUGE);
        for (i = 0; i < unique_edges; i++) {
            CHECK_FOR_INTERRUPTS();
            /* Weight = 1 / (1 + common_neighbors) -- smaller for structurally important edges */
            int cn = 0;
            for (j = 0; j < n; j++) {
                if (adj[ef[i] * n + j] && adj[et[i] * n + j])
                    cn++;
            }
            edge_weight[i] = 1.0 / (1.0 + cn);
        }

        /* Sort edges by weight (ascending = filtration order) */
        int *order = palloc_extended(unique_edges * sizeof(int), MCXT_ALLOC_HUGE);
        for (i = 0; i < unique_edges; i++) order[i] = i;
        for (i = 0; i < unique_edges - 1; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = i + 1; j < unique_edges; j++) {
                if (edge_weight[order[j]] < edge_weight[order[i]]) {
                    int tmp = order[i]; order[i] = order[j]; order[j] = tmp;
                }
            }
        }

        /* Union-Find for H0 persistence */
        int *parent = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *rank_uf = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        for (i = 0; i < n; i++) parent[i] = i;

        /* Find with path compression */
        #define UF_FIND(x) { int _r = (x); while (parent[_r] != _r) _r = parent[_r]; \
                             int _c = (x); while (parent[_c] != _r) { int _t = parent[_c]; parent[_c] = _r; _c = _t; } \
                             (x) = _r; }

        int max_features = n + unique_edges;
        PDEntry *features = palloc_extended(max_features * sizeof(PDEntry), MCXT_ALLOC_HUGE);
        int num_features = 0;

        /* H0: each node born at time 0 */
        /* Track which components die when merged */
        double *birth_time = palloc_extended(n * sizeof(double), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) birth_time[i] = 0.0;

        for (i = 0; i < unique_edges; i++) {
            int eidx = order[i];
            double w = edge_weight[eidx];
            int u = ef[eidx], v = et[eidx];

            int ru = u; UF_FIND(ru);
            int rv = v; UF_FIND(rv);

            if (ru != rv) {
                /* Merge: the younger component dies */
                double death = w;
                int dying = (birth_time[rv] >= birth_time[ru]) ? rv : ru;

                if (death > birth_time[dying]) {
                    features[num_features].feature_id = num_features + 1;
                    features[num_features].birth = birth_time[dying];
                    features[num_features].death = death;
                    features[num_features].persistence = death - birth_time[dying];
                    features[num_features].dimension = 0;
                    num_features++;
                }

                /* Union by rank */
                if (rank_uf[ru] < rank_uf[rv]) {
                    parent[ru] = rv;
                    birth_time[rv] = fmin(birth_time[ru], birth_time[rv]);
                } else if (rank_uf[ru] > rank_uf[rv]) {
                    parent[rv] = ru;
                    birth_time[ru] = fmin(birth_time[ru], birth_time[rv]);
                } else {
                    parent[rv] = ru;
                    birth_time[ru] = fmin(birth_time[ru], birth_time[rv]);
                    rank_uf[ru]++;
                }
            } else {
                /* Cycle detected (H1 feature) */
                features[num_features].feature_id = num_features + 1;
                features[num_features].birth = w;
                features[num_features].death = w; /* born and dead at once */
                features[num_features].persistence = 0;
                features[num_features].dimension = 1;
                num_features++;
            }
        }

        /* Surviving components (infinite persistence - represented by death = -1) */
        bool *seen_root = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        for (i = 0; i < n; i++) {
            int r = i; UF_FIND(r);
            if (!seen_root[r]) {
                seen_root[r] = true;
                features[num_features].feature_id = num_features + 1;
                features[num_features].birth = 0;
                features[num_features].death = -1; /* infinite */
                features[num_features].persistence = -1; /* infinite */
                features[num_features].dimension = 0;
                num_features++;
            }
        }

        #undef UF_FIND

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        pdstate = palloc(sizeof(PDState));
        pdstate->entries = palloc_extended(Max(num_features, 1) * sizeof(PDEntry), MCXT_ALLOC_HUGE);
        pdstate->count = num_features;
        pdstate->call_idx = 0;
        if (num_features > 0)
            memcpy(pdstate->entries, features, num_features * sizeof(PDEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = pdstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    pdstate = (PDState *) funcctx->user_fctx;

    if (pdstate->call_idx < pdstate->count) {
        Datum values[5];
        bool nulls[5] = {false, false, false, false, false};
        HeapTuple tuple;
        int idx = pdstate->call_idx++;

        values[0] = Int32GetDatum(pdstate->entries[idx].feature_id);
        values[1] = Float8GetDatum(pdstate->entries[idx].birth);
        values[2] = Float8GetDatum(pdstate->entries[idx].death);
        values[3] = Float8GetDatum(pdstate->entries[idx].persistence);
        values[4] = Int32GetDatum(pdstate->entries[idx].dimension);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_betti_numbers
 *
 * Compute Betti numbers at multiple filtration thresholds.
 * beta_0 = number of connected components
 * beta_1 = number of independent cycles
 *
 * Returns (threshold, beta_0, beta_1, euler_characteristic).
 */
Datum
pdb_betti_numbers(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    FuncCallContext *funcctx;

    typedef struct {
        float8 threshold;
        int32  beta_0;
        int32  beta_1;
        int32  euler_char;
    } BNEntry;

    typedef struct {
        BNEntry *entries;
        int count;
        int call_idx;
    } BNState;

    BNState *bnstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        int num_thresholds = PG_GETARG_INT32(0);
        int gid = get_current_graph_id();
        StringInfoData q;

        if (num_thresholds < 2) num_thresholds = 5;
        if (num_thresholds > 20) num_thresholds = 20;

        funcctx = SRF_FIRSTCALL_INIT();

        int n = 0;
        int64 *node_ids = NULL;
        bool *adj = NULL;
        int *ef_arr = NULL;
        int *et_arr = NULL;
        int unique_edges = 0;
        bool used_csr = false;

        /* Read the graph from the store through GraphView when it can
         * answer for this snapshot; otherwise the SQL path below does. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("betti_numbers", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_betti_numbers");
                ef_arr = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_betti_numbers");
                et_arr = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_betti_numbers");

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = 2 * sizeof(int64);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("betti_id_to_index", n, &hash_ctl,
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
                            if (i != idx && !adj[i * n + idx])
                            {
                                adj[i * n + idx] = true;
                                adj[idx * n + i] = true;
                                ef_arr[unique_edges] = i;
                                et_arr[unique_edges] = idx;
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

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&q,
            "ORDER BY n.node_id");
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "betti: failed to load nodes");
        pfree(q.data);

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_betti_numbers");
        ef_arr = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_betti_numbers");
        et_arr = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_betti_numbers");

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "betti: failed to load edges");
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
            if (fi >= 0 && ti >= 0 && fi != ti && !adj[fi * n + ti]) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
                ef_arr[unique_edges] = fi;
                et_arr[unique_edges] = ti;
                unique_edges++;
            }
        }

        SPI_finish();
        } /* end !used_csr */

        /* Compute edge weights */
        double *edge_weight = palloc_extended(unique_edges * sizeof(double), MCXT_ALLOC_HUGE);
        double max_weight = 0;
        for (i = 0; i < unique_edges; i++) {
            CHECK_FOR_INTERRUPTS();
            int cn = 0;
            for (j = 0; j < n; j++) {
                if (adj[ef_arr[i] * n + j] && adj[et_arr[i] * n + j])
                    cn++;
            }
            edge_weight[i] = 1.0 / (1.0 + cn);
            if (edge_weight[i] > max_weight) max_weight = edge_weight[i];
        }

        /* Compute Betti numbers at each threshold */
        BNEntry *results = palloc_extended(num_thresholds * sizeof(BNEntry), MCXT_ALLOC_HUGE);

        for (int t = 0; t < num_thresholds; t++) {
            CHECK_FOR_INTERRUPTS();

            double threshold = (max_weight > 0) ?
                max_weight * (t + 1.0) / num_thresholds : (double)(t + 1) / num_thresholds;

            /* Union-Find to count components */
            int *parent = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
            int *rank_uf = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
            for (i = 0; i < n; i++) parent[i] = i;

            int edges_included = 0;
            int merges = 0;

            for (i = 0; i < unique_edges; i++) {
                CHECK_FOR_INTERRUPTS();
                if (edge_weight[i] <= threshold) {
                    edges_included++;
                    int u = ef_arr[i], v = et_arr[i];

                    /* Find roots */
                    int ru = u;
                    while (parent[ru] != ru) ru = parent[ru];
                    int rv = v;
                    while (parent[rv] != rv) rv = parent[rv];

                    if (ru != rv) {
                        merges++;
                        if (rank_uf[ru] < rank_uf[rv]) parent[ru] = rv;
                        else if (rank_uf[ru] > rank_uf[rv]) parent[rv] = ru;
                        else { parent[rv] = ru; rank_uf[ru]++; }
                    }
                }
            }

            int beta_0 = n - merges;
            int beta_1 = edges_included - merges; /* Euler: V - E + F, for graphs beta_1 = E - V + components */

            results[t].threshold = threshold;
            results[t].beta_0 = beta_0;
            results[t].beta_1 = beta_1;
            results[t].euler_char = beta_0 - beta_1; /* chi = V - E for graphs */

            pfree(parent);
            pfree(rank_uf);
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        bnstate = palloc(sizeof(BNState));
        bnstate->entries = palloc_extended(num_thresholds * sizeof(BNEntry), MCXT_ALLOC_HUGE);
        bnstate->count = num_thresholds;
        bnstate->call_idx = 0;
        memcpy(bnstate->entries, results, num_thresholds * sizeof(BNEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = bnstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    bnstate = (BNState *) funcctx->user_fctx;

    if (bnstate->call_idx < bnstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = bnstate->call_idx++;

        values[0] = Float8GetDatum(bnstate->entries[idx].threshold);
        values[1] = Int32GetDatum(bnstate->entries[idx].beta_0);
        values[2] = Int32GetDatum(bnstate->entries[idx].beta_1);
        values[3] = Int32GetDatum(bnstate->entries[idx].euler_char);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
