/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Network Signature
 * =================
 * Compute compact representations (signatures/fingerprints) of networks.
 *
 * Provides:
 * - Network profile: key structural metrics in a single call
 * - Degree distribution moments (mean, variance, skewness, kurtosis)
 * - Network type classification heuristic
 *
 * These signatures enable quick network comparison and classification.
 *
 * Use Cases:
 * - Quick network characterization
 * - Detecting network type (random, scale-free, small-world)
 * - Change detection across time periods
 *
 * References:
 * - Albert & Barabási (2002): "Statistical mechanics of complex networks"
 * - Newman (2003): "The Structure and Function of Complex Networks"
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

PG_FUNCTION_INFO_V1(pdb_degree_moments);
PG_FUNCTION_INFO_V1(pdb_network_profile);

/* Hash entry mapping a node id to its dense index */
typedef struct
{
    int64 id;
    int32 idx;
} NetSigIdEntry;

/*
 * pdb_degree_moments
 *
 * Compute statistical moments of the degree distribution.
 *
 * Returns (mean, variance, skewness, kurtosis, max_degree, min_degree).
 */
Datum
pdb_degree_moments(PG_FUNCTION_ARGS)
{
    TupleDesc tupdesc;
    Datum values[6];
    bool nulls[6] = {false, false, false, false, false, false};
    HeapTuple tuple;
    int i;
    int n = 0;
    int64 *node_ids = NULL;
    int32 *degrees = NULL;

    /* A degree counts every relationship at both ends and a self-loop
     * twice, read alike from the store and through SQL
     * (graphview_multigraph_degrees); for a caller row security
     * restricts, the masked view of what its policies admit. */
    {
        static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
        GraphView  *gv = graphview_default();

        if (gv == NULL)
            gv = algo_view_under_row_security("degree_moments", reads, lengthof(reads));
        degrees = graphview_multigraph_degrees(gv, &node_ids, &n);
    }

    if (n == 0) {
        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        tupdesc = BlessTupleDesc(tupdesc);
        values[0] = Float8GetDatum(0.0);
        values[1] = Float8GetDatum(0.0);
        values[2] = Float8GetDatum(0.0);
        values[3] = Float8GetDatum(0.0);
        values[4] = Int32GetDatum(0);
        values[5] = Int32GetDatum(0);
        tuple = heap_form_tuple(tupdesc, values, nulls);
        PG_RETURN_DATUM(HeapTupleGetDatum(tuple));
    }

    /* Compute moments */
    float8 mean = 0;
    int32 max_deg = 0, min_deg = INT32_MAX;
    float8 variance = 0, skewness = 0, kurtosis = 0;

    for (i = 0; i < n; i++) {
        mean += degrees[i];
        if (degrees[i] > max_deg) max_deg = degrees[i];
        if (degrees[i] < min_deg) min_deg = degrees[i];
    }
    mean /= n;

    for (i = 0; i < n; i++) {
        float8 d = degrees[i] - mean;
        variance += d * d;
        skewness += d * d * d;
        kurtosis += d * d * d * d;
    }
    variance /= n;

    {
        float8 std_dev = sqrt(variance);
        if (std_dev > 1e-10) {
            skewness = (skewness / n) / (std_dev * std_dev * std_dev);
            kurtosis = (kurtosis / n) / (variance * variance) - 3.0;  /* Excess kurtosis */
        } else {
            skewness = 0;
            kurtosis = 0;
        }
    }

    if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
        elog(ERROR, "return type must be a row type");
    tupdesc = BlessTupleDesc(tupdesc);

    values[0] = Float8GetDatum(mean);
    values[1] = Float8GetDatum(variance);
    values[2] = Float8GetDatum(skewness);
    values[3] = Float8GetDatum(kurtosis);
    values[4] = Int32GetDatum(max_deg);
    values[5] = Int32GetDatum(min_deg);

    tuple = heap_form_tuple(tupdesc, values, nulls);
    PG_RETURN_DATUM(HeapTupleGetDatum(tuple));
}

/*
 * pdb_network_profile
 *
 * Compute a comprehensive network profile as (metric, value) pairs.
 * Returns the key structural metrics in one function call.
 */
Datum
pdb_network_profile(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
    FuncCallContext *funcctx;

    typedef struct {
        char   *metric;
        float8  value;
    } ProfileEntry;

    typedef struct {
        ProfileEntry *entries;
        int count;
        int call_idx;
    } ProfileState;

    ProfileState *pstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j, k;
        int n = 0;
        int64 *node_ids = NULL;
        int32 *degrees = NULL;
        bool *adj = NULL;
        int undirected = 0;
        bool used_csr = false;

        funcctx = SRF_FIRSTCALL_INIT();

        /* Read the graph from the store when graphview_default() answers. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("network_profile", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_network_profile");

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = sizeof(NetSigIdEntry);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("profile_id_to_index", n, &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < n; i++)
                {
                    NetSigIdEntry *ent = (NetSigIdEntry *) hash_search(id_to_index, &node_ids[i],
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
                        NetSigIdEntry *ent = (NetSigIdEntry *) hash_search(id_to_index, &nb[kk],
                                                           HASH_FIND, NULL);
                        if (ent)
                        {
                            int idx = ent->idx;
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
            elog(ERROR, "profile: failed to load nodes");

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        degrees = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_network_profile");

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
            elog(ERROR, "profile: failed to load edges");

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
                degrees[fi]++;
                degrees[ti]++;
                undirected++;
            }
        }

        SPI_finish();
        } /* end !used_csr */

        /* Compute metrics */
        float8 avg_deg = 0;
        int32 max_deg = 0;
        float8 density = 0;
        int64 triangles = 0;
        float8 avg_cc = 0;
        float8 global_cc = 0;
        int64 total_wedges = 0;

        for (i = 0; i < n; i++) {
            avg_deg += degrees[i];
            if (degrees[i] > max_deg) max_deg = degrees[i];
            total_wedges += (int64)degrees[i] * (degrees[i] - 1) / 2;
        }
        avg_deg /= (n > 0 ? n : 1);
        density = (n > 1) ? (2.0 * undirected) / ((float8)n * (n - 1)) : 0;

        /* Triangles and clustering */
        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            int local_tri = 0;
            for (j = 0; j < n; j++) {
                CHECK_FOR_INTERRUPTS();
                if (!adj[i * n + j]) continue;
                for (k = j + 1; k < n; k++) {
                    if (adj[i * n + k] && adj[j * n + k])
                        local_tri++;
                }
            }
            triangles += local_tri;
            if (degrees[i] >= 2)
                avg_cc += (2.0 * local_tri) / ((float8)degrees[i] * (degrees[i] - 1));
        }
        triangles /= 3;  /* Each triangle counted 3 times */
        avg_cc /= (n > 0 ? n : 1);
        global_cc = (total_wedges > 0) ? (3.0 * triangles) / total_wedges : 0;

        /* Degree entropy */
        float8 deg_entropy = 0;
        {
            int *freq = palloc_extended((max_deg + 1) * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
            for (i = 0; i < n; i++)
                freq[degrees[i]]++;
            for (i = 0; i <= max_deg; i++) {
                if (freq[i] > 0) {
                    float8 p = (float8)freq[i] / n;
                    deg_entropy -= p * log2(p);
                }
            }
            pfree(freq);
        }

        /* Build results */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        pstate = palloc(sizeof(ProfileState));
        pstate->count = 9;
        pstate->call_idx = 0;
        pstate->entries = palloc(9 * sizeof(ProfileEntry));

        pstate->entries[0].metric = pstrdup("nodes"); pstate->entries[0].value = n;
        pstate->entries[1].metric = pstrdup("edges"); pstate->entries[1].value = undirected;
        pstate->entries[2].metric = pstrdup("density"); pstate->entries[2].value = density;
        pstate->entries[3].metric = pstrdup("avg_degree"); pstate->entries[3].value = avg_deg;
        pstate->entries[4].metric = pstrdup("max_degree"); pstate->entries[4].value = max_deg;
        pstate->entries[5].metric = pstrdup("triangles"); pstate->entries[5].value = triangles;
        pstate->entries[6].metric = pstrdup("avg_clustering"); pstate->entries[6].value = avg_cc;
        pstate->entries[7].metric = pstrdup("global_clustering"); pstate->entries[7].value = global_cc;
        pstate->entries[8].metric = pstrdup("degree_entropy"); pstate->entries[8].value = deg_entropy;

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = pstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    pstate = (ProfileState *) funcctx->user_fctx;

    if (pstate->call_idx < pstate->count) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        int idx = pstate->call_idx++;

        values[0] = CStringGetTextDatum(pstate->entries[idx].metric);
        values[1] = Float8GetDatum(pstate->entries[idx].value);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
