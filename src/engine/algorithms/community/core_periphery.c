/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Core-Periphery Detection
 * =========================
 * Identify core and periphery structure in networks.
 *
 * Core-periphery structure consists of:
 * - Core: densely connected set of nodes
 * - Periphery: loosely connected nodes attached to the core
 *
 * Algorithm: Iterative degree-based classification (Borgatti & Everett, 2000).
 * 1. Rank nodes by degree (high degree = core candidate)
 * 2. Use threshold to partition into core/periphery
 * 3. Optimize by maximizing correlation with ideal core-periphery structure
 *
 * Also provides:
 * - Core quality: density of core vs density of periphery
 * - Coreness score: continuous measure of how "core" each node is
 *
 * Use Cases:
 * - Identifying influential core members in organizations
 * - Understanding Internet topology (core routers vs edge)
 * - Financial network analysis (major banks vs peripheral firms)
 *
 * References:
 * - Borgatti & Everett (2000): "Models of core/periphery structures"
 * - Rombach et al. (2014): "Core-periphery structure in networks"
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

PG_FUNCTION_INFO_V1(pdb_core_periphery);
PG_FUNCTION_INFO_V1(pdb_core_periphery_quality);

typedef struct {
    int64  *node_ids;
    int32  *is_core;       /* 1=core, 0=periphery */
    float8 *coreness;      /* continuous score */
    int     count;
    int     call_idx;
} CorePeripheryState;

/*
 * Compute core-periphery fitness for a given partition.
 * Ideal: core-core edges = 1, core-periphery edges = 1, periphery-periphery = 0.
 * Fitness = correlation between actual adjacency and ideal pattern.
 */
static float8
cp_fitness(bool *adj, int n, bool *is_core)
{
    int64 cc_edges = 0, cc_possible = 0;
    int64 pp_edges = 0, pp_possible = 0;
    int i, j;

    for (i = 0; i < n; i++) {
        CHECK_FOR_INTERRUPTS();
        for (j = i + 1; j < n; j++) {
            bool edge = adj[i * n + j];
            if (is_core[i] && is_core[j]) {
                cc_possible++;
                if (edge) cc_edges++;
            } else if (!is_core[i] && !is_core[j]) {
                pp_possible++;
                if (edge) pp_edges++;
            } else {
                /* core-periphery pair: counted but not used in fitness */
            }
        }
    }

    /* Fitness: maximize core density and core-periphery density,
     * minimize periphery density */
    float8 cc_density = (cc_possible > 0) ? (float8)cc_edges / cc_possible : 0;
    float8 pp_density = (pp_possible > 0) ? (float8)pp_edges / pp_possible : 0;

    return cc_density - pp_density;
}

/*
 * pdb_core_periphery
 *
 * Classify nodes as core or periphery using degree-based optimization.
 * Returns (node_id, is_core, coreness)
 */
Datum
pdb_core_periphery(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    FuncCallContext *funcctx;
    CorePeripheryState *state;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;

        funcctx = SRF_FIRSTCALL_INIT();

        int n = 0;
        int64 *node_ids = NULL;
        bool *adj = NULL;
        int32 *degree = NULL;
        int i;
        bool used_csr = false;

        /* Read the graph from the store when graphview_default() offers a
         * view; otherwise the SQL path below reads it through SPI. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("core_periphery", reads, lengthof(reads));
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
                adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_core_periphery");
                degree = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = 2 * sizeof(int64);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("cp_id_to_index", n, &hash_ctl,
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
                                degree[i]++;
                                degree[idx]++;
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

        if (used_csr && n == 0) {
            oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
            state = palloc0(sizeof(CorePeripheryState));
            state->count = 0;
            state->call_idx = 0;
            if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
                elog(ERROR, "return type must be a row type");
            funcctx->tuple_desc = BlessTupleDesc(tupdesc);
            funcctx->user_fctx = state;
            MemoryContextSwitchTo(oldcontext);
            SRF_RETURN_DONE(funcctx);
        }

        if (!used_csr) {
        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        int gid = get_current_graph_id();
        StringInfoData q;

        /* Load nodes */
        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT n.node_id FROM pdb_nodes n ");
        pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
        appendStringInfoString(&q,
            "ORDER BY n.node_id");
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "core_periphery: failed to load nodes");
        pfree(q.data);

        n = SPI_processed;
        if (n == 0) {
            SPI_finish();
            oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
            state = palloc0(sizeof(CorePeripheryState));
            state->count = 0;
            state->call_idx = 0;
            if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
                elog(ERROR, "return type must be a row type");
            funcctx->tuple_desc = BlessTupleDesc(tupdesc);
            funcctx->user_fctx = state;
            MemoryContextSwitchTo(oldcontext);
            SRF_RETURN_DONE(funcctx);
        }

        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        /* Build adjacency matrix and compute degrees */
        adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_core_periphery");
        degree = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "core_periphery: failed to load edges");
        pfree(q.data);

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
            if (fi >= 0 && ti >= 0 && !adj[fi * n + ti]) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
                degree[fi]++;
                degree[ti]++;
            }
        }

        SPI_finish();
        } /* end !used_csr */

        /* Sort nodes by degree descending to get ranking */
        int *rank_order = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) rank_order[i] = i;

        /* Insertion sort by degree descending */
        int j;
        for (i = 1; i < n; i++) {
            int key = rank_order[i];
            CHECK_FOR_INTERRUPTS();
            j = i - 1;
            while (j >= 0 && degree[rank_order[j]] < degree[key]) {
                rank_order[j + 1] = rank_order[j];
                j--;
            }
            rank_order[j + 1] = key;
        }

        /* Find optimal split by trying each threshold */
        bool *is_core = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE);
        bool *best_core = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE);
        float8 best_fitness = -2.0;

        for (int k = 1; k < n; k++) {
            memset(is_core, 0, n * sizeof(bool));
            for (i = 0; i < k; i++)
                is_core[rank_order[i]] = true;

            float8 fitness = cp_fitness(adj, n, is_core);
            if (fitness > best_fitness) {
                best_fitness = fitness;
                memcpy(best_core, is_core, n * sizeof(bool));
            }

            if (k % 100 == 0) CHECK_FOR_INTERRUPTS();
        }

        /* Compute coreness score: normalized rank (1.0 = most core) */
        float8 *coreness = palloc_extended(n * sizeof(float8), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            /* Find rank of node i */
            int r;
            CHECK_FOR_INTERRUPTS();
            for (r = 0; r < n; r++) {
                if (rank_order[r] == i) break;
            }
            coreness[i] = 1.0 - (float8)r / (n - 1);
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = palloc(sizeof(CorePeripheryState));
        state->node_ids = palloc_extended(n * sizeof(int64), MCXT_ALLOC_HUGE);
        state->is_core = palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE);
        state->coreness = palloc_extended(n * sizeof(float8), MCXT_ALLOC_HUGE);
        state->count = n;
        state->call_idx = 0;

        for (i = 0; i < n; i++) {
            state->node_ids[i] = node_ids[i];
            state->is_core[i] = best_core[i] ? 1 : 0;
            state->coreness[i] = coreness[i];
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = state;

        MemoryContextSwitchTo(oldcontext);

        pfree(rank_order);
        pfree(is_core);
        pfree(best_core);
        pfree(coreness);
    }

    funcctx = SRF_PERCALL_SETUP();
    state = (CorePeripheryState *) funcctx->user_fctx;

    if (state->call_idx < state->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = state->call_idx++;

        values[0] = Int64GetDatum(state->node_ids[idx]);
        values[1] = Int32GetDatum(state->is_core[idx]);
        values[2] = Float8GetDatum(state->coreness[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_core_periphery_quality
 *
 * Compute quality metrics for the core-periphery structure:
 * - core_density: density of edges within core
 * - periphery_density: density of edges within periphery
 * - core_size: number of core nodes
 * - fitness: core_density - periphery_density
 */
Datum
pdb_core_periphery_quality(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        char   *metric;
        float8  value;
    } QualEntry;
    typedef struct {
        QualEntry *entries;
        int count;
        int call_idx;
    } QualState;

    QualState *qstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;

        funcctx = SRF_FIRSTCALL_INIT();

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
            elog(ERROR, "core_periphery_quality: failed to load nodes");
        pfree(q.data);

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        int i;
        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj_mat = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_core_periphery_quality");
        int32 *deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "core_periphery_quality: failed to load edges");
        pfree(q.data);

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
                deg[fi]++;
                deg[ti]++;
            }
        }

        SPI_finish();

        /* Find optimal partition */
        int *rank_order = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) rank_order[i] = i;
        int j;
        for (i = 1; i < n; i++) {
            int key = rank_order[i];
            CHECK_FOR_INTERRUPTS();
            j = i - 1;
            while (j >= 0 && deg[rank_order[j]] < deg[key]) {
                rank_order[j + 1] = rank_order[j];
                j--;
            }
            rank_order[j + 1] = key;
        }

        bool *is_core = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE);
        float8 best_fitness = -2.0;
        int best_k = 1;

        for (int k = 1; k < n; k++) {
            CHECK_FOR_INTERRUPTS();
            memset(is_core, 0, n * sizeof(bool));
            for (i = 0; i < k; i++)
                is_core[rank_order[i]] = true;
            float8 fitness = cp_fitness(adj_mat, n, is_core);
            if (fitness > best_fitness) {
                best_fitness = fitness;
                best_k = k;
            }
        }

        /* Compute quality for best partition.  A graph with no node has no
         * core: the search above tried no size, so the default of one node
         * does not apply. */
        if (best_k > n)
            best_k = n;
        if (n < 2)
            best_fitness = 0.0;     /* no size was tried, so no fit was measured */
        memset(is_core, 0, n * sizeof(bool));
        for (i = 0; i < best_k; i++)
            is_core[rank_order[i]] = true;

        int64 cc_edges = 0, cc_possible = 0;
        int64 pp_edges = 0, pp_possible = 0;
        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = i + 1; j < n; j++) {
                if (is_core[i] && is_core[j]) {
                    cc_possible++;
                    if (adj_mat[i * n + j]) cc_edges++;
                } else if (!is_core[i] && !is_core[j]) {
                    pp_possible++;
                    if (adj_mat[i * n + j]) pp_edges++;
                }
            }
        }

        float8 cc_density = (cc_possible > 0) ? (float8)cc_edges / cc_possible : 0;
        float8 pp_density = (pp_possible > 0) ? (float8)pp_edges / pp_possible : 0;

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        qstate = palloc(sizeof(QualState));
        qstate->count = 4;
        qstate->call_idx = 0;
        qstate->entries = palloc(4 * sizeof(QualEntry));

        qstate->entries[0].metric = pstrdup("core_size");
        qstate->entries[0].value = (float8)best_k;
        qstate->entries[1].metric = pstrdup("core_density");
        qstate->entries[1].value = cc_density;
        qstate->entries[2].metric = pstrdup("periphery_density");
        qstate->entries[2].value = pp_density;
        qstate->entries[3].metric = pstrdup("fitness");
        qstate->entries[3].value = best_fitness;

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = qstate;

        MemoryContextSwitchTo(oldcontext);

        pfree(rank_order);
        pfree(is_core);
    }

    funcctx = SRF_PERCALL_SETUP();
    qstate = (QualState *) funcctx->user_fctx;

    if (qstate->call_idx < qstate->count) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        int idx = qstate->call_idx++;

        values[0] = CStringGetTextDatum(qstate->entries[idx].metric);
        values[1] = Float8GetDatum(qstate->entries[idx].value);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
