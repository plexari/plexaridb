/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Rich Club Coefficient
 * =====================
 * Measure the tendency of high-degree nodes to connect with each other.
 *
 * The rich club coefficient phi(k) is defined as:
 *   phi(k) = 2 * E_>k / (N_>k * (N_>k - 1))
 * where:
 *   N_>k = number of nodes with degree > k
 *   E_>k = number of edges among those nodes
 *
 * A value near 1 indicates rich club organization (hubs prefer connecting
 * to other hubs). Compare with a random graph null model for significance.
 *
 * Use Cases:
 * - Detecting core-periphery structure
 * - Analyzing Internet AS topology
 * - Understanding wealth concentration in financial networks
 * - Identifying elite cliques in social networks
 *
 * References:
 * - Zhou & Mondragon (2004): "The rich-club phenomenon in the Internet topology"
 * - Colizza et al. (2006): "Detecting rich-club ordering in complex networks"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <string.h>
#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */

PG_FUNCTION_INFO_V1(pdb_rich_club_coefficient);
PG_FUNCTION_INFO_V1(pdb_rich_club_spectrum);

/*
 * pdb_rich_club_coefficient
 *
 * Compute the rich club coefficient for a given degree threshold k.
 *
 * Parameters:
 *   k: degree threshold (nodes with degree > k form the "rich club")
 *
 * Returns:
 *   DOUBLE PRECISION - phi(k), or NULL if fewer than 2 qualifying nodes
 */
Datum
pdb_rich_club_coefficient(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
    int32 k = PG_GETARG_INT32(0);
    MemoryContext caller_ctx = CurrentMemoryContext;
    int64 *node_ids = NULL;
    int32 *degrees = NULL;
    int64 *adj_from = NULL, *adj_to = NULL;
    int n = 0, num_edges = 0, i;
    int32 rich_count = 0;
    int32 rich_edges = 0;
    bool used_csr = false;

    if (k < 0)
        elog(ERROR, "degree threshold k must be non-negative");

    /* Read the graph from the store when graphview_default() answers. */
    {
    GraphView *gv = graphview_default();
    /* a caller row security restricts: the masked view of what its
     * policies admit, where the store can give one */
    if (gv == NULL)
        gv = algo_view_under_row_security("rich_club_coefficient", reads, lengthof(reads));
    if (gv != NULL)
    {
        int64 *all_nodes;
        int32  all_n = 0;

        all_nodes = graphview_get_all_nodes(gv, &all_n);
        if (all_nodes && all_n > 0)
        {
            int total_edges = 0;
            int e_idx;

            n = all_n;
            node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
            memcpy(node_ids, all_nodes, n * sizeof(int64));
            pfree(all_nodes);
            degrees = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

            /* Compute degrees + count total edge entries */
            for (i = 0; i < n; i++)
            {
                int32 nc = 0;
                (void) graphview_get_distinct_neighbors(gv, node_ids[i], &nc);
                degrees[i] = nc;
                total_edges += nc;
            }

            num_edges = total_edges;  /* matches the doubled pdb_edges_undirected count */
            adj_from = MemoryContextAllocExtended(caller_ctx, Max(num_edges, 1) * sizeof(int64), MCXT_ALLOC_HUGE);
            adj_to   = MemoryContextAllocExtended(caller_ctx, Max(num_edges, 1) * sizeof(int64), MCXT_ALLOC_HUGE);

            e_idx = 0;
            for (i = 0; i < n; i++)
            {
                int32 nc = 0;
                int64 *nb = graphview_get_distinct_neighbors(gv, node_ids[i], &nc);
                int kk;
                CHECK_FOR_INTERRUPTS();
                if (!nb) continue;
                for (kk = 0; kk < nc; kk++)
                {
                    adj_from[e_idx] = node_ids[i];
                    adj_to[e_idx]   = nb[kk];
                    e_idx++;
                }
            }
            num_edges = e_idx;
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

    /* Load nodes */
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
        elog(ERROR, "rich_club: failed to load nodes");

    n = SPI_processed;
    if (n == 0) {
        SPI_finish();
        PG_RETURN_NULL();
    }

    node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
    degrees = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    for (i = 0; i < n; i++) {
        bool isnull;
        node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
    }

    /* Load edges */
    if (({
        StringInfoData __q; int __r;
        initStringInfo(&__q);
        appendStringInfoString(&__q,
            "SELECT DISTINCT e.from_node, e.to_node FROM pdb_edges_undirected e ");
        pdb_scope_join(&__q, "e", PDB_SCOPE_EDGE, get_current_graph_id());
        __r = SPI_execute(__q.data, true, 0);
        pfree(__q.data);
        __r;
    }) != SPI_OK_SELECT)
        elog(ERROR, "rich_club: failed to load edges");

    num_edges = SPI_processed;
    adj_from = MemoryContextAllocExtended(caller_ctx, num_edges * sizeof(int64), MCXT_ALLOC_HUGE);
    adj_to = MemoryContextAllocExtended(caller_ctx, num_edges * sizeof(int64), MCXT_ALLOC_HUGE);

    for (i = 0; i < num_edges; i++) {
        bool isnull;
        adj_from[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
        adj_to[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                  SPI_tuptable->tupdesc, 2, &isnull));
    }

    SPI_finish();

    /* Compute degrees on the SQL path; the store path already has them. */
    for (i = 0; i < num_edges; i++) {
        int j;
        CHECK_FOR_INTERRUPTS();
        for (j = 0; j < n; j++) {
            if (node_ids[j] == adj_from[i]) { degrees[j]++; break; }
        }
    }
    } /* end !used_csr */

    /* Mark rich club members (degree > k) */
    bool *is_rich = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    for (i = 0; i < n; i++) {
        if (degrees[i] > k) {
            is_rich[i] = true;
            rich_count++;
        }
    }

    if (rich_count < 2) {
        pfree(is_rich);
        PG_RETURN_NULL();
    }

    /* Count edges between rich club members */
    for (i = 0; i < num_edges; i++) {
        bool from_rich = false, to_rich = false;
        int j;
        CHECK_FOR_INTERRUPTS();
        for (j = 0; j < n; j++) {
            if (node_ids[j] == adj_from[i]) { from_rich = is_rich[j]; break; }
        }
        for (j = 0; j < n; j++) {
            if (node_ids[j] == adj_to[i]) { to_rich = is_rich[j]; break; }
        }
        if (from_rich && to_rich)
            rich_edges++;
    }

    pfree(is_rich);

    /* phi(k) = 2 * E_>k / (N_>k * (N_>k - 1)).  The list holds each edge both
     * ways, so rich_edges is already 2 * E_>k. */
    float8 phi = (float8) rich_edges / ((float8)rich_count * (rich_count - 1));

    PG_RETURN_FLOAT8(phi);
}

/*
 * pdb_rich_club_spectrum
 *
 * Compute the rich club coefficient for all degree thresholds.
 * Returns (degree_threshold, num_nodes, num_edges, coefficient) for each k
 * where at least 2 nodes have degree > k.
 */
Datum
pdb_rich_club_spectrum(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int32  *thresholds;
        int32  *num_nodes;
        int32  *num_rich_edges;
        float8 *coefficients;
        int     count;
        int     call_idx;
    } SpectrumState;

    SpectrumState *state;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;

        funcctx = SRF_FIRSTCALL_INIT();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        /* Load nodes */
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
            elog(ERROR, "rich_club: failed to load nodes");

        int n = SPI_processed;

        if (n == 0) {
            SPI_finish();
            oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
            state = palloc0(sizeof(SpectrumState));
            state->count = 0;
            state->call_idx = 0;
            if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
                elog(ERROR, "return type must be a row type");
            funcctx->tuple_desc = BlessTupleDesc(tupdesc);
            funcctx->user_fctx = state;
            MemoryContextSwitchTo(oldcontext);
            SRF_RETURN_DONE(funcctx);
        }

        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        int32 *degrees = MemoryContextAllocExtended(caller_ctx, n * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        int i;
        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        /* Load edges */
        if (({
        StringInfoData __q; int __r;
        initStringInfo(&__q);
        appendStringInfoString(&__q,
            "SELECT DISTINCT e.from_node, e.to_node FROM pdb_edges_undirected e ");
        pdb_scope_join(&__q, "e", PDB_SCOPE_EDGE, get_current_graph_id());
        __r = SPI_execute(__q.data, true, 0);
        pfree(__q.data);
        __r;
    }) != SPI_OK_SELECT)
            elog(ERROR, "rich_club: failed to load edges");

        int num_edges = SPI_processed;
        int64 *adj_from = MemoryContextAllocExtended(caller_ctx, num_edges * sizeof(int64), MCXT_ALLOC_HUGE);
        int64 *adj_to = MemoryContextAllocExtended(caller_ctx, num_edges * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < num_edges; i++) {
            bool isnull;
            adj_from[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
            adj_to[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                      SPI_tuptable->tupdesc, 2, &isnull));
        }

        SPI_finish();

        /* Compute degrees */
        for (i = 0; i < num_edges; i++) {
            int j;
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) {
                if (node_ids[j] == adj_from[i]) { degrees[j]++; break; }
            }
        }

        /* Find max degree */
        int32 max_deg = 0;
        for (i = 0; i < n; i++) {
            if (degrees[i] > max_deg)
                max_deg = degrees[i];
        }

        /* Compute the coefficient for each k from 0 to max_deg - 1. */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        /* Allocate max possible results */
        int32 *thresholds = palloc_extended(max_deg * sizeof(int32), MCXT_ALLOC_HUGE);
        int32 *rich_nodes = palloc_extended(max_deg * sizeof(int32), MCXT_ALLOC_HUGE);
        int32 *rich_edges_arr = palloc_extended(max_deg * sizeof(int32), MCXT_ALLOC_HUGE);
        float8 *coeffs = palloc_extended(max_deg * sizeof(float8), MCXT_ALLOC_HUGE);
        int result_count = 0;

        int32 kk;
        for (kk = 0; kk < max_deg; kk++) {
            int32 rc = 0, re = 0;

            /* Count rich nodes */
            for (i = 0; i < n; i++) {
                if (degrees[i] > kk) rc++;
            }

            if (rc < 2) continue;

            /* Count rich edges */
            for (i = 0; i < num_edges; i++) {
                bool from_rich = false, to_rich = false;
                int j;
                CHECK_FOR_INTERRUPTS();
                for (j = 0; j < n; j++) {
                    if (node_ids[j] == adj_from[i]) { from_rich = (degrees[j] > kk); break; }
                }
                for (j = 0; j < n; j++) {
                    if (node_ids[j] == adj_to[i]) { to_rich = (degrees[j] > kk); break; }
                }
                if (from_rich && to_rich) re++;
            }

            thresholds[result_count] = kk;
            rich_nodes[result_count] = rc;
            /* the list holds each edge both ways: re is 2 * E_>k */
            rich_edges_arr[result_count] = re / 2;
            coeffs[result_count] = (float8) re / ((float8)rc * (rc - 1));
            result_count++;

            if (kk % 10 == 0) CHECK_FOR_INTERRUPTS();
        }

        state = palloc(sizeof(SpectrumState));
        state->thresholds = thresholds;
        state->num_nodes = rich_nodes;
        state->num_rich_edges = rich_edges_arr;
        state->coefficients = coeffs;
        state->count = result_count;
        state->call_idx = 0;

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = state;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    state = (SpectrumState *) funcctx->user_fctx;

    if (state->call_idx < state->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = state->call_idx++;

        values[0] = Int32GetDatum(state->thresholds[idx]);
        values[1] = Int32GetDatum(state->num_nodes[idx]);
        values[2] = Int32GetDatum(state->num_rich_edges[idx]);
        values[3] = Float8GetDatum(state->coefficients[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
