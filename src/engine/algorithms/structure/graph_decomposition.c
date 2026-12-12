/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Decomposition
 * ===================
 * Decompose graphs into simpler structural components.
 *
 * Provides:
 * - Tree decomposition: decompose graph into a tree of bags (treewidth)
 * - Modular decomposition: group nodes with identical neighbors (twins)
 *
 * Tree decomposition is fundamental for fixed-parameter tractable algorithms.
 * Modular decomposition reveals hierarchical structure.
 *
 * Use Cases:
 * - Exact algorithms on bounded-treewidth graphs
 * - Understanding hierarchical graph structure
 * - Graph classification and comparison
 *
 * References:
 * - Robertson & Seymour (1986): "Graph minors. II."
 * - Gallai (1967): "Transitiv orientierbare Graphen"
 * - Bodlaender (1996): "A linear time algorithm for finding tree-decompositions"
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
#include <math.h>
#include <string.h>

PG_FUNCTION_INFO_V1(pdb_tree_decomposition);
PG_FUNCTION_INFO_V1(pdb_modular_decomposition);

typedef struct {
    int32  bag_id;
    int32  parent_bag;
    int64  node_id;
} TreeDecompEntry;

typedef struct {
    TreeDecompEntry *entries;
    int count;
    int call_idx;
} TreeDecompState;

/*
 * pdb_tree_decomposition
 *
 * Compute a tree decomposition using a greedy elimination ordering.
 * Uses minimum-degree heuristic for elimination order.
 *
 * Returns (bag_id, parent_bag, node_id) where each bag contains
 * a set of nodes: the node eliminated at that step and its neighbours not
 * yet eliminated.  A bag's parent is the bag of the first of those
 * neighbours to be eliminated; a bag with none is a root, parent_bag 0.
 *
 * The width of the decomposition = max bag size - 1.
 */
Datum
pdb_tree_decomposition(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;
    TreeDecompState *tdstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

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
                elog(ERROR, "tree_decomp: failed to load nodes");
        }

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_tree_decomposition");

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
                elog(ERROR, "tree_decomp: failed to load edges");
        }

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
            if (fi >= 0 && ti >= 0) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
            }
        }

        SPI_finish();

        /* Greedy elimination ordering (minimum degree) */
        bool *eliminated = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int *elim_order = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int **bags = palloc_extended(n * sizeof(int *), MCXT_ALLOC_HUGE);
        int *bag_sizes = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int *bag_parent = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);

        /* Work on a copy of adj that is modified during elimination */
        bool *wadj = pdb_dense_alloc(CurrentMemoryContext, n, sizeof(bool), false, "pdb_tree_decomposition");
        memcpy(wadj, adj, pdb_dense_bytes(n, sizeof(bool), "pdb_tree_decomposition"));

        for (i = 0; i < n; i++) {
            /* Find minimum degree non-eliminated vertex */
            int min_deg = n + 1, min_v = -1;
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) {
                int deg;
                int k;
                CHECK_FOR_INTERRUPTS();

                if (eliminated[j]) continue;
                deg = 0;
                for (k = 0; k < n; k++) {
                    if (!eliminated[k] && wadj[j * n + k]) deg++;
                }
                if (deg < min_deg) {
                    min_deg = deg;
                    min_v = j;
                }
            }

            if (min_v < 0) break;

            elim_order[i] = min_v;

            /* Create bag: min_v + its remaining neighbors */
            int *nbrs = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
            int nbr_count = 0;
            for (j = 0; j < n; j++) {
                if (!eliminated[j] && wadj[min_v * n + j])
                    nbrs[nbr_count++] = j;
            }

            bags[i] = palloc_extended((nbr_count + 1) * sizeof(int), MCXT_ALLOC_HUGE);
            bags[i][0] = min_v;
            for (j = 0; j < nbr_count; j++)
                bags[i][j + 1] = nbrs[j];
            bag_sizes[i] = nbr_count + 1;

            /* Connect neighbors (fill-in edges) */
            {
                int a, b;
                for (a = 0; a < nbr_count; a++) {
                    CHECK_FOR_INTERRUPTS();
                    for (b = a + 1; b < nbr_count; b++) {
                        wadj[nbrs[a] * n + nbrs[b]] = true;
                        wadj[nbrs[b] * n + nbrs[a]] = true;
                    }
                }
            }

            eliminated[min_v] = true;
            pfree(nbrs);
        }

        /*
         * Each bag's parent is the bag of its neighbour eliminated first
         * after it.  The fill-in edges make the bag's other neighbours
         * neighbours of that one, so they appear in the parent's bag too,
         * and every node's bags form a connected subtree: a tree
         * decomposition.  A bag with no neighbour is a root.
         */
        {
            int *elim_pos = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
            int k;

            for (i = 0; i < n; i++)
                elim_pos[elim_order[i]] = i;
            for (i = 0; i < n; i++) {
                int first = n;

                CHECK_FOR_INTERRUPTS();
                for (k = 1; k < bag_sizes[i]; k++)
                    first = Min(first, elim_pos[bags[i][k]]);
                bag_parent[i] = (first < n) ? first : -1;
            }
            pfree(elim_pos);
        }

        /* Count total entries */
        int total_entries = 0;
        for (i = 0; i < n; i++)
            total_entries += bag_sizes[i];

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        tdstate = palloc(sizeof(TreeDecompState));
        tdstate->entries = palloc_extended(total_entries * sizeof(TreeDecompEntry), MCXT_ALLOC_HUGE);
        tdstate->count = total_entries;
        tdstate->call_idx = 0;

        int entry_idx = 0;
        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < bag_sizes[i]; j++) {
                tdstate->entries[entry_idx].bag_id = i + 1;
                tdstate->entries[entry_idx].parent_bag = (bag_parent[i] >= 0) ? bag_parent[i] + 1 : 0;
                tdstate->entries[entry_idx].node_id = node_ids[bags[i][j]];
                entry_idx++;
            }
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = tdstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    tdstate = (TreeDecompState *) funcctx->user_fctx;

    if (tdstate->call_idx < tdstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = tdstate->call_idx++;

        values[0] = Int32GetDatum(tdstate->entries[idx].bag_id);
        values[1] = Int32GetDatum(tdstate->entries[idx].parent_bag);
        values[2] = Int64GetDatum(tdstate->entries[idx].node_id);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_modular_decomposition
 *
 * Identify modules in the graph: sets of vertices with identical
 * neighborhoods outside the set.
 *
 * Uses a simple O(n³) approach: each node not yet placed starts a module,
 * and every later unplaced node with the same neighbor set as it
 * (ignoring the edge between the two) joins that module.  The result groups
 * twins; it is not the full modular decomposition tree.
 *
 * Returns (node_id, module_id) pairs.
 */
Datum
pdb_modular_decomposition(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64 *node_ids;
        int32 *module_ids;
        int count;
        int call_idx;
    } ModState;

    ModState *mstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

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
                elog(ERROR, "modular_decomp: failed to load nodes");
        }

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_modular_decomposition");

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
                elog(ERROR, "modular_decomp: failed to load edges");
        }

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
            if (fi >= 0 && ti >= 0) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
            }
        }

        SPI_finish();

        /* Assign modules: nodes with identical neighbor sets (excluding each other) */
        int32 *modules = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE);
        int next_module = 1;

        for (i = 0; i < n; i++)
            modules[i] = 0;

        for (i = 0; i < n; i++) {
            if (modules[i] != 0) continue;
            modules[i] = next_module;
            CHECK_FOR_INTERRUPTS();

            for (j = i + 1; j < n; j++) {
                int k;
                bool same;
                CHECK_FOR_INTERRUPTS();

                if (modules[j] != 0) continue;

                /* Check if i and j have identical neighborhoods (excluding each other) */
                same = true;
                for (k = 0; k < n; k++) {
                    if (k == i || k == j) continue;
                    if (adj[i * n + k] != adj[j * n + k]) {
                        same = false;
                        break;
                    }
                }
                if (same)
                    modules[j] = next_module;
            }
            next_module++;
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        mstate = palloc(sizeof(ModState));
        mstate->node_ids = palloc_extended(n * sizeof(int64), MCXT_ALLOC_HUGE);
        mstate->module_ids = palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE);
        mstate->count = n;
        mstate->call_idx = 0;
        memcpy(mstate->node_ids, node_ids, n * sizeof(int64));
        memcpy(mstate->module_ids, modules, n * sizeof(int32));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = mstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    mstate = (ModState *) funcctx->user_fctx;

    if (mstate->call_idx < mstate->count) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        int idx = mstate->call_idx++;

        values[0] = Int64GetDatum(mstate->node_ids[idx]);
        values[1] = Int32GetDatum(mstate->module_ids[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
