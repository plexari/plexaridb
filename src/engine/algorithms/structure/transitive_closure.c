/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Transitive Closure
 * ===================
 * Compute the transitive closure of a directed graph.
 *
 * The transitive closure TC(G) contains an edge (u,v) if and only if
 * there exists a directed path from u to v in G. This is useful for
 * reachability queries: "can node u reach node v?"
 *
 * Algorithm (Warshall's):
 * - Start with the adjacency matrix
 * - For each intermediate node k: if (i->k) and (k->j), add (i->j)
 * - This is a boolean variant of Floyd-Warshall
 *
 * Also provides a reachability check function.
 *
 * Complexity: O(V^3) for full closure, O(V+E) for single reachability query
 *
 * Use Cases:
 * - Dependency analysis (transitive dependencies)
 * - Access control (transitive permissions)
 * - Reachability queries in DAGs
 * - Prerequisite chain analysis
 *
 * References:
 * - Warshall (1962): "A Theorem on Boolean Matrices"
 * - Cormen et al. (2009): Introduction to Algorithms, Chapter 25.2
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/memutils.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include "lib/stringinfo.h"

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "pdb_neighbours.h"
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_transitive_closure);
PG_FUNCTION_INFO_V1(pdb_can_reach);

typedef struct TCState {
    int64 *from_ids;
    int64 *to_ids;
    int32 edge_count;
} TCState;

/*
 * pdb_transitive_closure
 *
 * Compute the transitive closure of the directed graph.
 *
 * Returns:
 *   SET OF (from_node BIGINT, to_node BIGINT)
 */
Datum
pdb_transitive_closure(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        MemoryContext caller_ctx;
        TupleDesc tupdesc;
        int64 *node_ids;
        int32 node_count;
        bool *reach; /* node_count x node_count */
        int32 tc_edge_count = 0;
        int i, j, k, ret;
        TCState *state;
        PdbIdIndex *by_id;

        funcctx = SRF_FIRSTCALL_INIT();
        caller_ctx = CurrentMemoryContext;

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        {
            int _gid = get_current_graph_id();
            StringInfoData _nq;
            initStringInfo(&_nq);
            appendStringInfoString(&_nq,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&_nq, "n", PDB_SCOPE_NODE, _gid);
            appendStringInfoString(&_nq,
                "ORDER BY n.node_id");
            ret = SPI_execute(_nq.data, true, 0);
            pfree(_nq.data);
        }
        if (ret != SPI_OK_SELECT)
            elog(ERROR, "Failed to fetch nodes");

        node_count = SPI_processed;
        if (node_count == 0) {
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

        /* Initialize reachability matrix */
        reach = (bool *) pdb_dense_alloc(caller_ctx, node_count, sizeof(bool), true, "pdb_transitive_closure");

        /* Self-reachability */
        for (i = 0; i < node_count; i++)
            reach[i * node_count + i] = true;

        by_id = pdb_id_index_build(node_ids, node_count);

        /* Load edges into matrix */
        {
            int _gid = get_current_graph_id();
            StringInfoData _eq;
            initStringInfo(&_eq);
            appendStringInfoString(&_eq,
                "SELECT e.from_node, e.to_node "
                "FROM pdb_edges e ");
            pdb_scope_join(&_eq, "e", PDB_SCOPE_EDGE, _gid);
            ret = SPI_execute(_eq.data, true, 0);
            pfree(_eq.data);
        }

        if (ret == SPI_OK_SELECT) {
            for (i = 0; i < (int) SPI_processed; i++) {
                bool isnull;
                HeapTuple tuple = SPI_tuptable->vals[i];
                int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
                int64 to_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
                int32 from_idx, to_idx;
                CHECK_FOR_INTERRUPTS();

                from_idx = pdb_id_index_find(by_id, from_id);
                to_idx = pdb_id_index_find(by_id, to_id);

                if (from_idx >= 0 && to_idx >= 0)
                    reach[from_idx * node_count + to_idx] = true;
            }
        }

        pdb_id_index_free(by_id);
        SPI_finish();

        /* Warshall's algorithm */
        for (k = 0; k < node_count; k++) {
            for (i = 0; i < node_count; i++) {
                CHECK_FOR_INTERRUPTS();
                if (reach[i * node_count + k]) {
                    for (j = 0; j < node_count; j++) {
                        if (reach[k * node_count + j])
                            reach[i * node_count + j] = true;
                    }
                }
            }
            CHECK_FOR_INTERRUPTS();
        }

        /* Count edges (excluding self-loops) */
        for (i = 0; i < node_count; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < node_count; j++) {
                if (i != j && reach[i * node_count + j])
                    tc_edge_count++;
            }
        }

        /* Store in multi_call context */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = (TCState *) palloc(sizeof(TCState));
        state->edge_count = tc_edge_count;
        state->from_ids = (int64 *) palloc_extended(Max(tc_edge_count, 1) * sizeof(int64), MCXT_ALLOC_HUGE);
        state->to_ids = (int64 *) palloc_extended(Max(tc_edge_count, 1) * sizeof(int64), MCXT_ALLOC_HUGE);

        {
            int idx = 0;
            for (i = 0; i < node_count; i++) {
                CHECK_FOR_INTERRUPTS();
                for (j = 0; j < node_count; j++) {
                    if (i != j && reach[i * node_count + j]) {
                        state->from_ids[idx] = node_ids[i];
                        state->to_ids[idx] = node_ids[j];
                        idx++;
                    }
                }
            }
        }

        tupdesc = CreateTemplateTupleDesc(2);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "from_node", INT8OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "to_node", INT8OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        funcctx->user_fctx = state;
        funcctx->max_calls = tc_edge_count;

        MemoryContextSwitchTo(oldcontext);

        pfree(reach);
        pfree(node_ids);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        TCState *state = (TCState *) funcctx->user_fctx;
        int32 idx = funcctx->call_cntr;

        values[0] = Int64GetDatum(state->from_ids[idx]);
        values[1] = Int64GetDatum(state->to_ids[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_can_reach
 *
 * Check if there is a directed path from source to target.
 * Uses BFS for efficiency (O(V+E) instead of O(V^3)).
 *
 * Parameters:
 *   source_id, target_id: source and target vertices
 *
 * Returns:
 *   BOOLEAN - true if target is reachable from source.
 */
Datum
pdb_can_reach(PG_FUNCTION_ARGS)
{
    int64 source_id = PG_GETARG_INT64(0);
    int64 target_id = PG_GETARG_INT64(1);
    int64 *node_ids;
    int32 node_count;
    int32 source_idx = -1, target_idx = -1;
    int32 *queue;
    bool *visited;
    int32 queue_start = 0, queue_end = 0;
    bool found = false;
    PdbNbrSource *src;
    PdbIdIndex *by_id;
    int i, ret;

    if (source_id == target_id)
        PG_RETURN_BOOL(true);

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    {
        int _gid = get_current_graph_id();
        StringInfoData _nq;
        initStringInfo(&_nq);
        appendStringInfoString(&_nq,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&_nq, "n", PDB_SCOPE_NODE, _gid);
        appendStringInfoString(&_nq,
            "ORDER BY n.node_id");
        ret = SPI_execute(_nq.data, true, 0);
        pfree(_nq.data);
    }
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "Failed to fetch nodes");

    node_count = SPI_processed;
    if (node_count == 0) {
        SPI_finish();
        PG_RETURN_BOOL(false);
    }

    node_ids = (int64 *) palloc_extended(node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < node_count; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
        if (node_ids[i] == source_id) source_idx = i;
        if (node_ids[i] == target_id) target_idx = i;
    }

    if (source_idx < 0 || target_idx < 0) {
        SPI_finish();
        PG_RETURN_BOOL(false);
    }

    /* BFS from source following directed edges */
    visited = (bool *) palloc_extended(node_count * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    queue = (int32 *) palloc_extended(node_count * sizeof(int32), MCXT_ALLOC_HUGE);

    /* a walk that may stop early: one keyed read per node visited */
    src = pdb_nbr_open(PDB_ADJ_OUT, false, PDB_NBR_KEYED);
    by_id = pdb_id_index_build(node_ids, node_count);

    visited[source_idx] = true;
    queue[queue_end++] = source_idx;

    while (queue_start < queue_end && !found) {
        int32 u = queue[queue_start++];
        int64 *neighbors;
        int32 neighbor_count;
        int j;

        neighbor_count = pdb_nbr_get(src, node_ids[u], &neighbors, NULL);

        for (j = 0; j < neighbor_count; j++) {
            int32 k;
            CHECK_FOR_INTERRUPTS();

            k = pdb_id_index_find(by_id, neighbors[j]);
            if (k >= 0 && !visited[k]) {
                if (k == target_idx) {
                    found = true;
                    break;
                }
                visited[k] = true;
                queue[queue_end++] = k;
            }
        }

        if (neighbors)
            pfree(neighbors);
    }

    pdb_nbr_close(src);
    pdb_id_index_free(by_id);
    SPI_finish();

    PG_RETURN_BOOL(found);
}
