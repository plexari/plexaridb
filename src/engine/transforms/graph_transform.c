/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Transformations
 * =====================
 * Compute derived graphs from the original graph.
 *
 * Provides:
 * - Line graph: edges become nodes, adjacency = shared endpoint
 * - Graph power: G^k where nodes within distance k are connected
 *
 * Use Cases:
 * - Edge clustering (via line graph + community detection)
 * - Network diameter reduction (graph power)
 * - Scheduling (line graph for edge coloring)
 *
 * References:
 * - Whitney (1932): "Congruent graphs and the connectivity of graphs"
 * - Mohar (1991): "The Laplacian spectrum of graphs"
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

#include "plexaridb.h"   /* get_current_graph_id() for scoping reads */
#include "graphview.h"   /* GraphView: whole-graph reads from the store */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_line_graph);
PG_FUNCTION_INFO_V1(pdb_graph_power);

/*
 * pdb_line_graph
 *
 * Compute the line graph L(G). Each edge in G becomes a node in L(G).
 * Two nodes in L(G) are adjacent if the corresponding edges in G share an endpoint.
 *
 * Returns (edge_node_id, from_original, to_original, line_degree).
 */
Datum
pdb_line_graph(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int32  edge_node_id;
        int64  from_original;
        int64  to_original;
        int32  line_degree;
    } LGEntry;

    typedef struct {
        LGEntry *entries;
        int count;
        int call_idx;
    } LGState;

    LGState *lgstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

        int n = 0;
        int64 *node_ids = NULL;
        bool *adj = NULL;
        int *ef = NULL;
        int *et = NULL;
        int unique_edges = 0;
        bool used_csr = false;

        /* Read the graph store when graphview_default() serves this
         * snapshot; otherwise read the tables through SPI below. */
        {
        GraphView *gv = graphview_default();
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_line_graph");
                ef = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_line_graph");
                et = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_line_graph");

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = 2 * sizeof(int64);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("linegr_id_to_index", n, &hash_ctl,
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

        {
            StringInfoData q;
            int gid = get_current_graph_id();
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
            appendStringInfoString(&q,
                "ORDER BY n.node_id");
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "line_graph: failed to load nodes");
            pfree(q.data);
        }

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_line_graph");
        ef = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_line_graph");
        et = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_line_graph");

        {
            StringInfoData q;
            int gid = get_current_graph_id();
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "line_graph: failed to load edges");
            pfree(q.data);
        }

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

        /* Compute line graph degrees */
        int *line_deg = palloc_extended(unique_edges * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        for (i = 0; i < unique_edges; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = i + 1; j < unique_edges; j++) {
                /* Two edges share an endpoint? */
                if (ef[i] == ef[j] || ef[i] == et[j] ||
                    et[i] == ef[j] || et[i] == et[j]) {
                    line_deg[i]++;
                    line_deg[j]++;
                }
            }
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        lgstate = palloc(sizeof(LGState));
        lgstate->entries = palloc_extended(Max(unique_edges, 1) * sizeof(LGEntry), MCXT_ALLOC_HUGE);
        lgstate->count = unique_edges;
        lgstate->call_idx = 0;

        for (i = 0; i < unique_edges; i++) {
            lgstate->entries[i].edge_node_id = i + 1;
            lgstate->entries[i].from_original = node_ids[ef[i]];
            lgstate->entries[i].to_original = node_ids[et[i]];
            lgstate->entries[i].line_degree = line_deg[i];
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = lgstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    lgstate = (LGState *) funcctx->user_fctx;

    if (lgstate->call_idx < lgstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = lgstate->call_idx++;

        values[0] = Int32GetDatum(lgstate->entries[idx].edge_node_id);
        values[1] = Int64GetDatum(lgstate->entries[idx].from_original);
        values[2] = Int64GetDatum(lgstate->entries[idx].to_original);
        values[3] = Int32GetDatum(lgstate->entries[idx].line_degree);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_graph_power
 *
 * Compute the k-th power of the graph G^k.
 * In G^k, two nodes are adjacent if their distance in G is at most k.
 *
 * Returns (node_id, power_degree, original_degree).
 */
Datum
pdb_graph_power(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  power_degree;
        int32  original_degree;
    } GPEntry;

    typedef struct {
        GPEntry *entries;
        int count;
        int call_idx;
    } GPState;

    GPState *gpstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        int k = PG_GETARG_INT32(0);

        if (k < 1) k = 2;
        if (k > 10) k = 10;

        funcctx = SRF_FIRSTCALL_INIT();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        {
            StringInfoData q;
            int gid = get_current_graph_id();
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
            appendStringInfoString(&q,
                "ORDER BY n.node_id");
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "graph_power: failed to load nodes");
            pfree(q.data);
        }

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_graph_power");
        int *orig_deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        {
            StringInfoData q;
            int gid = get_current_graph_id();
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "graph_power: failed to load edges");
            pfree(q.data);
        }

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
                orig_deg[fi]++;
                orig_deg[ti]++;
            }
        }

        SPI_finish();

        /* BFS from each node to find all nodes within distance k */
        int *power_deg = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int *dist = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            for (j = 0; j < n; j++) dist[j] = -1;
            dist[i] = 0;
            int qh = 0, qt = 0;
            queue[qt++] = i;
            while (qh < qt) {
                int v = queue[qh++];
                CHECK_FOR_INTERRUPTS();
                if (dist[v] >= k) continue;
                for (j = 0; j < n; j++) {
                    if (adj[v * n + j] && dist[j] < 0) {
                        dist[j] = dist[v] + 1;
                        queue[qt++] = j;
                    }
                }
            }
            for (j = 0; j < n; j++) {
                if (j != i && dist[j] > 0 && dist[j] <= k)
                    power_deg[i]++;
            }
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        gpstate = palloc(sizeof(GPState));
        gpstate->entries = palloc_extended(n * sizeof(GPEntry), MCXT_ALLOC_HUGE);
        gpstate->count = n;
        gpstate->call_idx = 0;

        for (i = 0; i < n; i++) {
            gpstate->entries[i].node_id = node_ids[i];
            gpstate->entries[i].power_degree = power_deg[i];
            gpstate->entries[i].original_degree = orig_deg[i];
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = gpstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    gpstate = (GPState *) funcctx->user_fctx;

    if (gpstate->call_idx < gpstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = gpstate->call_idx++;

        values[0] = Int64GetDatum(gpstate->entries[idx].node_id);
        values[1] = Int32GetDatum(gpstate->entries[idx].power_degree);
        values[2] = Int32GetDatum(gpstate->entries[idx].original_degree);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
