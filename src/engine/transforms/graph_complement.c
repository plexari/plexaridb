/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Complement
 * =================
 * Compute the complement graph and related operations.
 *
 * The complement of a graph G has the same vertices but edges only where
 * G does NOT have edges. If G has edge (u,v), the complement does not,
 * and vice versa.
 *
 * Properties:
 * - complement(complement(G)) = G
 * - A clique in G is an independent set in complement(G)
 * - Chromatic number of complement relates to clique cover number
 *
 * Use Cases:
 * - Finding independent sets (cliques in complement)
 * - Graph density analysis
 * - Network gap analysis
 * - Complementary relationship discovery
 *
 * References:
 * - Whitney (1932): "Congruent Graphs and the Connectivity of Graphs"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/hsearch.h"
#include "utils/memutils.h"
#include "executor/spi.h"
#include <string.h>
#include <limits.h>
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include "lib/stringinfo.h"

#include "plexaridb.h"   /* get_current_graph_id() for scoping reads */
#include "graphview.h"   /* GraphView: whole-graph reads from the store */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_graph_complement);
PG_FUNCTION_INFO_V1(pdb_complement_edge_count);
PG_FUNCTION_INFO_V1(pdb_is_self_complementary);

typedef struct GCEdge {
    int64 from_id;
    int64 to_id;
} GCEdge;

typedef struct GCState {
    GCEdge *edges;
    int32 count;
} GCState;

/*
 * pdb_graph_complement
 *
 * Return edges of the complement graph (edges that don't exist in the original).
 * Only considers pairs of existing nodes in pdb_nodes.
 *
 * Returns:
 *   SET OF (from_node BIGINT, to_node BIGINT)
 */
Datum
pdb_graph_complement(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        MemoryContext caller_ctx;
        TupleDesc tupdesc;
        int64 *node_ids;
        int32 node_count;
        bool *adj_matrix;
        GCEdge *result_edges;
        int32 result_count = 0;
        int32 result_cap = 128;
        int i, j, ret;
        GCState *state;
        StringInfoData q_nodes;
        StringInfoData q_edges;
        int gid = get_current_graph_id();

        funcctx = SRF_FIRSTCALL_INIT();
        caller_ctx = CurrentMemoryContext;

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

                node_count = all_n;
                if (node_count <= 1) {
                    pfree(all_nodes);
                    funcctx->max_calls = 0;
                    SRF_RETURN_DONE(funcctx);
                }

                node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
                memcpy(node_ids, all_nodes, node_count * sizeof(int64));
                pfree(all_nodes);
                adj_matrix = (bool *) pdb_dense_alloc(caller_ctx, node_count, sizeof(bool), true, "pdb_graph_complement");

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = 2 * sizeof(int64);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("complement_id_to_index", node_count, &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < node_count; i++)
                {
                    int64 *ent = (int64 *) hash_search(id_to_index, &node_ids[i],
                                                       HASH_ENTER, &found);
                    if (!found) ent[1] = i;
                }

                for (i = 0; i < node_count; i++)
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
                            adj_matrix[i * node_count + idx] = true;
                            adj_matrix[idx * node_count + i] = true;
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

        initStringInfo(&q_nodes);
        appendStringInfoString(&q_nodes,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&q_nodes, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&q_nodes,
            "ORDER BY n.node_id");
        ret = SPI_execute(q_nodes.data, true, 0);
        pfree(q_nodes.data);
        if (ret != SPI_OK_SELECT)
            elog(ERROR, "Failed to fetch nodes");

        node_count = SPI_processed;
        if (node_count <= 1) {
            SPI_finish();
            funcctx->max_calls = 0;
            SRF_RETURN_DONE(funcctx);
        }

        node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < node_count; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
        }

        /* Build adjacency matrix */
        adj_matrix = (bool *) pdb_dense_alloc(caller_ctx, node_count, sizeof(bool), true, "pdb_graph_complement");

        initStringInfo(&q_edges);
        appendStringInfoString(&q_edges,
            "SELECT e.from_node, e.to_node "
            "FROM pdb_edges e ");
        pdb_scope_join(&q_edges, "e", PDB_SCOPE_EDGE, gid);
        ret = SPI_execute(q_edges.data, true, 0);
        pfree(q_edges.data);

        if (ret == SPI_OK_SELECT) {
            for (i = 0; i < (int) SPI_processed; i++) {
                bool isnull;
                HeapTuple tuple = SPI_tuptable->vals[i];
                int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
                int64 to_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
                int32 from_idx = -1, to_idx = -1;
                CHECK_FOR_INTERRUPTS();

                for (j = 0; j < node_count; j++) {
                    if (node_ids[j] == from_id) from_idx = j;
                    if (node_ids[j] == to_id) to_idx = j;
                }

                if (from_idx >= 0 && to_idx >= 0) {
                    adj_matrix[from_idx * node_count + to_idx] = true;
                    adj_matrix[to_idx * node_count + from_idx] = true;
                }
            }
        }

        SPI_finish();
        } /* end !used_csr */

        /* Collect complement edges (undirected: i < j only) */
        result_edges = (GCEdge *) palloc_extended(result_cap * sizeof(GCEdge), MCXT_ALLOC_HUGE);

        for (i = 0; i < node_count; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = i + 1; j < node_count; j++) {
                if (!adj_matrix[i * node_count + j]) {
                    if (result_count >= result_cap) {
                        if (result_cap > INT_MAX / 2)
                            ereport(ERROR,
                                    (errcode(ERRCODE_PROGRAM_LIMIT_EXCEEDED),
                                     errmsg("graph complement result set too large")));
                        result_cap *= 2;
                        result_edges = (GCEdge *) repalloc_huge(result_edges, result_cap * sizeof(GCEdge));
                    }
                    result_edges[result_count].from_id = node_ids[i];
                    result_edges[result_count].to_id = node_ids[j];
                    result_count++;
                }
            }
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = (GCState *) palloc(sizeof(GCState));
        state->count = result_count;
        state->edges = (GCEdge *) palloc_extended(Max(result_count, 1) * sizeof(GCEdge), MCXT_ALLOC_HUGE);
        if (result_count > 0)
            memcpy(state->edges, result_edges, result_count * sizeof(GCEdge));

        tupdesc = CreateTemplateTupleDesc(2);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "from_node", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "to_node", INT8OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->user_fctx = state;
        funcctx->max_calls = result_count;

        MemoryContextSwitchTo(oldcontext);

        pfree(result_edges);
        pfree(adj_matrix);
        pfree(node_ids);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        GCState *state = (GCState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int64GetDatum(state->edges[idx].from_id);
        values[1] = Int64GetDatum(state->edges[idx].to_id);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_complement_edge_count
 *
 * Return the number of edges in the complement graph.
 * complement_edges = n*(n-1)/2 - original_undirected_edges
 *
 * Returns:
 *   INTEGER
 */
Datum
pdb_complement_edge_count(PG_FUNCTION_ARGS)
{
    MemoryContext caller_ctx;
    int32 node_count;
    int64 *node_ids;
    bool *adj_matrix;
    int32 original_edges = 0;
    int32 max_edges, complement_edges;
    int i, j, ret;
    StringInfoData q_nodes;
    StringInfoData q_edges;
    int gid = get_current_graph_id();

    caller_ctx = CurrentMemoryContext;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    initStringInfo(&q_nodes);
    appendStringInfoString(&q_nodes,
        "SELECT n.node_id FROM pdb_nodes n ");
    pdb_scope_join(&q_nodes, "n", PDB_SCOPE_NODE, gid);
    appendStringInfoString(&q_nodes,
        "ORDER BY n.node_id");
    ret = SPI_execute(q_nodes.data, true, 0);
    pfree(q_nodes.data);
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "Failed to fetch nodes");

    node_count = SPI_processed;
    if (node_count <= 1) {
        SPI_finish();
        PG_RETURN_INT32(0);
    }

    node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
    }

    adj_matrix = (bool *) pdb_dense_alloc(caller_ctx, node_count, sizeof(bool), true, "pdb_complement_edge_count");

    initStringInfo(&q_edges);
    appendStringInfoString(&q_edges,
        "SELECT e.from_node, e.to_node "
        "FROM pdb_edges e ");
    pdb_scope_join(&q_edges, "e", PDB_SCOPE_EDGE, gid);
    ret = SPI_execute(q_edges.data, true, 0);
    pfree(q_edges.data);

    if (ret == SPI_OK_SELECT) {
        for (i = 0; i < (int) SPI_processed; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            int64 to_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
            int32 from_idx = -1, to_idx = -1;
            CHECK_FOR_INTERRUPTS();

            for (j = 0; j < node_count; j++) {
                if (node_ids[j] == from_id) from_idx = j;
                if (node_ids[j] == to_id) to_idx = j;
            }

            if (from_idx >= 0 && to_idx >= 0 && from_idx != to_idx) {
                adj_matrix[from_idx * node_count + to_idx] = true;
                adj_matrix[to_idx * node_count + from_idx] = true;
            }
        }
    }

    SPI_finish();

    /* Count unique undirected edges */
    for (i = 0; i < node_count; i++) {
        CHECK_FOR_INTERRUPTS();
        for (j = i + 1; j < node_count; j++)
            if (adj_matrix[i * node_count + j])
                original_edges++;
    }

    max_edges = node_count * (node_count - 1) / 2;
    complement_edges = max_edges - original_edges;

    pfree(adj_matrix);
    pfree(node_ids);

    PG_RETURN_INT32(complement_edges);
}

/*
 * pdb_is_self_complementary
 *
 * Check if a graph is isomorphic to its complement.
 * Uses a simple edge count heuristic (necessary but not sufficient condition):
 * n*(n-1)/2 must be even, and graph must have exactly n*(n-1)/4 edges.
 *
 * Returns:
 *   BOOLEAN - true if graph MIGHT be self-complementary (edge count matches)
 */
Datum
pdb_is_self_complementary(PG_FUNCTION_ARGS)
{
    MemoryContext caller_ctx;
    int32 node_count;
    int64 *node_ids;
    bool *adj_matrix;
    int32 original_edges = 0;
    int32 max_edges;
    int i, j, ret;
    StringInfoData q_nodes;
    StringInfoData q_edges;
    int gid = get_current_graph_id();

    caller_ctx = CurrentMemoryContext;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    initStringInfo(&q_nodes);
    appendStringInfoString(&q_nodes,
        "SELECT n.node_id FROM pdb_nodes n ");
    pdb_scope_join(&q_nodes, "n", PDB_SCOPE_NODE, gid);
    appendStringInfoString(&q_nodes,
        "ORDER BY n.node_id");
    ret = SPI_execute(q_nodes.data, true, 0);
    pfree(q_nodes.data);
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "Failed to fetch nodes");

    node_count = SPI_processed;
    if (node_count <= 1) {
        SPI_finish();
        PG_RETURN_BOOL(true); /* trivially self-complementary */
    }

    max_edges = node_count * (node_count - 1) / 2;

    /* Necessary condition: max_edges must be even */
    if (max_edges % 2 != 0) {
        SPI_finish();
        PG_RETURN_BOOL(false);
    }

    node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
    }

    adj_matrix = (bool *) pdb_dense_alloc(caller_ctx, node_count, sizeof(bool), true, "pdb_is_self_complementary");

    initStringInfo(&q_edges);
    appendStringInfoString(&q_edges,
        "SELECT e.from_node, e.to_node "
        "FROM pdb_edges e ");
    pdb_scope_join(&q_edges, "e", PDB_SCOPE_EDGE, gid);
    ret = SPI_execute(q_edges.data, true, 0);
    pfree(q_edges.data);

    if (ret == SPI_OK_SELECT) {
        for (i = 0; i < (int) SPI_processed; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
            int64 to_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
            int32 from_idx = -1, to_idx = -1;
            CHECK_FOR_INTERRUPTS();

            for (j = 0; j < node_count; j++) {
                if (node_ids[j] == from_id) from_idx = j;
                if (node_ids[j] == to_id) to_idx = j;
            }

            if (from_idx >= 0 && to_idx >= 0 && from_idx != to_idx) {
                adj_matrix[from_idx * node_count + to_idx] = true;
                adj_matrix[to_idx * node_count + from_idx] = true;
            }
        }
    }

    SPI_finish();

    for (i = 0; i < node_count; i++) {
        CHECK_FOR_INTERRUPTS();
        for (j = i + 1; j < node_count; j++)
            if (adj_matrix[i * node_count + j])
                original_edges++;
    }

    pfree(adj_matrix);
    pfree(node_ids);

    /* Self-complementary requires exactly half the max edges */
    PG_RETURN_BOOL(original_edges == max_edges / 2);
}
