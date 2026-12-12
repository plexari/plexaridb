/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Isomorphism (Approximate)
 * ================================
 * Structural invariants for comparing graphs up to isomorphism.  Two
 * graphs with different invariants are not isomorphic; equal invariants
 * do not prove that they are.  This is not a complete isomorphism test
 * (which is GI-complete).
 *
 * Provides:
 * - Graph hash: one value combining the node count, edge count, sorted
 *   degree sequence and triangle count
 * - Weisfeiler-Leman labels: per-node color refinement labels, whose
 *   multisets can be compared between graphs
 *
 * Use Cases:
 * - Pattern detection in networks
 * - Duplicate graph detection
 * - Motif matching
 *
 * References:
 * - McKay & Piperno (2014): "Practical graph isomorphism, II" (nauty)
 * - Weisfeiler-Leman (1968): color refinement approach
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "lib/stringinfo.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */
#include <string.h>

PG_FUNCTION_INFO_V1(pdb_graph_hash);
PG_FUNCTION_INFO_V1(pdb_weisfeiler_leman);

/*
 * pdb_graph_hash
 *
 * Compute a structural hash of the graph using degree sequence,
 * triangle count, and edge count. Useful for quick isomorphism rejection.
 *
 * Returns BIGINT hash value. Equal hashes = possibly isomorphic.
 * Different hashes = definitely not isomorphic.
 */
Datum
pdb_graph_hash(PG_FUNCTION_ARGS)
{
    MemoryContext caller_ctx = CurrentMemoryContext;
    int i, j;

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
        int _ret = SPI_execute(_nq.data, true, 0);
        pfree(_nq.data);
        if (_ret != SPI_OK_SELECT)
            elog(ERROR, "graph_hash: failed to load nodes");
    }

    int n = SPI_processed;
    if (n == 0) {
        SPI_finish();
        PG_RETURN_INT64(0);
    }

    int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
    int32 *degrees = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    for (i = 0; i < n; i++) {
        bool isnull;
        node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
    }

    bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_graph_hash");

    {
        int _gid = get_current_graph_id();
        StringInfoData _eq;
        initStringInfo(&_eq);
        appendStringInfoString(&_eq,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&_eq, "e", PDB_SCOPE_EDGE, _gid);
        int _ret = SPI_execute(_eq.data, true, 0);
        pfree(_eq.data);
        if (_ret != SPI_OK_SELECT)
            elog(ERROR, "graph_hash: failed to load edges");
    }

    int num_edges = SPI_processed;
    int undirected = 0;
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
            degrees[fi]++;
            degrees[ti]++;
            undirected++;
        }
    }

    SPI_finish();

    /* Sort degree sequence */
    for (i = 1; i < n; i++) {
        int32 key = degrees[i];
        CHECK_FOR_INTERRUPTS();
        j = i - 1;
        while (j >= 0 && degrees[j] > key) {
            degrees[j + 1] = degrees[j];
            j--;
        }
        degrees[j + 1] = key;
    }

    /* Count triangles */
    int64 triangles = 0;
    for (i = 0; i < n; i++) {
        for (j = i + 1; j < n; j++) {
            CHECK_FOR_INTERRUPTS();
            if (!adj[i * n + j]) continue;
            int k;
            for (k = j + 1; k < n; k++) {
                if (adj[i * n + k] && adj[j * n + k])
                    triangles++;
            }
        }
    }

    /* Compute hash: combine node count, edge count, degree sequence, triangles */
    int64 hash = (int64)n * 1000003 + undirected * 999983 + triangles * 999979;

    /* Mix in sorted degree sequence */
    for (i = 0; i < n; i++) {
        hash = hash * 31 + degrees[i];
    }

    PG_RETURN_INT64(hash);
}

/*
 * pdb_weisfeiler_leman
 *
 * Compute Weisfeiler-Leman (color refinement) labels for each node.
 * Two graphs are possibly isomorphic only if they produce the same
 * multiset of WL labels.
 *
 * Parameters:
 *   iterations: number of refinement rounds (default: 3)
 *
 * Returns (node_id, wl_label) where wl_label encodes the local structure.
 */
Datum
pdb_weisfeiler_leman(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  *node_ids;
        int64  *labels;
        int     count;
        int     call_idx;
    } WLState;

    WLState *state;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int iterations = PG_NARGS() > 0 ? PG_GETARG_INT32(0) : 3;

        funcctx = SRF_FIRSTCALL_INIT();

        if (iterations < 1) iterations = 1;
        if (iterations > 10) iterations = 10;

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
            int _ret = SPI_execute(_nq.data, true, 0);
            pfree(_nq.data);
            if (_ret != SPI_OK_SELECT)
                elog(ERROR, "wl: failed to load nodes");
        }

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        int i;
        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        /* Build adjacency */
        bool *adj_mat = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_weisfeiler_leman");
        int32 *degrees_arr = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        {
            int _gid = get_current_graph_id();
            StringInfoData _eq;
            initStringInfo(&_eq);
            appendStringInfoString(&_eq,
                "SELECT e.from_node, e.to_node FROM pdb_edges e ");
            pdb_scope_join(&_eq, "e", PDB_SCOPE_EDGE, _gid);
            int _ret = SPI_execute(_eq.data, true, 0);
            pfree(_eq.data);
            if (_ret != SPI_OK_SELECT)
                elog(ERROR, "wl: failed to load edges");
        }

        int num_edges = SPI_processed;
        for (i = 0; i < num_edges; i++) {
            bool isnull;
            int64 fn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
            int64 tn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 2, &isnull));
            int fi = -1, ti = -1;
            int j;
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) {
                if (node_ids[j] == fn) fi = j;
                if (node_ids[j] == tn) ti = j;
                if (fi >= 0 && ti >= 0) break;
            }
            if (fi >= 0 && ti >= 0 && !adj_mat[fi * n + ti]) {
                adj_mat[fi * n + ti] = true;
                adj_mat[ti * n + fi] = true;
                degrees_arr[fi]++;
                degrees_arr[ti]++;
            }
        }

        SPI_finish();

        /* Initialize labels with degree */
        int64 *cur_labels = palloc_extended(n * sizeof(int64), MCXT_ALLOC_HUGE);
        int64 *new_labels = palloc_extended(n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++)
            cur_labels[i] = degrees_arr[i];

        /* Iterative refinement */
        int iter;
        for (iter = 0; iter < iterations; iter++) {
            for (i = 0; i < n; i++) {
                /* Collect sorted neighbor labels */
                int64 *neighbor_labels = palloc_extended(degrees_arr[i] * sizeof(int64), MCXT_ALLOC_HUGE);
                int nc = 0;
                int j;
                for (j = 0; j < n; j++) {
                    if (adj_mat[i * n + j])
                        neighbor_labels[nc++] = cur_labels[j];
                }

                /* Sort neighbor labels */
                int a, b;
                for (a = 1; a < nc; a++) {
                    int64 key = neighbor_labels[a];
                    CHECK_FOR_INTERRUPTS();
                    b = a - 1;
                    while (b >= 0 && neighbor_labels[b] > key) {
                        neighbor_labels[b + 1] = neighbor_labels[b];
                        b--;
                    }
                    neighbor_labels[b + 1] = key;
                }

                /* Hash: combine current label with sorted neighbor labels */
                int64 hash = cur_labels[i] * 1000003;
                for (j = 0; j < nc; j++)
                    hash = hash * 31 + neighbor_labels[j];

                new_labels[i] = hash;
                pfree(neighbor_labels);
            }

            memcpy(cur_labels, new_labels, n * sizeof(int64));
            CHECK_FOR_INTERRUPTS();
        }

        /* Store results */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = palloc(sizeof(WLState));
        state->node_ids = palloc_extended(n * sizeof(int64), MCXT_ALLOC_HUGE);
        state->labels = palloc_extended(n * sizeof(int64), MCXT_ALLOC_HUGE);
        state->count = n;
        state->call_idx = 0;

        memcpy(state->node_ids, node_ids, n * sizeof(int64));
        memcpy(state->labels, cur_labels, n * sizeof(int64));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = state;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    state = (WLState *) funcctx->user_fctx;

    if (state->call_idx < state->count) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        int idx = state->call_idx++;

        values[0] = Int64GetDatum(state->node_ids[idx]);
        values[1] = Int64GetDatum(state->labels[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
