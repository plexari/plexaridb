/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Chordal Graph Analysis
 * ======================
 * Test and analyze chordal graph properties.
 *
 * A graph is chordal if every cycle of length >= 4 has a chord
 * (an edge connecting two non-adjacent vertices in the cycle).
 * Chordal graphs have a perfect elimination ordering.
 *
 * Provides:
 * - Chordal test: determine if graph is chordal
 * - Perfect elimination ordering: find ordering if graph is chordal
 *
 * Chordal graphs are important because many NP-hard problems
 * (coloring, maximum clique, independent set) can be solved in
 * polynomial time on chordal graphs.
 *
 * Use Cases:
 * - Algorithm optimization (use faster algorithms on chordal graphs)
 * - Sparse matrix factorization (chordal structure = efficient Cholesky)
 * - Probabilistic graphical models (junction tree construction)
 *
 * References:
 * - Rose et al. (1976): "Algorithmic Aspects of Vertex Elimination on Graphs"
 * - Fulkerson & Gross (1965): "Incidence matrices and interval graphs"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/hsearch.h"
#include "lib/stringinfo.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */
#include <string.h>

PG_FUNCTION_INFO_V1(pdb_is_chordal);
PG_FUNCTION_INFO_V1(pdb_perfect_elimination_ordering);

/*
 * pdb_is_chordal
 *
 * Test whether the graph is chordal using the Maximum Cardinality Search
 * (MCS) algorithm. A graph is chordal iff MCS produces a perfect
 * elimination ordering.
 *
 * Returns (is_chordal, num_nodes, num_edges, max_clique_size).
 */
Datum
pdb_is_chordal(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    TupleDesc tupdesc;
    Datum values[4];
    bool nulls[4] = {false, false, false, false};
    HeapTuple tuple;
    MemoryContext caller_ctx = CurrentMemoryContext;
    int i, j;
    int n = 0;
    int64 *node_ids = NULL;
    bool *adj = NULL;
    int edge_count = 0;
    bool used_csr = false;

    /* Read from the store when graphview_default() says it answers
     * the caller's snapshot; otherwise read through SQL. */
    {
    GraphView *gv = graphview_default();
    /* a caller row security restricts: the masked view of what its
     * policies admit, where the store can give one */
    if (gv == NULL)
        gv = algo_view_under_row_security("is_chordal", reads, lengthof(reads));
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
            adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_is_chordal");

            memset(&hash_ctl, 0, sizeof(hash_ctl));
            hash_ctl.keysize = sizeof(int64);
            hash_ctl.entrysize = 2 * sizeof(int64);
            hash_ctl.hcxt = CurrentMemoryContext;
            id_to_index = hash_create("chordal_id_to_index", n, &hash_ctl,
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
                            edge_count++;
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
            elog(ERROR, "is_chordal: failed to load nodes");
    }

    n = SPI_processed;
    node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

    for (i = 0; i < n; i++) {
        bool isnull;
        node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
    }

    adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_is_chordal");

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
            elog(ERROR, "is_chordal: failed to load edges");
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
            edge_count++;
        }
    }

    SPI_finish();
    } /* end !used_csr */

    (void)node_ids;

    /* Maximum Cardinality Search (MCS) */
    int *order = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);   /* MCS ordering */
    int *weight = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO); /* cardinality weights */
    bool *processed = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    int max_clique = 1;

    for (i = n - 1; i >= 0; i--) {
        /* Find unprocessed vertex with maximum weight */
        int best = -1;
        CHECK_FOR_INTERRUPTS();
        int best_weight = -1;
        for (j = 0; j < n; j++) {
            if (!processed[j] && weight[j] > best_weight) {
                best_weight = weight[j];
                best = j;
            }
        }

        order[i] = best;
        processed[best] = true;

        /* Update weights of unprocessed neighbors */
        for (j = 0; j < n; j++) {
            if (!processed[j] && adj[best * n + j])
                weight[j]++;
        }
    }

    /* Verify: check if MCS ordering is a perfect elimination ordering */
    /* For each vertex v in order, its later neighbors must form a clique */
    bool is_chordal = true;
    int *pos = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE); /* position in ordering */
    for (i = 0; i < n; i++)
        pos[order[i]] = i;

    for (i = 0; i < n && is_chordal; i++) {
        int v = order[i];
        CHECK_FOR_INTERRUPTS();
        /* Collect later neighbors (those appearing after v in ordering) */
        int *later = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int later_count = 0;

        for (j = 0; j < n; j++) {
            if (adj[v * n + j] && pos[j] > i)
                later[later_count++] = j;
        }

        if (later_count + 1 > max_clique)
            max_clique = later_count + 1;

        /* Check that later neighbors form a clique */
        for (int a = 0; a < later_count && is_chordal; a++) {
            CHECK_FOR_INTERRUPTS();
            for (int b = a + 1; b < later_count; b++) {
                if (!adj[later[a] * n + later[b]]) {
                    is_chordal = false;
                    break;
                }
            }
        }

        pfree(later);
    }

    if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
        elog(ERROR, "return type must be a row type");
    tupdesc = BlessTupleDesc(tupdesc);

    values[0] = BoolGetDatum(is_chordal);
    values[1] = Int32GetDatum(n);
    values[2] = Int32GetDatum(edge_count);
    values[3] = Int32GetDatum(max_clique);

    tuple = heap_form_tuple(tupdesc, values, nulls);
    PG_RETURN_DATUM(HeapTupleGetDatum(tuple));
}

/*
 * pdb_perfect_elimination_ordering
 *
 * Compute the perfect elimination ordering using Maximum Cardinality Search.
 * If the graph is chordal, this ordering has the property that each vertex's
 * later neighbors form a clique.
 *
 * Returns (node_id, elimination_order, later_neighbors, forms_clique).
 */
Datum
pdb_perfect_elimination_ordering(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  elim_order;
        int32  later_neighbors;
        bool   forms_clique;
    } PEOEntry;

    typedef struct {
        PEOEntry *entries;
        int count;
        int call_idx;
    } PEOState;

    PEOState *peostate;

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
                elog(ERROR, "peo: failed to load nodes");
        }

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_perfect_elimination_ordering");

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
                elog(ERROR, "peo: failed to load edges");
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
            }
        }

        SPI_finish();

        /* MCS ordering */
        int *order = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *weight = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        bool *processed = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        for (i = n - 1; i >= 0; i--) {
            int best = -1, best_w = -1;
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) {
                if (!processed[j] && weight[j] > best_w) {
                    best_w = weight[j];
                    best = j;
                }
            }
            order[i] = best;
            processed[best] = true;
            for (j = 0; j < n; j++) {
                if (!processed[j] && adj[best * n + j])
                    weight[j]++;
            }
        }

        int *pos = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++)
            pos[order[i]] = i;

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        peostate = palloc(sizeof(PEOState));
        peostate->entries = palloc_extended(n * sizeof(PEOEntry), MCXT_ALLOC_HUGE);
        peostate->count = n;
        peostate->call_idx = 0;

        for (i = 0; i < n; i++) {
            int v = order[i];
            int later_count = 0;
            CHECK_FOR_INTERRUPTS();
            int *later = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
            bool clique = true;

            for (j = 0; j < n; j++) {
                if (adj[v * n + j] && pos[j] > i)
                    later[later_count++] = j;
            }

            /* Check if later neighbors form a clique */
            for (int a = 0; a < later_count && clique; a++) {
                CHECK_FOR_INTERRUPTS();
                for (int b = a + 1; b < later_count; b++) {
                    if (!adj[later[a] * n + later[b]]) {
                        clique = false;
                        break;
                    }
                }
            }

            peostate->entries[i].node_id = node_ids[v];
            peostate->entries[i].elim_order = i + 1;
            peostate->entries[i].later_neighbors = later_count;
            peostate->entries[i].forms_clique = clique;

            pfree(later);
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = peostate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    peostate = (PEOState *) funcctx->user_fctx;

    if (peostate->call_idx < peostate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = peostate->call_idx++;

        values[0] = Int64GetDatum(peostate->entries[idx].node_id);
        values[1] = Int32GetDatum(peostate->entries[idx].elim_order);
        values[2] = Int32GetDatum(peostate->entries[idx].later_neighbors);
        values[3] = BoolGetDatum(peostate->entries[idx].forms_clique);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
