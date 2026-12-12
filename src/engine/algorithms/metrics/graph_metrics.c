/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Metrics Aggregation
 * =========================
 * Compute several graph metrics in one function call.
 *
 * Provides:
 * - Graph health score: composite metric evaluating network quality
 * - Comparison report: compare current graph against ideal properties
 *
 * These are high-level functions that combine multiple lower-level
 * metrics into actionable insights.
 *
 * Use Cases:
 * - Quick network quality assessment
 * - Monitoring graph health over time
 * - Comparing network designs
 *
 * References:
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

PG_FUNCTION_INFO_V1(pdb_graph_health);
PG_FUNCTION_INFO_V1(pdb_connectivity_summary);

/* Hash entry mapping a node id to its dense index */
typedef struct
{
    int64 id;
    int32 idx;
} HealthIdEntry;

/*
 * pdb_graph_health
 *
 * Compute a composite health score for the graph.
 * Evaluates connectivity, efficiency, robustness, and balance.
 *
 * Returns (metric, score, description) with individual and overall scores.
 */
Datum
pdb_graph_health(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
    FuncCallContext *funcctx;

    typedef struct {
        char   *metric;
        float8  score;
        char   *description;
    } HealthEntry;

    typedef struct {
        HealthEntry *entries;
        int count;
        int call_idx;
    } HealthState;

    HealthState *hstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j, k;
        int n = 0;
        int64 *node_ids = NULL;
        int32 *degrees = NULL;
        bool  *adj = NULL;
        bool used_csr = false;

        funcctx = SRF_FIRSTCALL_INIT();

        /* Read the graph from the store when graphview_default() answers. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("graph_health", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_graph_health");

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = sizeof(HealthIdEntry);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("graph_health_id_to_index", n, &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < n; i++)
                {
                    HealthIdEntry *ent = (HealthIdEntry *) hash_search(id_to_index, &node_ids[i],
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
                        HealthIdEntry *ent = (HealthIdEntry *) hash_search(id_to_index, &nb[kk],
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
            elog(ERROR, "health: failed to load nodes");

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        degrees = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_graph_health");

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
            elog(ERROR, "health: failed to load edges");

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
            }
        }
        SPI_finish();
        } /* end !used_csr */

        /* 1. Connectivity score: fraction of node pairs that are reachable */
        int *dist = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int reachable_pairs = 0;
        int total_pairs = n * (n - 1) / 2;
        float8 total_dist = 0;

        for (i = 0; i < n; i++) {
            int qh, qt;
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) dist[j] = -1;
            dist[i] = 0; qh = 0; qt = 0;
            queue[qt++] = i;
            while (qh < qt) {
                int v = queue[qh++];
                CHECK_FOR_INTERRUPTS();
                for (k = 0; k < n; k++) {
                    if (dist[k] < 0 && adj[v * n + k]) {
                        dist[k] = dist[v] + 1;
                        queue[qt++] = k;
                    }
                }
            }
            for (j = i + 1; j < n; j++) {
                if (dist[j] > 0) {
                    reachable_pairs++;
                    total_dist += dist[j];
                }
            }
        }

        float8 connectivity = (total_pairs > 0) ? (float8)reachable_pairs / total_pairs : 0;

        /* 2. Efficiency: the inverse of the average shortest-path length
         * over reachable pairs, so a complete graph scores 1. */
        float8 avg_path = (reachable_pairs > 0) ? total_dist / reachable_pairs : 0;
        float8 efficiency = (avg_path > 0) ? 1.0 / avg_path : 0;
        (void) efficiency;

        /* 3. Balance: how evenly distributed are degrees? */
        float8 avg_deg = 0, deg_std = 0;
        for (i = 0; i < n; i++) avg_deg += degrees[i];
        avg_deg /= (n > 0 ? n : 1);
        for (i = 0; i < n; i++) {
            float8 d = degrees[i] - avg_deg;
            deg_std += d * d;
        }
        deg_std = sqrt(deg_std / (n > 0 ? n : 1));
        float8 balance = (avg_deg > 0) ? 1.0 - (deg_std / avg_deg) : 1.0;
        if (balance < 0) balance = 0;

        /* 4. Clustering: average local clustering coefficient */
        float8 avg_cc = 0;
        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            if (degrees[i] >= 2) {
                int tri = 0;
                for (j = 0; j < n; j++) {
                    CHECK_FOR_INTERRUPTS();
                    if (!adj[i * n + j]) continue;
                    for (k = j + 1; k < n; k++) {
                        if (adj[i * n + k] && adj[j * n + k]) tri++;
                    }
                }
                avg_cc += (2.0 * tri) / ((float8)degrees[i] * (degrees[i] - 1));
            }
        }
        avg_cc /= (n > 0 ? n : 1);

        /* Overall health = weighted average */
        float8 overall = connectivity * 0.3 + efficiency * 0.2 + balance * 0.2 + avg_cc * 0.3;

        /* Build results */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        hstate = palloc(sizeof(HealthState));
        hstate->count = 5;
        hstate->call_idx = 0;
        hstate->entries = palloc(5 * sizeof(HealthEntry));

        hstate->entries[0].metric = pstrdup("connectivity");
        hstate->entries[0].score = connectivity;
        hstate->entries[0].description = pstrdup("Fraction of reachable node pairs");

        hstate->entries[1].metric = pstrdup("efficiency");
        hstate->entries[1].score = efficiency;
        hstate->entries[1].description = pstrdup("Inverse average path length");

        hstate->entries[2].metric = pstrdup("balance");
        hstate->entries[2].score = balance;
        hstate->entries[2].description = pstrdup("Degree distribution uniformity");

        hstate->entries[3].metric = pstrdup("clustering");
        hstate->entries[3].score = avg_cc;
        hstate->entries[3].description = pstrdup("Average local clustering coefficient");

        hstate->entries[4].metric = pstrdup("overall_health");
        hstate->entries[4].score = overall;
        hstate->entries[4].description = pstrdup("Weighted composite health score");

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = hstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    hstate = (HealthState *) funcctx->user_fctx;

    if (hstate->call_idx < hstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = hstate->call_idx++;

        values[0] = CStringGetTextDatum(hstate->entries[idx].metric);
        values[1] = Float8GetDatum(hstate->entries[idx].score);
        values[2] = CStringGetTextDatum(hstate->entries[idx].description);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_connectivity_summary
 *
 * Summary of connectivity properties in a single call.
 *
 * Returns (num_components, largest_component, smallest_component,
 *          avg_component_size, is_connected).
 */
Datum
pdb_connectivity_summary(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
    TupleDesc tupdesc;
    Datum values[5];
    bool nulls[5] = {false, false, false, false, false};
    HeapTuple tuple;
    MemoryContext caller_ctx = CurrentMemoryContext;
    int i, j;
    int n = 0;
    int64 *node_ids = NULL;
    bool *adj = NULL;
    bool used_csr = false;

    /* Read the graph from the store when graphview_default() answers. */
    {
    GraphView *gv = graphview_default();
    /* a caller row security restricts: the masked view of what its
     * policies admit, where the store can give one */
    if (gv == NULL)
        gv = algo_view_under_row_security("connectivity_summary", reads, lengthof(reads));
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
            adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_connectivity_summary");

            memset(&hash_ctl, 0, sizeof(hash_ctl));
            hash_ctl.keysize = sizeof(int64);
            hash_ctl.entrysize = sizeof(HealthIdEntry);
            hash_ctl.hcxt = CurrentMemoryContext;
            id_to_index = hash_create("conn_summary_id_to_index", n, &hash_ctl,
                                      HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
            for (i = 0; i < n; i++)
            {
                HealthIdEntry *ent = (HealthIdEntry *) hash_search(id_to_index, &node_ids[i],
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
                    HealthIdEntry *ent = (HealthIdEntry *) hash_search(id_to_index, &nb[kk],
                                                       HASH_FIND, NULL);
                    if (ent)
                    {
                        int idx = ent->idx;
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
        elog(ERROR, "conn_summary: failed to load nodes");

    n = SPI_processed;
    if (n == 0) {
        SPI_finish();
        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        tupdesc = BlessTupleDesc(tupdesc);
        values[0] = Int32GetDatum(0);
        values[1] = Int32GetDatum(0);
        values[2] = Int32GetDatum(0);
        values[3] = Float8GetDatum(0.0);
        values[4] = BoolGetDatum(true);
        tuple = heap_form_tuple(tupdesc, values, nulls);
        PG_RETURN_DATUM(HeapTupleGetDatum(tuple));
    }

    node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < n; i++) {
        bool isnull;
        node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
    }

    adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_connectivity_summary");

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
        elog(ERROR, "conn_summary: failed to load edges");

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
        if (fi >= 0 && ti >= 0) {
            adj[fi * n + ti] = true;
            adj[ti * n + fi] = true;
        }
    }

    SPI_finish();
    } /* end !used_csr */

    /* An empty graph returns one row of zeros. */
    if (n == 0) {
        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        tupdesc = BlessTupleDesc(tupdesc);
        values[0] = Int32GetDatum(0);
        values[1] = Int32GetDatum(0);
        values[2] = Int32GetDatum(0);
        values[3] = Float8GetDatum(0.0);
        values[4] = BoolGetDatum(true);
        tuple = heap_form_tuple(tupdesc, values, nulls);
        PG_RETURN_DATUM(HeapTupleGetDatum(tuple));
    }

    /* Find connected components by breadth-first search. */
    bool *visited = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
    int num_components = 0;
    int largest = 0, smallest = n + 1;
    float8 total_sizes = 0;

    for (i = 0; i < n; i++) {
        int qh, qt, comp_size;

        if (visited[i]) continue;
        num_components++;
        qh = 0; qt = 0; comp_size = 0;
        visited[i] = true;
        queue[qt++] = i;
        while (qh < qt) {
            int u = queue[qh++];
            CHECK_FOR_INTERRUPTS();
            comp_size++;
            for (j = 0; j < n; j++) {
                if (!visited[j] && adj[u * n + j]) {
                    visited[j] = true;
                    queue[qt++] = j;
                }
            }
        }
        if (comp_size > largest) largest = comp_size;
        if (comp_size < smallest) smallest = comp_size;
        total_sizes += comp_size;
    }

    float8 avg_size = (num_components > 0) ? total_sizes / num_components : 0;
    bool is_connected = (num_components <= 1);

    if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
        elog(ERROR, "return type must be a row type");
    tupdesc = BlessTupleDesc(tupdesc);

    values[0] = Int32GetDatum(num_components);
    values[1] = Int32GetDatum(largest);
    values[2] = Int32GetDatum(smallest);
    values[3] = Float8GetDatum(avg_size);
    values[4] = BoolGetDatum(is_connected);

    tuple = heap_form_tuple(tupdesc, values, nulls);
    PG_RETURN_DATUM(HeapTupleGetDatum(tuple));
}
