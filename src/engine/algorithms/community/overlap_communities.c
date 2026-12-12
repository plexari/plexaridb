/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Overlapping Community Detection
 * ================================
 * Detect overlapping communities where nodes can belong to multiple groups.
 *
 * Unlike Louvain/Leiden which assign each node to exactly one community,
 * overlapping methods allow nodes to be members of multiple communities.
 *
 * Uses a local expansion approach: start from seed nodes and expand
 * communities by adding nodes that improve community fitness.
 *
 * Provides:
 * - Overlapping community membership
 * - Community overlap analysis
 *
 * Use Cases:
 * - Social network analysis (people belong to multiple groups)
 * - Protein function prediction (proteins have multiple functions)
 * - Document classification (documents cover multiple topics)
 *
 * References:
 * - Lancichinetti et al. (2009): "Detecting the overlapping and hierarchical community structure"
 * - Ahn et al. (2010): "Link communities reveal multiscale complexity in networks"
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

PG_FUNCTION_INFO_V1(pdb_overlap_communities);
PG_FUNCTION_INFO_V1(pdb_overlap_analysis);

/*
 * pdb_overlap_communities
 *
 * Detect overlapping communities using local expansion.
 * Each node starts as a seed, communities expand by adding
 * neighbors with high internal connectivity.
 *
 * Parameters:
 *   min_community_size: minimum community size (default 3)
 *   expansion_threshold: minimum fraction of neighbors in community to join (default 0.5)
 *
 * Returns (node_id, community_id, membership_strength).
 */
Datum
pdb_overlap_communities(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  community_id;
        float8 membership;
    } OCEntry;

    typedef struct {
        OCEntry *entries;
        int count;
        int call_idx;
    } OCState;

    OCState *ocstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int min_size = PG_NARGS() > 0 ? PG_GETARG_INT32(0) : 3;
        float8 threshold = PG_NARGS() > 1 ? PG_GETARG_FLOAT8(1) : 0.5;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

        if (min_size < 2) min_size = 2;
        if (threshold < 0.1) threshold = 0.1;
        if (threshold > 1.0) threshold = 1.0;

        int n = 0;
        int64 *node_ids = NULL;
        int *adj_list = NULL;
        int *adj_count = NULL;
        bool used_csr = false;

        /* Read the graph from the store when graphview_default() offers a
         * view; otherwise the SQL path below reads it through SPI. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("overlap_communities", reads, lengthof(reads));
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
                bool *seen;

                n = all_n;
                node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
                memcpy(node_ids, all_nodes, n * sizeof(int64));
                pfree(all_nodes);
                adj_list = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_overlap_communities");
                adj_count = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
                seen = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_overlap_communities");

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = 2 * sizeof(int64);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("oc_id_to_index", n, &hash_ctl,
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
                            if (!seen[i * n + idx])
                            {
                                seen[i * n + idx] = true;
                                seen[idx * n + i] = true;
                                adj_list[i * n + adj_count[i]++] = idx;
                                /* a self-loop is listed once: a row holds n entries */
                                if (idx != i)
                                    adj_list[idx * n + adj_count[idx]++] = i;
                            }
                        }
                    }
                }

                pfree(seen);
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
            elog(ERROR, "overlap: failed to load nodes");
        pfree(q.data);

        n = SPI_processed;
        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        adj_list = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_overlap_communities");
        adj_count = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        bool *adj_matrix = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_overlap_communities");

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "overlap: failed to load edges");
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
            if (fi >= 0 && ti >= 0 && !adj_matrix[fi * n + ti]) {
                adj_matrix[fi * n + ti] = true;
                adj_matrix[ti * n + fi] = true;
                adj_list[fi * n + adj_count[fi]++] = ti;
                /* a self-loop is listed once: a row holds n entries */
                if (ti != fi)
                    adj_list[ti * n + adj_count[ti]++] = fi;
            }
        }

        SPI_finish();
        } /* end !used_csr */

        /* Local community expansion from each high-degree node as seed */
        /* Sort nodes by degree (descending) for seed selection */
        int *seed_order = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) seed_order[i] = i;
        for (i = 0; i < n - 1; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = i + 1; j < n; j++) {
                if (adj_count[seed_order[j]] > adj_count[seed_order[i]]) {
                    int tmp = seed_order[i];
                    seed_order[i] = seed_order[j];
                    seed_order[j] = tmp;
                }
            }
        }

        /* Community storage */
        int max_communities = n;
        bool **communities = palloc_extended(max_communities * sizeof(bool *), MCXT_ALLOC_HUGE);
        int *comm_sizes = palloc_extended(max_communities * sizeof(int), MCXT_ALLOC_HUGE);
        int num_communities = 0;

        for (int s = 0; s < n && num_communities < max_communities; s++) {
            int seed = seed_order[s];
            if (adj_count[seed] < min_size - 1) continue;

            bool *comm = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
            comm[seed] = true;
            int size = 1;
            bool changed = true;

            /* Expand community */
            while (changed) {
                CHECK_FOR_INTERRUPTS();
                changed = false;
                for (i = 0; i < n; i++) {
                    CHECK_FOR_INTERRUPTS();
                    if (comm[i]) continue;

                    /* Count neighbors in community */
                    int in_comm = 0;
                    for (j = 0; j < adj_count[i]; j++) {
                        if (comm[adj_list[i * n + j]])
                            in_comm++;
                    }

                    /* Add if enough neighbors are in community */
                    float8 frac = (adj_count[i] > 0) ?
                        (float8)in_comm / adj_count[i] : 0;

                    if (frac >= threshold && in_comm >= 1) {
                        comm[i] = true;
                        size++;
                        changed = true;
                    }
                }
            }

            /* Only keep community if large enough */
            if (size >= min_size) {
                /* Check if this community is substantially different from existing ones */
                bool is_duplicate = false;
                for (i = 0; i < num_communities; i++) {
                    int overlap = 0, union_size = 0;
                    CHECK_FOR_INTERRUPTS();
                    for (j = 0; j < n; j++) {
                        if (comm[j] && communities[i][j]) overlap++;
                        if (comm[j] || communities[i][j]) union_size++;
                    }
                    /* Jaccard > 0.8 means too similar */
                    if (union_size > 0 && (float8)overlap / union_size > 0.8) {
                        is_duplicate = true;
                        break;
                    }
                }

                if (!is_duplicate) {
                    communities[num_communities] = comm;
                    comm_sizes[num_communities] = size;
                    num_communities++;
                } else {
                    pfree(comm);
                }
            } else {
                pfree(comm);
            }
        }

        /* Build result: one row per (node, community) membership */
        int total_entries = 0;
        for (i = 0; i < num_communities; i++)
            total_entries += comm_sizes[i];

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        ocstate = palloc(sizeof(OCState));
        ocstate->entries = palloc_extended(total_entries * sizeof(OCEntry), MCXT_ALLOC_HUGE);
        ocstate->call_idx = 0;

        int idx = 0;
        for (i = 0; i < num_communities; i++) {
            for (j = 0; j < n; j++) {
                CHECK_FOR_INTERRUPTS();
                if (!communities[i][j]) continue;

                /* Compute membership strength: fraction of neighbors also in community */
                int in_comm = 0;
                for (int k = 0; k < adj_count[j]; k++) {
                    if (communities[i][adj_list[j * n + k]])
                        in_comm++;
                }
                float8 strength = (adj_count[j] > 0) ?
                    (float8)in_comm / adj_count[j] : 1.0;

                ocstate->entries[idx].node_id = node_ids[j];
                ocstate->entries[idx].community_id = i + 1;
                ocstate->entries[idx].membership = strength;
                idx++;
            }
        }

        ocstate->count = idx;

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = ocstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    ocstate = (OCState *) funcctx->user_fctx;

    if (ocstate->call_idx < ocstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = ocstate->call_idx++;

        values[0] = Int64GetDatum(ocstate->entries[idx].node_id);
        values[1] = Int32GetDatum(ocstate->entries[idx].community_id);
        values[2] = Float8GetDatum(ocstate->entries[idx].membership);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_overlap_analysis
 *
 * Analyze the overlap structure: for each node, report how many
 * communities it belongs to and its overlap coefficient.
 *
 * Parameters:
 *   min_community_size: same as pdb_overlap_communities (default 3)
 *
 * Returns (node_id, num_communities, overlap_coefficient, is_bridge_node).
 */
Datum
pdb_overlap_analysis(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  num_comms;
        float8 overlap_coeff;
        bool   is_bridge;
    } OAEntry;

    typedef struct {
        OAEntry *entries;
        int count;
        int call_idx;
    } OAState;

    OAState *oastate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int min_size = PG_NARGS() > 0 ? PG_GETARG_INT32(0) : 3;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

        if (min_size < 2) min_size = 2;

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
            elog(ERROR, "overlap_analysis: failed to load nodes");
        pfree(q.data);

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        int *adj_list = pdb_dense_alloc(caller_ctx, n, sizeof(int), false, "pdb_overlap_analysis");
        int *adj_count = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        bool *adj_matrix = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_overlap_analysis");

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "overlap_analysis: failed to load edges");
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
            if (fi >= 0 && ti >= 0 && !adj_matrix[fi * n + ti]) {
                adj_matrix[fi * n + ti] = true;
                adj_matrix[ti * n + fi] = true;
                adj_list[fi * n + adj_count[fi]++] = ti;
                /* a self-loop is listed once: a row holds n entries */
                if (ti != fi)
                    adj_list[ti * n + adj_count[ti]++] = fi;
            }
        }

        SPI_finish();

        /* Run same community detection as overlap_communities */
        int *seed_order = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) seed_order[i] = i;
        for (i = 0; i < n - 1; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = i + 1; j < n; j++) {
                if (adj_count[seed_order[j]] > adj_count[seed_order[i]]) {
                    int tmp = seed_order[i];
                    seed_order[i] = seed_order[j];
                    seed_order[j] = tmp;
                }
            }
        }

        int *membership_count = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int num_communities = 0;
        float8 threshold = 0.5;

        for (int s = 0; s < n; s++) {
            int seed = seed_order[s];
            if (adj_count[seed] < min_size - 1) continue;

            bool *comm = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
            comm[seed] = true;
            int size = 1;
            bool changed = true;

            while (changed) {
                CHECK_FOR_INTERRUPTS();
                changed = false;
                for (i = 0; i < n; i++) {
                    CHECK_FOR_INTERRUPTS();
                    if (comm[i]) continue;
                    int in_comm = 0;
                    for (j = 0; j < adj_count[i]; j++) {
                        if (comm[adj_list[i * n + j]])
                            in_comm++;
                    }
                    float8 frac = (adj_count[i] > 0) ? (float8)in_comm / adj_count[i] : 0;
                    if (frac >= threshold && in_comm >= 1) {
                        comm[i] = true;
                        size++;
                        changed = true;
                    }
                }
            }

            if (size >= min_size) {
                bool is_dup = false;
                /* Duplicate check: earlier communities are not stored here,
                 * so skip this one when more than 80% of its nodes already
                 * belong to any earlier community. */
                if (num_communities > 0) {
                    int overlap_nodes = 0;
                    for (i = 0; i < n; i++) {
                        if (comm[i] && membership_count[i] > 0) overlap_nodes++;
                    }
                    if (size > 0 && (float8)overlap_nodes / size > 0.8)
                        is_dup = true;
                }

                if (!is_dup) {
                    num_communities++;
                    for (i = 0; i < n; i++) {
                        if (comm[i]) membership_count[i]++;
                    }
                }
            }
            pfree(comm);
        }

        /* Find max membership for normalization */
        int max_membership = 1;
        for (i = 0; i < n; i++) {
            if (membership_count[i] > max_membership)
                max_membership = membership_count[i];
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        oastate = palloc(sizeof(OAState));
        oastate->entries = palloc_extended(n * sizeof(OAEntry), MCXT_ALLOC_HUGE);
        oastate->count = n;
        oastate->call_idx = 0;

        for (i = 0; i < n; i++) {
            oastate->entries[i].node_id = node_ids[i];
            oastate->entries[i].num_comms = membership_count[i];
            oastate->entries[i].overlap_coeff = (max_membership > 0) ?
                (float8)membership_count[i] / max_membership : 0;
            /* Bridge node: belongs to multiple communities */
            oastate->entries[i].is_bridge = (membership_count[i] > 1);
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = oastate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    oastate = (OAState *) funcctx->user_fctx;

    if (oastate->call_idx < oastate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = oastate->call_idx++;

        values[0] = Int64GetDatum(oastate->entries[idx].node_id);
        values[1] = Int32GetDatum(oastate->entries[idx].num_comms);
        values[2] = Float8GetDatum(oastate->entries[idx].overlap_coeff);
        values[3] = BoolGetDatum(oastate->entries[idx].is_bridge);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
