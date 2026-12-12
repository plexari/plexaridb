/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Neighborhood Diversity Analysis
 * ================================
 * Measure diversity and heterogeneity of node neighborhoods.
 *
 * Provides:
 * - Neighborhood diversity: degree entropy and structural diversity per node
 * - Neighbor mixing: how diverse the degrees of neighbors are
 *
 * Use Cases:
 * - Identifying nodes in structurally diverse regions
 * - Heterogeneity analysis for network epidemiology
 * - Feature engineering for graph ML
 *
 * References:
 * - Piraveenan et al. (2008): "Local assortativity and growth of Internet"
 * - Eagle et al. (2010): "Network diversity and economic development"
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

PG_FUNCTION_INFO_V1(pdb_neighborhood_diversity);
PG_FUNCTION_INFO_V1(pdb_neighbor_mixing);

/* Hash entry mapping a node id to its dense index */
typedef struct
{
    int64 id;
    int32 idx;
} NbrIdEntry;

/*
 * pdb_neighborhood_diversity
 *
 * Compute per-node neighborhood diversity metrics:
 * - degree_entropy: Shannon entropy of neighbor degree distribution
 * - structural_diversity: variance of neighbor clustering coefficients
 * - degree_range: max - min degree among neighbors
 *
 * Returns (node_id, degree, degree_entropy, structural_diversity, degree_range).
 */
Datum
pdb_neighborhood_diversity(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  degree;
        float8 degree_entropy;
        float8 structural_div;
        int32  degree_range;
    } NDEntry;

    typedef struct {
        NDEntry *entries;
        int count;
        int call_idx;
    } NDState;

    NDState *ndstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        int n = 0;
        int64 *node_ids = NULL;
        bool *adj = NULL;
        int *deg = NULL;
        bool used_csr = false;

        funcctx = SRF_FIRSTCALL_INIT();

        /* Read the graph from the store when graphview_default() answers. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("neighborhood_diversity", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_neighborhood_diversity");
                deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = sizeof(NbrIdEntry);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("nbrdiv_id_to_index", n, &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < n; i++)
                {
                    NbrIdEntry *ent = (NbrIdEntry *) hash_search(id_to_index, &node_ids[i],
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
                        NbrIdEntry *ent = (NbrIdEntry *) hash_search(id_to_index, &nb[kk],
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
            elog(ERROR, "nbr_div: failed to load nodes");

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_neighborhood_diversity");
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
            elog(ERROR, "nbr_div: failed to load edges");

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

        /* Compute clustering coefficient per node */
        double *cc = palloc_extended(n * sizeof(double), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            if (deg[i] < 2) {
                cc[i] = 0.0;
            } else {
                int tri = 0;
                for (j = 0; j < n; j++) {
                    CHECK_FOR_INTERRUPTS();
                    if (!adj[i * n + j]) continue;
                    for (int k = j + 1; k < n; k++) {
                        if (adj[i * n + k] && adj[j * n + k])
                            tri++;
                    }
                }
                cc[i] = (2.0 * tri) / ((double)deg[i] * (deg[i] - 1));
            }
        }

        /* Compute diversity metrics per node */
        NDEntry *results = palloc_extended(n * sizeof(NDEntry), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            results[i].node_id = node_ids[i];
            results[i].degree = deg[i];

            if (deg[i] == 0) {
                results[i].degree_entropy = 0;
                results[i].structural_div = 0;
                results[i].degree_range = 0;
                continue;
            }

            /* Degree entropy of neighbors */
            int max_nbr_deg = 0;
            for (j = 0; j < n; j++) {
                if (adj[i * n + j] && deg[j] > max_nbr_deg)
                    max_nbr_deg = deg[j];
            }

            int *deg_count = palloc_extended((max_nbr_deg + 1) * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
            int min_nbr_deg = max_nbr_deg;
            for (j = 0; j < n; j++) {
                if (adj[i * n + j]) {
                    deg_count[deg[j]]++;
                    if (deg[j] < min_nbr_deg) min_nbr_deg = deg[j];
                }
            }

            double entropy = 0;
            for (j = 0; j <= max_nbr_deg; j++) {
                if (deg_count[j] > 0) {
                    double p = (double)deg_count[j] / deg[i];
                    entropy -= p * log(p);
                }
            }
            results[i].degree_entropy = entropy;
            results[i].degree_range = max_nbr_deg - min_nbr_deg;

            pfree(deg_count);

            /* Structural diversity: variance of neighbor clustering coefficients */
            double mean_cc = 0;
            for (j = 0; j < n; j++) {
                if (adj[i * n + j])
                    mean_cc += cc[j];
            }
            mean_cc /= deg[i];

            double var_cc = 0;
            for (j = 0; j < n; j++) {
                if (adj[i * n + j]) {
                    double diff = cc[j] - mean_cc;
                    var_cc += diff * diff;
                }
            }
            results[i].structural_div = var_cc / deg[i];
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        ndstate = palloc(sizeof(NDState));
        ndstate->entries = palloc_extended(n * sizeof(NDEntry), MCXT_ALLOC_HUGE);
        ndstate->count = n;
        ndstate->call_idx = 0;
        memcpy(ndstate->entries, results, n * sizeof(NDEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = ndstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    ndstate = (NDState *) funcctx->user_fctx;

    if (ndstate->call_idx < ndstate->count) {
        Datum values[5];
        bool nulls[5] = {false, false, false, false, false};
        HeapTuple tuple;
        int idx = ndstate->call_idx++;

        values[0] = Int64GetDatum(ndstate->entries[idx].node_id);
        values[1] = Int32GetDatum(ndstate->entries[idx].degree);
        values[2] = Float8GetDatum(ndstate->entries[idx].degree_entropy);
        values[3] = Float8GetDatum(ndstate->entries[idx].structural_div);
        values[4] = Int32GetDatum(ndstate->entries[idx].degree_range);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_neighbor_mixing
 *
 * Compute neighbor mixing patterns: how the node's degree
 * compares to its neighbors' degrees (local assortativity).
 *
 * Returns (node_id, degree, avg_neighbor_degree, local_assortativity, mixing_pattern).
 * mixing_pattern: 1=assortative (connects to similar degree), -1=disassortative.
 */
Datum
pdb_neighbor_mixing(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  degree;
        float8 avg_nbr_deg;
        float8 local_assort;
        int32  mixing;
    } NMEntry;

    typedef struct {
        NMEntry *entries;
        int count;
        int call_idx;
    } NMState;

    NMState *nmstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        int n = 0;
        int64 *node_ids = NULL;
        bool *adj = NULL;
        int *deg = NULL;
        bool used_csr = false;

        funcctx = SRF_FIRSTCALL_INIT();

        /* Read the graph from the store when graphview_default() answers. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("neighbor_mixing", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_neighbor_mixing");
                deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = sizeof(NbrIdEntry);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("nbrmix_id_to_index", n, &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < n; i++)
                {
                    NbrIdEntry *ent = (NbrIdEntry *) hash_search(id_to_index, &node_ids[i],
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
                        NbrIdEntry *ent = (NbrIdEntry *) hash_search(id_to_index, &nb[kk],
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
            elog(ERROR, "nbr_mix: failed to load nodes");

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_neighbor_mixing");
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
            elog(ERROR, "nbr_mix: failed to load edges");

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

        /* Global average degree */
        double global_avg_deg = 0;
        for (i = 0; i < n; i++) global_avg_deg += deg[i];
        global_avg_deg = (n > 0) ? global_avg_deg / n : 0;

        /* Compute per-node mixing metrics */
        NMEntry *results = palloc_extended(n * sizeof(NMEntry), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            results[i].node_id = node_ids[i];
            results[i].degree = deg[i];

            if (deg[i] == 0) {
                results[i].avg_nbr_deg = 0;
                results[i].local_assort = 0;
                results[i].mixing = 0;
                continue;
            }

            /* Average neighbor degree */
            double sum_nbr_deg = 0;
            for (j = 0; j < n; j++) {
                if (adj[i * n + j])
                    sum_nbr_deg += deg[j];
            }
            results[i].avg_nbr_deg = sum_nbr_deg / deg[i];

            /* Local assortativity: correlation between node degree and neighbor degree */
            /* Positive = assortative (high-degree connects to high-degree) */
            double local_assort = 0;
            if (global_avg_deg > 0) {
                double dev_self = (deg[i] - global_avg_deg) / global_avg_deg;
                double dev_nbr = (results[i].avg_nbr_deg - global_avg_deg) / global_avg_deg;
                local_assort = dev_self * dev_nbr;
            }
            results[i].local_assort = local_assort;

            /* Mixing pattern: 1 if avg_nbr_deg > global (assortative), -1 if < (disassortative) */
            if (results[i].avg_nbr_deg > global_avg_deg + 0.001)
                results[i].mixing = 1;
            else if (results[i].avg_nbr_deg < global_avg_deg - 0.001)
                results[i].mixing = -1;
            else
                results[i].mixing = 0;
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        nmstate = palloc(sizeof(NMState));
        nmstate->entries = palloc_extended(n * sizeof(NMEntry), MCXT_ALLOC_HUGE);
        nmstate->count = n;
        nmstate->call_idx = 0;
        memcpy(nmstate->entries, results, n * sizeof(NMEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = nmstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    nmstate = (NMState *) funcctx->user_fctx;

    if (nmstate->call_idx < nmstate->count) {
        Datum values[5];
        bool nulls[5] = {false, false, false, false, false};
        HeapTuple tuple;
        int idx = nmstate->call_idx++;

        values[0] = Int64GetDatum(nmstate->entries[idx].node_id);
        values[1] = Int32GetDatum(nmstate->entries[idx].degree);
        values[2] = Float8GetDatum(nmstate->entries[idx].avg_nbr_deg);
        values[3] = Float8GetDatum(nmstate->entries[idx].local_assort);
        values[4] = Int32GetDatum(nmstate->entries[idx].mixing);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
