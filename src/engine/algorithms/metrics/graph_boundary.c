/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Boundary Detection
 * ========================
 * Identify boundary and periphery nodes in graphs.
 *
 * Provides:
 * - Node boundary: nodes on the boundary of their community
 * - Eccentricity periphery: nodes with maximum eccentricity
 *
 * Use Cases:
 * - Network perimeter security analysis
 * - Identifying interface nodes between communities
 * - Finding peripheral/outlier nodes
 *
 * References:
 * - Chartrand et al. (1999): "Boundary vertices in graphs"
 * - Caccetta & Smyth (1992): "Graph periphery concepts"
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

PG_FUNCTION_INFO_V1(pdb_boundary_nodes);
PG_FUNCTION_INFO_V1(pdb_periphery_analysis);

/* Hash entry mapping a node id to its dense index */
typedef struct
{
    int64 id;
    int32 idx;
} IdIdxEntry;

/*
 * pdb_boundary_nodes
 *
 * A node v is a boundary node if there exists some node u such that
 * no neighbor of v is farther from u than v is.
 * i.e., v is a "local extremum" of distance from u.
 *
 * Returns (node_id, is_boundary, boundary_witness, max_distance).
 * boundary_witness = the node u that witnesses v's boundary status.
 */
Datum
pdb_boundary_nodes(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  is_boundary;
        int64  boundary_witness;
        int32  max_distance;
    } BDEntry;

    typedef struct {
        BDEntry *entries;
        int count;
        int call_idx;
    } BDState;

    BDState *bdstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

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
            gv = algo_view_under_row_security("boundary_nodes", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_boundary_nodes");

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = sizeof(IdIdxEntry);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("boundary_id_to_index", n, &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < n; i++)
                {
                    IdIdxEntry *ent = (IdIdxEntry *) hash_search(id_to_index, &node_ids[i],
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
                        IdIdxEntry *ent = (IdIdxEntry *) hash_search(id_to_index, &nb[kk],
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
            elog(ERROR, "boundary: failed to load nodes");

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_boundary_nodes");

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
            elog(ERROR, "boundary: failed to load edges");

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
            }
        }

        SPI_finish();
        } /* end !used_csr */

        /* Breadth-first search (BFS) from each node gives all-pairs
         * distances. */
        int *dist_all = pdb_dense_alloc(CurrentMemoryContext, n, sizeof(int), false, "pdb_boundary_nodes");
        int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) dist_all[i * n + j] = -1;
            dist_all[i * n + i] = 0;
            int qh = 0, qt = 0;
            queue[qt++] = i;
            while (qh < qt) {
                int v = queue[qh++];
                CHECK_FOR_INTERRUPTS();
                for (j = 0; j < n; j++) {
                    if (adj[v * n + j] && dist_all[i * n + j] < 0) {
                        dist_all[i * n + j] = dist_all[i * n + v] + 1;
                        queue[qt++] = j;
                    }
                }
            }
        }

        /* Check boundary condition for each node */
        BDEntry *results = palloc_extended(n * sizeof(BDEntry), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            results[i].node_id = node_ids[i];
            results[i].is_boundary = 0;
            results[i].boundary_witness = node_ids[i];
            results[i].max_distance = 0;

            /* Find max distance from i to any node */
            for (j = 0; j < n; j++) {
                if (dist_all[i * n + j] > results[i].max_distance)
                    results[i].max_distance = dist_all[i * n + j];
            }

            /* v=i is boundary if exists u such that no neighbor of v is farther from u */
            for (int u = 0; u < n; u++) {
                CHECK_FOR_INTERRUPTS();
                if (u == i) continue;
                if (dist_all[u * n + i] < 0) continue; /* not reachable */

                int d_u_v = dist_all[u * n + i];
                bool is_boundary_for_u = true;

                for (j = 0; j < n; j++) {
                    if (adj[i * n + j] && dist_all[u * n + j] > d_u_v) {
                        is_boundary_for_u = false;
                        break;
                    }
                }

                if (is_boundary_for_u) {
                    results[i].is_boundary = 1;
                    results[i].boundary_witness = node_ids[u];
                    break;
                }
            }
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        bdstate = palloc(sizeof(BDState));
        bdstate->entries = palloc_extended(n * sizeof(BDEntry), MCXT_ALLOC_HUGE);
        bdstate->count = n;
        bdstate->call_idx = 0;
        memcpy(bdstate->entries, results, n * sizeof(BDEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = bdstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    bdstate = (BDState *) funcctx->user_fctx;

    if (bdstate->call_idx < bdstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = bdstate->call_idx++;

        values[0] = Int64GetDatum(bdstate->entries[idx].node_id);
        values[1] = Int32GetDatum(bdstate->entries[idx].is_boundary);
        values[2] = Int64GetDatum(bdstate->entries[idx].boundary_witness);
        values[3] = Int32GetDatum(bdstate->entries[idx].max_distance);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_periphery_analysis
 *
 * Classify nodes by eccentricity into center, middle, and periphery.
 * - Center: eccentricity == radius (minimum eccentricity)
 * - Periphery: eccentricity == diameter (maximum eccentricity)
 * - Middle: everything in between
 *
 * Returns (node_id, eccentricity, classification, radius, diameter).
 */
Datum
pdb_periphery_analysis(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  eccentricity;
        int32  classification; /* 0=center, 1=middle, 2=periphery */
        int32  radius;
        int32  diameter;
    } PAEntry;

    typedef struct {
        PAEntry *entries;
        int count;
        int call_idx;
    } PAState;

    PAState *pastate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        int n = 0;
        int64 *node_ids = NULL;
        bool *adj = NULL;
        bool used_csr = false;

        funcctx = SRF_FIRSTCALL_INIT();

        /* Read the graph from the store when graphview_default() answers. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("periphery_analysis", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_periphery_analysis");

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = sizeof(IdIdxEntry);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("periphery_id_to_index", n, &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < n; i++)
                {
                    IdIdxEntry *ent = (IdIdxEntry *) hash_search(id_to_index, &node_ids[i],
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
                        IdIdxEntry *ent = (IdIdxEntry *) hash_search(id_to_index, &nb[kk],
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
            elog(ERROR, "periphery: failed to load nodes");

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_periphery_analysis");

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
            elog(ERROR, "periphery: failed to load edges");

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
            }
        }

        SPI_finish();
        } /* end !used_csr */

        /* Compute eccentricity via BFS for each node */
        int *ecc = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *dist = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int radius = INT32_MAX, diameter = 0;

        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) dist[j] = -1;
            dist[i] = 0;
            int qh = 0, qt = 0;
            queue[qt++] = i;
            int max_d = 0;
            while (qh < qt) {
                int v = queue[qh++];
                CHECK_FOR_INTERRUPTS();
                for (j = 0; j < n; j++) {
                    if (adj[v * n + j] && dist[j] < 0) {
                        dist[j] = dist[v] + 1;
                        if (dist[j] > max_d) max_d = dist[j];
                        queue[qt++] = j;
                    }
                }
            }
            ecc[i] = max_d;
            if (max_d < radius) radius = max_d;
            if (max_d > diameter) diameter = max_d;
        }

        /* Classify nodes */
        PAEntry *results = palloc_extended(n * sizeof(PAEntry), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            results[i].node_id = node_ids[i];
            results[i].eccentricity = ecc[i];
            results[i].radius = radius;
            results[i].diameter = diameter;

            if (ecc[i] == radius)
                results[i].classification = 0; /* center */
            else if (ecc[i] == diameter)
                results[i].classification = 2; /* periphery */
            else
                results[i].classification = 1; /* middle */
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        pastate = palloc(sizeof(PAState));
        pastate->entries = palloc_extended(n * sizeof(PAEntry), MCXT_ALLOC_HUGE);
        pastate->count = n;
        pastate->call_idx = 0;
        memcpy(pastate->entries, results, n * sizeof(PAEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = pastate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    pastate = (PAState *) funcctx->user_fctx;

    if (pastate->call_idx < pastate->count) {
        Datum values[5];
        bool nulls[5] = {false, false, false, false, false};
        HeapTuple tuple;
        int idx = pastate->call_idx++;

        values[0] = Int64GetDatum(pastate->entries[idx].node_id);
        values[1] = Int32GetDatum(pastate->entries[idx].eccentricity);
        values[2] = Int32GetDatum(pastate->entries[idx].classification);
        values[3] = Int32GetDatum(pastate->entries[idx].radius);
        values[4] = Int32GetDatum(pastate->entries[idx].diameter);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
