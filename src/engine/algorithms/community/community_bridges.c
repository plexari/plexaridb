/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Community Bridge Detection
 * ==========================
 * Identify edges and nodes that bridge different communities.
 *
 * Provides:
 * - Inter-community edges: edges connecting different communities
 * - Bridge nodes: nodes with connections spanning multiple communities
 *
 * Use Cases:
 * - Social network analysis (brokers, gatekeepers)
 * - Information flow bottleneck detection
 * - Network segmentation analysis
 *
 * References:
 * - Girvan & Newman (2002): "Community structure in social and biological networks"
 * - Burt (1992): "Structural Holes: The Social Structure of Competition"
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

PG_FUNCTION_INFO_V1(pdb_inter_community_edges);
PG_FUNCTION_INFO_V1(pdb_bridge_nodes);

/*
 * pdb_inter_community_edges
 *
 * Detect edges that connect nodes in different communities.
 * Uses label propagation to find communities, then identifies
 * edges crossing community boundaries.
 *
 * Returns (from_node, to_node, from_community, to_community, bridge_weight).
 * bridge_weight = 1 / sqrt(community_size_from * community_size_to).
 */
Datum
pdb_inter_community_edges(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  from_node;
        int64  to_node;
        int32  from_comm;
        int32  to_comm;
        float8 bridge_weight;
    } ICEEntry;

    typedef struct {
        ICEEntry *entries;
        int count;
        int call_idx;
    } ICEState;

    ICEState *icestate;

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

        /* The simple graph, read alike from the store and through SQL: nodes
         * in ascending id order and each pair of neighbours once, lower id
         * first, in ascending order -- a relationship repeated or
         * reciprocated is one pair, a self-loop none.  For a caller row
         * security restricts, the masked view of what its policies admit. */
        {
            static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
            MemoryContext old = MemoryContextSwitchTo(caller_ctx);
            GraphView  *gv = graphview_default();
            GraphPair  *pairs;
            int32       nn = 0;
            int32       npairs = 0;

            if (gv == NULL)
                gv = algo_view_under_row_security("inter_community_edges", reads, lengthof(reads));
            node_ids = graphview_sorted_nodes(gv, &nn);
            n = nn;
            pairs = graphview_undirected_pairs(gv, node_ids, nn, false, &npairs);
            adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_inter_community_edges");
            ef = palloc_extended((Size) Max(npairs, 1) * sizeof(int), MCXT_ALLOC_HUGE);
            et = palloc_extended((Size) Max(npairs, 1) * sizeof(int), MCXT_ALLOC_HUGE);
            for (i = 0; i < npairs; i++)
            {
                adj[(Size) pairs[i].a * n + pairs[i].b] = true;
                adj[(Size) pairs[i].b * n + pairs[i].a] = true;
                ef[i] = pairs[i].a;
                et[i] = pairs[i].b;
            }
            unique_edges = npairs;
            pfree(pairs);
            MemoryContextSwitchTo(old);
        }

        /* Label propagation for community detection */
        int *comm = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *new_comm = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) comm[i] = i;

        for (int iter = 0; iter < 20; iter++) {
            bool changed = false;
            for (i = 0; i < n; i++) {
                /* Count neighbor labels */
                int *label_count;

                CHECK_FOR_INTERRUPTS();
                label_count = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
                int best_label = comm[i];
                int best_count = 0;
                for (j = 0; j < n; j++) {
                    if (adj[i * n + j]) {
                        label_count[comm[j]]++;
                        if (label_count[comm[j]] > best_count) {
                            best_count = label_count[comm[j]];
                            best_label = comm[j];
                        }
                    }
                }
                new_comm[i] = best_label;
                if (new_comm[i] != comm[i]) changed = true;
                pfree(label_count);
            }
            memcpy(comm, new_comm, n * sizeof(int));
            if (!changed) break;
        }

        /* Compute community sizes */
        int *comm_size = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        for (i = 0; i < n; i++) comm_size[comm[i]]++;

        /* Find inter-community edges */
        ICEEntry *all_results = palloc_extended(Max(unique_edges, 1) * sizeof(ICEEntry), MCXT_ALLOC_HUGE);
        int result_count = 0;

        for (i = 0; i < unique_edges; i++) {
            if (comm[ef[i]] != comm[et[i]]) {
                int cs1 = comm_size[comm[ef[i]]];
                int cs2 = comm_size[comm[et[i]]];
                all_results[result_count].from_node = node_ids[ef[i]];
                all_results[result_count].to_node = node_ids[et[i]];
                all_results[result_count].from_comm = comm[ef[i]] + 1;
                all_results[result_count].to_comm = comm[et[i]] + 1;
                all_results[result_count].bridge_weight = 1.0 / (sqrt((double)cs1) * sqrt((double)cs2));
                result_count++;
            }
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        icestate = palloc(sizeof(ICEState));
        icestate->entries = palloc_extended(Max(result_count, 1) * sizeof(ICEEntry), MCXT_ALLOC_HUGE);
        icestate->count = result_count;
        icestate->call_idx = 0;
        if (result_count > 0)
            memcpy(icestate->entries, all_results, result_count * sizeof(ICEEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = icestate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    icestate = (ICEState *) funcctx->user_fctx;

    if (icestate->call_idx < icestate->count) {
        Datum values[5];
        bool nulls[5] = {false, false, false, false, false};
        HeapTuple tuple;
        int idx = icestate->call_idx++;

        values[0] = Int64GetDatum(icestate->entries[idx].from_node);
        values[1] = Int64GetDatum(icestate->entries[idx].to_node);
        values[2] = Int32GetDatum(icestate->entries[idx].from_comm);
        values[3] = Int32GetDatum(icestate->entries[idx].to_comm);
        values[4] = Float8GetDatum(icestate->entries[idx].bridge_weight);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_bridge_nodes
 *
 * Identify nodes that bridge multiple communities.
 * For each node, compute:
 * - Number of distinct communities in neighborhood
 * - Bridge score: entropy of community distribution
 * - Participation coefficient: 1 - sum((ki/k)^2) where ki = edges to community i
 *
 * Returns (node_id, num_communities, bridge_score, participation_coeff).
 */
Datum
pdb_bridge_nodes(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  num_communities;
        float8 bridge_score;
        float8 participation;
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

        funcctx = SRF_FIRSTCALL_INIT();

        int n = 0;
        int64 *node_ids = NULL;
        bool *adj = NULL;
        int *deg = NULL;
        bool used_csr = false;

        /* Read the graph from the store when graphview_default() offers a
         * view; otherwise the SQL path below reads it through SPI. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("bridge_nodes", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_bridge_nodes");
                deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = 2 * sizeof(int64);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("brnodes_id_to_index", n, &hash_ctl,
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

        int gid = get_current_graph_id();
        StringInfoData q;
        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&q,
            "ORDER BY n.node_id");
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "bridge_nodes: failed to load nodes");
        pfree(q.data);

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_bridge_nodes");
        deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges_undirected e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "bridge_nodes: failed to load edges");
        pfree(q.data);

        int num_edges = SPI_processed;
        for (i = 0; i < num_edges; i++) {
            bool isnull;
            CHECK_FOR_INTERRUPTS();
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

        /* Label propagation for community detection */
        int *comm = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *new_comm = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) comm[i] = i;

        for (int iter = 0; iter < 20; iter++) {
            bool changed = false;
            for (i = 0; i < n; i++) {
                int *label_count;

                CHECK_FOR_INTERRUPTS();
                label_count = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
                int best_label = comm[i];
                int best_count = 0;
                for (j = 0; j < n; j++) {
                    if (adj[i * n + j]) {
                        label_count[comm[j]]++;
                        if (label_count[comm[j]] > best_count) {
                            best_count = label_count[comm[j]];
                            best_label = comm[j];
                        }
                    }
                }
                new_comm[i] = best_label;
                if (new_comm[i] != comm[i]) changed = true;
                pfree(label_count);
            }
            memcpy(comm, new_comm, n * sizeof(int));
            if (!changed) break;
        }

        /* Compute per-node bridge metrics */
        BNEntry *results = palloc_extended(n * sizeof(BNEntry), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();

            results[i].node_id = node_ids[i];

            /* Count edges per community in neighborhood */
            int *comm_count = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
            int num_comm = 0;
            for (j = 0; j < n; j++) {
                if (adj[i * n + j]) {
                    if (comm_count[comm[j]] == 0) num_comm++;
                    comm_count[comm[j]]++;
                }
            }
            results[i].num_communities = num_comm;

            /* Bridge score: Shannon entropy of community distribution */
            double entropy = 0;
            if (deg[i] > 0) {
                for (j = 0; j < n; j++) {
                    if (comm_count[j] > 0) {
                        double p = (double)comm_count[j] / deg[i];
                        entropy -= p * log(p);
                    }
                }
            }
            results[i].bridge_score = entropy;

            /* Participation coefficient: 1 - sum((ki/k)^2) */
            double sum_sq = 0;
            if (deg[i] > 0) {
                for (j = 0; j < n; j++) {
                    if (comm_count[j] > 0) {
                        double frac = (double)comm_count[j] / deg[i];
                        sum_sq += frac * frac;
                    }
                }
            }
            results[i].participation = (deg[i] > 0) ? 1.0 - sum_sq : 0.0;

            pfree(comm_count);
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        bnstate = palloc(sizeof(BNState));
        bnstate->entries = palloc_extended(n * sizeof(BNEntry), MCXT_ALLOC_HUGE);
        bnstate->count = n;
        bnstate->call_idx = 0;
        memcpy(bnstate->entries, results, n * sizeof(BNEntry));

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

        values[0] = Int64GetDatum(bnstate->entries[idx].node_id);
        values[1] = Int32GetDatum(bnstate->entries[idx].num_communities);
        values[2] = Float8GetDatum(bnstate->entries[idx].bridge_score);
        values[3] = Float8GetDatum(bnstate->entries[idx].participation);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
