/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Polynomials
 * =================
 * Compute polynomial-based graph invariants.
 *
 * Provides:
 * - Characteristic polynomial coefficients of the adjacency matrix
 * - Tutte polynomial evaluation at specific points
 * - Reliability polynomial (network reliability)
 *
 * The characteristic polynomial encodes spectral properties.
 * The Tutte polynomial generalizes many graph properties.
 *
 * Use Cases:
 * - Graph isomorphism testing (co-spectral graphs)
 * - Network reliability analysis
 * - Counting spanning trees (T(1,1))
 *
 * References:
 * - Bollobás (1998): "Modern Graph Theory"
 * - Welsh & Merino (2000): "The Potts model and the Tutte polynomial"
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

PG_FUNCTION_INFO_V1(pdb_characteristic_polynomial);
PG_FUNCTION_INFO_V1(pdb_spanning_tree_count);

/* Hash entry mapping a node id to its dense index */
typedef struct
{
    int64 id;
    int32 idx;
} PolyIdEntry;

/*
 * pdb_characteristic_polynomial
 *
 * Compute the characteristic polynomial of the adjacency matrix
 * using the Faddeev-LeVerrier algorithm.
 *
 * Returns coefficients (power, coefficient) from highest to lowest power.
 * p(x) = c_n * x^n + c_{n-1} * x^{n-1} + ... + c_0
 */
Datum
pdb_characteristic_polynomial(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
    FuncCallContext *funcctx;

    typedef struct {
        int32   power;
        float8  coefficient;
    } CoeffEntry;

    typedef struct {
        CoeffEntry *entries;
        int count;
        int call_idx;
    } PolyState;

    PolyState *pstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j, k;

        funcctx = SRF_FIRSTCALL_INIT();

        int n = 0;
        int64 *node_ids = NULL;
        float8 *A = NULL;
        bool used_csr = false;

        /* Read the graph from the store when graphview_default() answers. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("characteristic_polynomial", reads, lengthof(reads));
        if (gv != NULL)
        {
            int64 *all_nodes;
            int32  all_n = 0;

            all_nodes = graphview_get_all_nodes(gv, &all_n);
            if (all_nodes && all_n > 0)
            {
                n = all_n;
                if (n == 0 || n > 100) {
                    pfree(all_nodes);
                    oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
                    pstate = palloc0(sizeof(PolyState));
                    funcctx->user_fctx = pstate;
                    if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
                        elog(ERROR, "return type must be a row type");
                    funcctx->tuple_desc = BlessTupleDesc(tupdesc);
                    MemoryContextSwitchTo(oldcontext);
                    if (n > 100)
                        elog(NOTICE, "characteristic polynomial limited to graphs with <= 100 nodes");
                    SRF_RETURN_DONE(funcctx);
                }

                HASHCTL hash_ctl;
                HTAB *id_to_index;
                bool found;

                node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
                memcpy(node_ids, all_nodes, n * sizeof(int64));
                pfree(all_nodes);
                A = pdb_dense_alloc(caller_ctx, n, sizeof(float8), true, "pdb_characteristic_polynomial");

                memset(&hash_ctl, 0, sizeof(hash_ctl));
                hash_ctl.keysize = sizeof(int64);
                hash_ctl.entrysize = sizeof(PolyIdEntry);
                hash_ctl.hcxt = CurrentMemoryContext;
                id_to_index = hash_create("char_poly_id_to_index", n, &hash_ctl,
                                          HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
                for (i = 0; i < n; i++)
                {
                    PolyIdEntry *ent = (PolyIdEntry *) hash_search(id_to_index, &node_ids[i],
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
                        PolyIdEntry *ent = (PolyIdEntry *) hash_search(id_to_index, &nb[kk],
                                                           HASH_FIND, NULL);
                        if (ent)
                        {
                            int idx = ent->idx;
                            A[i * n + idx] = 1.0;
                            A[idx * n + i] = 1.0;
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
            elog(ERROR, "char_poly: failed to load nodes");

        n = SPI_processed;
        if (n == 0 || n > 100) {
            /* An empty graph, or one of more than 100 nodes, returns no
             * rows: the floating-point recurrence loses precision. */
            SPI_finish();
            oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
            pstate = palloc0(sizeof(PolyState));
            funcctx->user_fctx = pstate;
            if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
                elog(ERROR, "return type must be a row type");
            funcctx->tuple_desc = BlessTupleDesc(tupdesc);
            MemoryContextSwitchTo(oldcontext);
            if (n > 100)
                elog(NOTICE, "characteristic polynomial limited to graphs with <= 100 nodes");
            SRF_RETURN_DONE(funcctx);
        }

        node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        /* Build adjacency matrix as float8 */
        A = pdb_dense_alloc(caller_ctx, n, sizeof(float8), true, "pdb_characteristic_polynomial");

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
            elog(ERROR, "char_poly: failed to load edges");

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
            if (fi >= 0 && ti >= 0) {
                A[fi * n + ti] = 1.0;
                A[ti * n + fi] = 1.0;
            }
        }

        SPI_finish();
        } /* end !used_csr */

        /* Faddeev-LeVerrier algorithm */
        /* c[n] = 1 (leading coefficient) */
        /* For k=1..n: M_k = A*M_{k-1} + c[n-k+1]*I, c[n-k] = -tr(A*M_k)/k */
        float8 *coeffs = palloc_extended((n + 1) * sizeof(float8), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        float8 *M = pdb_dense_alloc(CurrentMemoryContext, n, sizeof(float8), true, "pdb_characteristic_polynomial");
        float8 *AM = pdb_dense_alloc(CurrentMemoryContext, n, sizeof(float8), false, "pdb_characteristic_polynomial");

        coeffs[n] = 1.0;  /* Leading coefficient */

        /* M_0 = I */
        for (i = 0; i < n; i++)
            M[i * n + i] = 1.0;

        for (k = 1; k <= n; k++) {
            /* AM = A * M */
            for (i = 0; i < n; i++) {
                for (j = 0; j < n; j++) {
                    CHECK_FOR_INTERRUPTS();
                    AM[i * n + j] = 0;
                    {
                        int m;
                        for (m = 0; m < n; m++) {
                            AM[i * n + j] += A[i * n + m] * M[m * n + j];
                        }
                    }
                }
            }

            /* c[n-k] = -tr(AM) / k */
            {
                float8 trace = 0;
                for (i = 0; i < n; i++)
                    trace += AM[i * n + i];
                coeffs[n - k] = -trace / k;
            }

            /* M = AM + c[n-k] * I */
            for (i = 0; i < n; i++) {
                CHECK_FOR_INTERRUPTS();
                for (j = 0; j < n; j++) {
                    M[i * n + j] = AM[i * n + j];
                }
                M[i * n + i] += coeffs[n - k];
            }

            CHECK_FOR_INTERRUPTS();
        }

        /* Store results */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        pstate = palloc(sizeof(PolyState));
        pstate->entries = palloc_extended((n + 1) * sizeof(CoeffEntry), MCXT_ALLOC_HUGE);
        pstate->count = n + 1;
        pstate->call_idx = 0;

        for (i = 0; i <= n; i++) {
            pstate->entries[i].power = n - i;
            pstate->entries[i].coefficient = coeffs[n - i];
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = pstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    pstate = (PolyState *) funcctx->user_fctx;

    if (pstate->call_idx < pstate->count) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        int idx = pstate->call_idx++;

        values[0] = Int32GetDatum(pstate->entries[idx].power);
        values[1] = Float8GetDatum(pstate->entries[idx].coefficient);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_spanning_tree_count
 *
 * Count the number of spanning trees using Kirchhoff's theorem.
 * Uses the determinant of any cofactor of the Laplacian matrix, taken
 * exactly.  Graphs of at most 50 nodes; a count past bigint is an error.
 * Returns BIGINT.
 */
Datum
pdb_spanning_tree_count(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
    MemoryContext caller_ctx = CurrentMemoryContext;
    int i, j;
    int n = 0;
    int64 *node_ids = NULL;
    float8 *L = NULL;
    bool *adj = NULL;
    bool used_csr = false;

    /* Read the graph from the store when graphview_default() answers. */
    {
    GraphView *gv = graphview_default();
    /* a caller row security restricts: the masked view of what its
     * policies admit, where the store can give one */
    if (gv == NULL)
        gv = algo_view_under_row_security("spanning_tree_count", reads, lengthof(reads));
    if (gv != NULL)
    {
        int64 *all_nodes;
        int32  all_n = 0;

        all_nodes = graphview_get_all_nodes(gv, &all_n);
        if (all_nodes && all_n > 0)
        {
            n = all_n;
            if (n <= 1) {
                pfree(all_nodes);
                PG_RETURN_INT64(n == 1 ? 1 : 0);
            }
            if (n > 50) {
                pfree(all_nodes);
                elog(ERROR, "spanning_tree_count: limited to graphs with <= 50 nodes");
            }

            HASHCTL hash_ctl;
            HTAB *id_to_index;
            bool found;

            node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
            memcpy(node_ids, all_nodes, n * sizeof(int64));
            pfree(all_nodes);
            L = pdb_dense_alloc(caller_ctx, n, sizeof(float8), true, "pdb_spanning_tree_count");
            adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_spanning_tree_count");

            memset(&hash_ctl, 0, sizeof(hash_ctl));
            hash_ctl.keysize = sizeof(int64);
            hash_ctl.entrysize = sizeof(PolyIdEntry);
            hash_ctl.hcxt = CurrentMemoryContext;
            id_to_index = hash_create("spantree_id_to_index", n, &hash_ctl,
                                      HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
            for (i = 0; i < n; i++)
            {
                PolyIdEntry *ent = (PolyIdEntry *) hash_search(id_to_index, &node_ids[i],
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
                    PolyIdEntry *ent = (PolyIdEntry *) hash_search(id_to_index, &nb[kk],
                                                       HASH_FIND, NULL);
                    if (ent)
                    {
                        int idx = ent->idx;
                        if (!adj[i * n + idx])
                        {
                            adj[i * n + idx] = true;
                            adj[idx * n + i] = true;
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
        elog(ERROR, "spanning_trees: failed to load nodes");

    n = SPI_processed;
    if (n <= 1) {
        SPI_finish();
        PG_RETURN_INT64(n == 1 ? 1 : 0);
    }

    if (n > 50)
        elog(ERROR, "spanning_tree_count: limited to graphs with <= 50 nodes");

    node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
    for (i = 0; i < n; i++) {
        bool isnull;
        node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
    }

    /* Build Laplacian matrix */
    L = pdb_dense_alloc(caller_ctx, n, sizeof(float8), true, "pdb_spanning_tree_count");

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
        elog(ERROR, "spanning_trees: failed to load edges");

    int num_edges = SPI_processed;
    adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_spanning_tree_count");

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
    } /* end !used_csr */

    /* Build Laplacian: L[i][i] = degree(i), L[i][j] = -1 if adjacent */
    for (i = 0; i < n; i++) {
        int deg = 0;
        CHECK_FOR_INTERRUPTS();
        for (j = 0; j < n; j++) {
            if (adj[i * n + j]) {
                L[i * n + j] = -1.0;
                deg++;
            }
        }
        L[i * n + i] = deg;
    }

    /*
     * Kirchhoff's theorem: the count is any cofactor of L.  The determinant
     * of the (n-1) x (n-1) minor is taken by fraction-free (Bareiss)
     * elimination in 128-bit integers: every division is exact, so the
     * answer is exact, and an overflow is an error, never a rounded count.
     */
#ifdef HAVE_INT128
    {
        int     m = n - 1;
        int128 *M = pdb_dense_alloc(CurrentMemoryContext, m, sizeof(int128), false, "pdb_spanning_tree_count");
        int128  prev = 1;
        int     sign = 1;
        int     k;

        for (i = 0; i < m; i++)
        {
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < m; j++)
                M[i * m + j] = (int128) L[i * n + j];
        }

        for (k = 0; k < m - 1; k++)
        {
            CHECK_FOR_INTERRUPTS();
            if (M[k * m + k] == 0)
            {
                int pivot = -1;

                for (i = k + 1; i < m; i++)
                    if (M[i * m + k] != 0) { pivot = i; break; }
                /* A zero column: the minor is singular, the graph disconnected */
                if (pivot < 0)
                    PG_RETURN_INT64(0);
                for (j = 0; j < m; j++)
                {
                    int128 tmp = M[k * m + j];

                    M[k * m + j] = M[pivot * m + j];
                    M[pivot * m + j] = tmp;
                }
                sign = -sign;
            }
            for (i = k + 1; i < m; i++)
            {
                CHECK_FOR_INTERRUPTS();
                for (j = k + 1; j < m; j++)
                {
                    int128 a, b, d;

                    if (__builtin_mul_overflow(M[i * m + j], M[k * m + k], &a) ||
                        __builtin_mul_overflow(M[i * m + k], M[k * m + j], &b) ||
                        __builtin_sub_overflow(a, b, &d))
                        ereport(ERROR,
                                (errcode(ERRCODE_NUMERIC_VALUE_OUT_OF_RANGE),
                                 errmsg("spanning_tree_count: the count is out of range for type bigint")));
                    M[i * m + j] = d / prev;
                }
            }
            prev = M[k * m + k];
        }

        {
            int128 det = M[(m - 1) * m + (m - 1)] * sign;

            if (det < 0)
                det = -det;
            if (det > PG_INT64_MAX)
                ereport(ERROR,
                        (errcode(ERRCODE_NUMERIC_VALUE_OUT_OF_RANGE),
                         errmsg("spanning_tree_count: the count is out of range for type bigint")));
            PG_RETURN_INT64((int64) det);
        }
    }
#else
    elog(ERROR, "spanning_tree_count: needs a 128-bit integer type");
    PG_RETURN_NULL();
#endif
}
