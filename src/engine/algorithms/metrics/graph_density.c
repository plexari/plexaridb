/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Density and Basic Metrics
 * ================================
 * Compute fundamental graph metrics.
 *
 * Functions:
 * - Graph density: ratio of actual edges to possible edges
 * - Average degree: mean node degree
 * - Graph sparsity: 1 - density
 * - Edge-to-node ratio
 *
 * Use Cases:
 * - Quick graph characterization
 * - Choosing appropriate algorithms (dense vs sparse)
 * - Comparing network structures
 *
 * References:
 * - Diestel (2017): "Graph Theory"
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

/* pdb_graph_density() is a SQL function in the extension script, not here. */

PG_FUNCTION_INFO_V1(pdb_avg_degree);
PG_FUNCTION_INFO_V1(pdb_graph_info);

/*
 * pdb_avg_degree
 *
 * Compute average node degree = 2*|E| / |V| for undirected graphs.
 */
Datum
pdb_avg_degree(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
    /* When the store answers, both counts come from its header, matching
     * the SQL path exactly.  The store lists each relationship under both
     * endpoints, so total_neighbors is already the degree sum, twice the
     * relationship count the SQL path reads; the average degree is that
     * sum over n. */
    {
    GraphView *gv = graphview_default();
    /* a caller row security restricts: the masked view of what its
     * policies admit, where the store can give one */
    if (gv == NULL)
        gv = algo_view_under_row_security("avg_degree", reads, lengthof(reads));
    if (gv != NULL)
    {
        int32 n = graphview_node_count(gv);
        int64 total_neighbors = graphview_total_neighbors(gv);
        if (n == 0)
            PG_RETURN_FLOAT8(0.0);
        PG_RETURN_FLOAT8((float8) total_neighbors / n);
    }
    }  /* end GraphView gv scope */

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    if (({
        StringInfoData __q; int __r;
        initStringInfo(&__q);
        appendStringInfoString(&__q,
            "SELECT COUNT(*) FROM pdb_nodes n ");
        pdb_scope_join(&__q, "n", PDB_SCOPE_NODE, get_current_graph_id());
        __r = SPI_execute(__q.data, true, 0);
        pfree(__q.data);
        __r;
    }) != SPI_OK_SELECT)
        elog(ERROR, "avg_degree: failed to count nodes");

    bool isnull;
    int64 n = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[0],
                                           SPI_tuptable->tupdesc, 1, &isnull));

    if (n == 0) {
        SPI_finish();
        PG_RETURN_FLOAT8(0.0);
    }

    if (({
        StringInfoData __q; int __r;
        initStringInfo(&__q);
        appendStringInfoString(&__q,
            "SELECT COUNT(*) FROM pdb_edges e ");
        pdb_scope_join(&__q, "e", PDB_SCOPE_EDGE, get_current_graph_id());
        __r = SPI_execute(__q.data, true, 0);
        pfree(__q.data);
        __r;
    }) != SPI_OK_SELECT)
        elog(ERROR, "avg_degree: failed to count edges");

    int64 e = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[0],
                                           SPI_tuptable->tupdesc, 1, &isnull));

    SPI_finish();

    /* Each relationship adds one to the degree of each of its ends. */
    PG_RETURN_FLOAT8((2.0 * e) / n);
}

/*
 * pdb_graph_info
 *
 * Return comprehensive graph information as (metric, value) pairs:
 * num_nodes, num_edges, density, avg_degree, max_possible_edges, sparsity
 */
Datum
pdb_graph_info(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
    FuncCallContext *funcctx;

    typedef struct {
        char   *metric;
        float8  value;
    } InfoEntry;

    typedef struct {
        InfoEntry *entries;
        int        count;
        int        call_idx;
    } InfoState;

    InfoState *state;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        int64 n = 0, e = 0, ue = 0;
        bool used_csr = false;

        funcctx = SRF_FIRSTCALL_INIT();

        /* Read the store when it answers.  The store lists each
         * relationship under both endpoints, so the relationship count is
         * half its neighbour total. */
        {
        GraphView *gv = graphview_default();
        /* a caller row security restricts: the masked view of what its
         * policies admit, where the store can give one */
        if (gv == NULL)
            gv = algo_view_under_row_security("graph_info", reads, lengthof(reads));
        if (gv != NULL)
        {
            int32  nn = 0, u;
            int64 *ids = graphview_get_all_nodes(gv, &nn);

            n  = graphview_node_count(gv);
            e  = graphview_total_neighbors(gv) / 2;
            /* Count unique pairs, as the SQL path does: a run holds one
             * entry per relationship, so parallel and reciprocal ones
             * repeat a pair. */
            ue = 0;
            for (u = 0; u < nn; u++)
            {
                int32  nc = 0, k;
                int64 *nb = graphview_get_distinct_neighbors(gv, ids[u], &nc);

                CHECK_FOR_INTERRUPTS();
                for (k = 0; k < nc; k++)
                    if (nb[k] >= ids[u])
                        ue++;
                if (nb)
                    pfree(nb);
            }
            if (ids)
                pfree(ids);
            used_csr = true;
        }
        }  /* end GraphView gv scope */

        if (!used_csr) {
        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        bool isnull;

        if (({
        StringInfoData __q; int __r;
        initStringInfo(&__q);
        appendStringInfoString(&__q,
            "SELECT COUNT(*) FROM pdb_nodes n ");
        pdb_scope_join(&__q, "n", PDB_SCOPE_NODE, get_current_graph_id());
        __r = SPI_execute(__q.data, true, 0);
        pfree(__q.data);
        __r;
    }) != SPI_OK_SELECT)
            elog(ERROR, "graph_info: failed to count nodes");
        n = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[0],
                                         SPI_tuptable->tupdesc, 1, &isnull));

        if (({
        StringInfoData __q; int __r;
        initStringInfo(&__q);
        appendStringInfoString(&__q,
            "SELECT COUNT(*) FROM pdb_edges e ");
        pdb_scope_join(&__q, "e", PDB_SCOPE_EDGE, get_current_graph_id());
        __r = SPI_execute(__q.data, true, 0);
        pfree(__q.data);
        __r;
    }) != SPI_OK_SELECT)
            elog(ERROR, "graph_info: failed to count edges");
        e = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[0],
                                         SPI_tuptable->tupdesc, 1, &isnull));

        /* Count unique undirected edges */
        if (({
        StringInfoData __q; int __r;
        initStringInfo(&__q);
        appendStringInfoString(&__q,
            "SELECT COUNT(*) FROM ("
            "  SELECT LEAST(e.from_node, e.to_node), GREATEST(e.from_node, e.to_node) "
            "  FROM pdb_edges_undirected e ");
        pdb_scope_join(&__q, "e", PDB_SCOPE_EDGE, get_current_graph_id());
        appendStringInfoString(&__q,
            "  GROUP BY LEAST(e.from_node, e.to_node), GREATEST(e.from_node, e.to_node)"
            ") AS unique_edges");
        __r = SPI_execute(__q.data, true, 0);
        pfree(__q.data);
        __r;
    }) != SPI_OK_SELECT)
            elog(ERROR, "graph_info: failed to count unique edges");
        ue = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[0],
                                          SPI_tuptable->tupdesc, 1, &isnull));

        SPI_finish();
        } /* end !used_csr */

        int64 max_edges = n * (n - 1) / 2;
        float8 density = (n > 1) ? (2.0 * ue) / ((float8)n * (n - 1)) : 0.0;
        float8 avg_deg = (n > 0) ? (2.0 * e) / n : 0.0;

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        state = palloc(sizeof(InfoState));
        state->count = 6;
        state->call_idx = 0;
        state->entries = palloc(6 * sizeof(InfoEntry));

        state->entries[0].metric = pstrdup("num_nodes");
        state->entries[0].value = (float8)n;
        state->entries[1].metric = pstrdup("num_edges");
        state->entries[1].value = (float8)e;
        state->entries[2].metric = pstrdup("num_undirected_edges");
        state->entries[2].value = (float8)ue;
        state->entries[3].metric = pstrdup("max_possible_edges");
        state->entries[3].value = (float8)max_edges;
        state->entries[4].metric = pstrdup("density");
        state->entries[4].value = density;
        state->entries[5].metric = pstrdup("avg_degree");
        state->entries[5].value = avg_deg;

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = state;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    state = (InfoState *) funcctx->user_fctx;

    if (state->call_idx < state->count) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        int idx = state->call_idx++;

        values[0] = CStringGetTextDatum(state->entries[idx].metric);
        values[1] = Float8GetDatum(state->entries[idx].value);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
