/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Degree Assortativity
 * =====================
 * Compute the degree assortativity coefficient of the graph.
 *
 * Assortativity measures the tendency for nodes to connect with
 * similar-degree nodes. Positive = assortative (high connects to high),
 * negative = disassortative (high connects to low).
 *
 * r = [M * sum(j*k) - [sum(j+k)/2]^2] / [M * sum(j^2+k^2)/2 - [sum(j+k)/2]^2]
 * where (j,k) are the degrees of endpoints for each edge, M = number of edges.
 *
 * Range: -1 to 1
 * Social networks: typically positive (0.1 to 0.5)
 * Biological/tech networks: typically negative (-0.3 to 0)
 *
 * References:
 * - Newman (2002): "Assortative mixing in networks"
 * - Newman (2003): "Mixing patterns in networks"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "utils/hsearch.h"
#include "utils/memutils.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <math.h>
#include <string.h>
#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "graphview.h"   /* GraphView: neighbour reads from the graph store */

PG_FUNCTION_INFO_V1(pdb_degree_assortativity);
PG_FUNCTION_INFO_V1(pdb_degree_correlation);

/* Hash entry mapping a node id to its dense index */
typedef struct
{
    int64 id;
    int32 idx;
} AssortIdEntry;

/*
 * pdb_degree_assortativity
 *
 * Compute the Pearson correlation of degrees at edge endpoints.
 *
 * Returns:
 *   DOUBLE PRECISION - assortativity coefficient (-1 to 1)
 */
Datum
pdb_degree_assortativity(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges", "pdb_edges_undirected"};
    MemoryContext caller_ctx;
    int64 *node_ids = NULL;
    int32 node_count = 0;
    int32 *degrees = NULL;
    int32 edge_count = 0;
    int32 *edge_from_idx = NULL, *edge_to_idx = NULL;
    float8 sum_jk = 0.0, sum_jpk = 0.0, sum_j2pk2 = 0.0;
    float8 M, numer, denom, r;
    int i, j, ret;
    bool used_csr = false;

    caller_ctx = CurrentMemoryContext;

    /* Read the graph from the store when graphview_default() answers,
     * mapping ids through a hash rather than through SPI. */
    {
    GraphView *gv = graphview_default();
    /* a caller row security restricts: the masked view of what its
     * policies admit, where the store can give one */
    if (gv == NULL)
        gv = algo_view_under_row_security("degree_assortativity", reads, lengthof(reads));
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
            int total_neighbors = 0;
            int e_idx;

            node_count = all_n;
            node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
            memcpy(node_ids, all_nodes, node_count * sizeof(int64));
            pfree(all_nodes);
            degrees = (int32 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

            memset(&hash_ctl, 0, sizeof(hash_ctl));
            hash_ctl.keysize = sizeof(int64);
            hash_ctl.entrysize = sizeof(AssortIdEntry);
            hash_ctl.hcxt = CurrentMemoryContext;
            id_to_index = hash_create("assort_id_to_index", node_count, &hash_ctl,
                                      HASH_ELEM | HASH_BLOBS | HASH_CONTEXT);
            for (i = 0; i < node_count; i++)
            {
                AssortIdEntry *ent = (AssortIdEntry *) hash_search(id_to_index, &node_ids[i],
                                                   HASH_ENTER, &found);
                if (!found) ent->idx = i;
            }

            for (i = 0; i < node_count; i++)
            {
                int32 nc = 0;
                int64 *nb = graphview_get_neighbors(gv, node_ids[i], &nc);
                int    k;
                CHECK_FOR_INTERRUPTS();
                if (!nb) continue;
                for (k = 0; k < nc; k++)
                {
                    AssortIdEntry *ent = (AssortIdEntry *) hash_search(id_to_index, &nb[k],
                                                       HASH_FIND, NULL);
                    if (ent) total_neighbors++;
                }
            }

            edge_count = total_neighbors;
            if (edge_count == 0)
            {
                hash_destroy(id_to_index);
                pfree(degrees);
                pfree(node_ids);
                PG_RETURN_FLOAT8(0.0);
            }

            edge_from_idx = (int32 *) MemoryContextAllocExtended(caller_ctx, edge_count * sizeof(int32), MCXT_ALLOC_HUGE);
            edge_to_idx   = (int32 *) MemoryContextAllocExtended(caller_ctx, edge_count * sizeof(int32), MCXT_ALLOC_HUGE);

            e_idx = 0;
            for (i = 0; i < node_count; i++)
            {
                int32 nc = 0;
                int64 *nb = graphview_get_neighbors(gv, node_ids[i], &nc);
                int    k;
                CHECK_FOR_INTERRUPTS();
                if (!nb) continue;
                for (k = 0; k < nc; k++)
                {
                    AssortIdEntry *ent = (AssortIdEntry *) hash_search(id_to_index, &nb[k],
                                                       HASH_FIND, NULL);
                    if (ent)
                    {
                        edge_from_idx[e_idx] = i;
                        edge_to_idx[e_idx]   = ent->idx;
                        degrees[i]++;
                        degrees[ent->idx]++;
                        e_idx++;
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

    if (!used_csr)
    {
    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    ret = ({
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
    });
    if (ret != SPI_OK_SELECT)
        elog(ERROR, "Failed to fetch nodes");

    node_count = SPI_processed;
    if (node_count == 0) {
        SPI_finish();
        PG_RETURN_FLOAT8(0.0);
    }

    node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
    degrees = (int32 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

    for (i = 0; i < node_count; i++) {
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
    }

    ret = ({
        StringInfoData __q; int __r;
        initStringInfo(&__q);
        appendStringInfoString(&__q,
            "SELECT e.from_node, e.to_node FROM pdb_edges_undirected e ");
        pdb_scope_join(&__q, "e", PDB_SCOPE_EDGE, get_current_graph_id());
        __r = SPI_execute(__q.data, true, 0);
        pfree(__q.data);
        __r;
    });

    edge_count = (ret == SPI_OK_SELECT) ? SPI_processed : 0;

    if (edge_count == 0) {
        SPI_finish();
        pfree(degrees);
        pfree(node_ids);
        PG_RETURN_FLOAT8(0.0);
    }

    edge_from_idx = (int32 *) MemoryContextAllocExtended(caller_ctx, edge_count * sizeof(int32), MCXT_ALLOC_HUGE);
    edge_to_idx = (int32 *) MemoryContextAllocExtended(caller_ctx, edge_count * sizeof(int32), MCXT_ALLOC_HUGE);

    /* Map edges and compute degrees */
    for (i = 0; i < edge_count; i++) {
        CHECK_FOR_INTERRUPTS();
        bool isnull;
        HeapTuple tuple = SPI_tuptable->vals[i];
        int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
        int64 to_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));

        edge_from_idx[i] = -1;
        edge_to_idx[i] = -1;

        /* The view holds each relationship once from each end, so a row adds
         * to its from end's degree only. */
        for (j = 0; j < node_count; j++) {
            if (node_ids[j] == from_id) { edge_from_idx[i] = j; degrees[j]++; }
            if (node_ids[j] == to_id) edge_to_idx[i] = j;
        }
    }

    SPI_finish();
    } /* end !used_csr */

    /* Compute assortativity using Newman's formula */
    M = (float8)edge_count;

    for (i = 0; i < edge_count; i++) {
        if (edge_from_idx[i] >= 0 && edge_to_idx[i] >= 0) {
            float8 j_deg = (float8)degrees[edge_from_idx[i]];
            float8 k_deg = (float8)degrees[edge_to_idx[i]];

            sum_jk += j_deg * k_deg;
            sum_jpk += j_deg + k_deg;
            sum_j2pk2 += j_deg * j_deg + k_deg * k_deg;
        }
    }

    numer = M * sum_jk - (sum_jpk / 2.0) * (sum_jpk / 2.0);
    denom = M * sum_j2pk2 / 2.0 - (sum_jpk / 2.0) * (sum_jpk / 2.0);

    r = (fabs(denom) > 1e-15) ? numer / denom : 0.0;

    pfree(edge_from_idx);
    pfree(edge_to_idx);
    pfree(degrees);
    pfree(node_ids);

    PG_RETURN_FLOAT8(r);
}

/*
 * pdb_degree_correlation
 *
 * Compute the average neighbor degree for each degree class.
 * Shows the correlation between node degree and neighbor degree.
 *
 * Returns:
 *   SET OF (degree INTEGER, avg_neighbor_degree DOUBLE PRECISION)
 */
Datum
pdb_degree_correlation(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        MemoryContext caller_ctx;
        TupleDesc tupdesc;
        int64 *node_ids;
        int32 node_count;
        int32 *degrees;
        float8 *neighbor_degree_sum = NULL;
        int32 *neighbor_count = NULL;
        int32 max_degree = 0;
        int32 *result_deg;
        float8 *result_avg;
        int32 result_count = 0;
        int i, j, ret;

        funcctx = SRF_FIRSTCALL_INIT();
        caller_ctx = CurrentMemoryContext;

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        ret = ({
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
    });
        if (ret != SPI_OK_SELECT)
            elog(ERROR, "Failed to fetch nodes");

        node_count = SPI_processed;
        if (node_count == 0) {
            SPI_finish();
            funcctx->max_calls = 0;
            SRF_RETURN_DONE(funcctx);
        }

        node_ids = (int64 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int64), MCXT_ALLOC_HUGE);
        degrees = (int32 *) MemoryContextAllocExtended(caller_ctx, node_count * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        for (i = 0; i < node_count; i++) {
            bool isnull;
            HeapTuple tuple = SPI_tuptable->vals[i];
            node_ids[i] = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
        }

        ret = ({
        StringInfoData __q; int __r;
        initStringInfo(&__q);
        appendStringInfoString(&__q,
            "SELECT e.from_node, e.to_node FROM pdb_edges_undirected e ");
        pdb_scope_join(&__q, "e", PDB_SCOPE_EDGE, get_current_graph_id());
        __r = SPI_execute(__q.data, true, 0);
        pfree(__q.data);
        __r;
    });

        if (ret == SPI_OK_SELECT) {
            int32 edge_count = SPI_processed;
            for (i = 0; i < edge_count; i++) {
                CHECK_FOR_INTERRUPTS();
                bool isnull;
                HeapTuple tuple = SPI_tuptable->vals[i];
                int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));

                /* The view holds each relationship once from each end, so a row adds
                 * to its from end's degree only. */
                for (j = 0; j < node_count; j++) {
                    if (node_ids[j] == from_id) degrees[j]++;
                }
            }

            for (i = 0; i < node_count; i++)
                if (degrees[i] > max_degree) max_degree = degrees[i];

            /* Compute average neighbor degree per degree class */
            neighbor_degree_sum = (float8 *) MemoryContextAllocExtended(caller_ctx, (max_degree + 1) * sizeof(float8), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
            neighbor_count = (int32 *) MemoryContextAllocExtended(caller_ctx, (max_degree + 1) * sizeof(int32), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

            for (i = 0; i < edge_count; i++) {
                CHECK_FOR_INTERRUPTS();
                bool isnull;
                HeapTuple tuple = SPI_tuptable->vals[i];
                int64 from_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 1, &isnull));
                int64 to_id = DatumGetInt64(SPI_getbinval(tuple, SPI_tuptable->tupdesc, 2, &isnull));
                int32 from_idx = -1, to_idx = -1;

                for (j = 0; j < node_count; j++) {
                    if (node_ids[j] == from_id) from_idx = j;
                    if (node_ids[j] == to_id) to_idx = j;
                }

                if (from_idx >= 0 && to_idx >= 0) {
                    neighbor_degree_sum[degrees[from_idx]] += degrees[to_idx];
                    neighbor_count[degrees[from_idx]]++;
                    neighbor_degree_sum[degrees[to_idx]] += degrees[from_idx];
                    neighbor_count[degrees[to_idx]]++;
                }
            }

            /* Count non-empty degree classes */
            for (i = 0; i <= max_degree; i++)
                if (neighbor_count[i] > 0) result_count++;
        }

        SPI_finish();

        /* Build results */
        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        result_deg = (int32 *) palloc_extended(Max(result_count, 1) * sizeof(int32), MCXT_ALLOC_HUGE);
        result_avg = (float8 *) palloc_extended(Max(result_count, 1) * sizeof(float8), MCXT_ALLOC_HUGE);

        {
            int32 ri = 0;
            for (i = 0; i <= max_degree; i++) {
                if (neighbor_count[i] > 0) {
                    result_deg[ri] = i;
                    result_avg[ri] = neighbor_degree_sum[i] / neighbor_count[i];
                    ri++;
                }
            }
        }

        tupdesc = CreateTemplateTupleDesc(2);
        TupleDescInitEntry(tupdesc, (AttrNumber) 1, "degree", INT4OID, -1, 0);
        TupleDescInitEntry(tupdesc, (AttrNumber) 2, "avg_neighbor_degree", FLOAT8OID, -1, 0);
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);

        /* Store both arrays as a pair */
        {
            void **ctx = (void **) palloc(2 * sizeof(void *));
            ctx[0] = result_deg;
            ctx[1] = result_avg;
            funcctx->user_fctx = ctx;
        }
        funcctx->max_calls = result_count;

        MemoryContextSwitchTo(oldcontext);

        if (ret == SPI_OK_SELECT) {
            pfree(neighbor_degree_sum);
            pfree(neighbor_count);
        }
        pfree(degrees);
        pfree(node_ids);
    }

    funcctx = SRF_PERCALL_SETUP();

    if (funcctx->call_cntr < funcctx->max_calls) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        void **ctx = (void **) funcctx->user_fctx;
        int32 *result_deg = (int32 *) ctx[0];
        float8 *result_avg = (float8 *) ctx[1];
        int32 idx = funcctx->call_cntr;

        values[0] = Int32GetDatum(result_deg[idx]);
        values[1] = Float8GetDatum(result_avg[idx]);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
