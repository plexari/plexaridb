/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Temporal Graph Analysis
 * =======================
 * Analyze time-varying graph properties based on edge ordering.
 *
 * Uses the edge creation order (edge_id) as a temporal proxy
 * to analyze how the graph evolves over time.
 *
 * Provides:
 * - Temporal degree: how node degree changes over time
 * - Growth analysis: graph growth rate metrics
 *
 * Use Cases:
 * - Social network evolution analysis
 * - Citation network temporal patterns
 * - Infrastructure growth monitoring
 *
 * References:
 * - Holme & Saramäki (2012): "Temporal networks"
 * - Leskovec et al. (2005): "Graphs over time: densification laws"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include "lib/stringinfo.h"
#include <string.h>
#include <math.h>

#include "plexaridb.h"   /* get_current_graph_id() for scoping reads */

PG_FUNCTION_INFO_V1(pdb_temporal_degree);
PG_FUNCTION_INFO_V1(pdb_growth_analysis);

/*
 * pdb_temporal_degree
 *
 * Compute the degree of each node at each "time step" (edge arrival).
 * Groups by time_bucket to reduce output size.
 *
 * Returns (node_id, time_bucket, degree_at_time).
 */
Datum
pdb_temporal_degree(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  time_bucket;
        int32  degree_at_time;
    } TDEntry;

    typedef struct {
        TDEntry *entries;
        int count;
        int call_idx;
    } TDState;

    TDState *tdstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        int num_buckets = PG_GETARG_INT32(0);

        if (num_buckets < 2) num_buckets = 5;
        if (num_buckets > 100) num_buckets = 100;

        funcctx = SRF_FIRSTCALL_INIT();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        {
            StringInfoData q;
            int gid = get_current_graph_id();
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
            appendStringInfoString(&q,
                "ORDER BY n.node_id");
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "temporal_deg: failed to load nodes");
            pfree(q.data);
        }

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        /* Load edges ordered by ID (temporal ordering) */
        {
            StringInfoData q;
            int gid = get_current_graph_id();
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            appendStringInfoString(&q,
                "ORDER BY e.edge_id");
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "temporal_deg: failed to load edges");
            pfree(q.data);
        }

        int num_edges = SPI_processed;
        int *edge_from = MemoryContextAllocExtended(caller_ctx, num_edges * sizeof(int), MCXT_ALLOC_HUGE);
        int *edge_to = MemoryContextAllocExtended(caller_ctx, num_edges * sizeof(int), MCXT_ALLOC_HUGE);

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
            edge_from[i] = fi;
            edge_to[i] = ti;
        }

        SPI_finish();

        /* Compute degree at each bucket boundary */
        int bucket_size = (num_edges + num_buckets - 1) / num_buckets;
        if (bucket_size < 1) bucket_size = 1;

        int *deg = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int total_entries = n * num_buckets;
        TDEntry *results = palloc(total_entries * sizeof(TDEntry));
        int result_count = 0;

        int bucket = 1;
        for (i = 0; i < num_edges; i++) {
            CHECK_FOR_INTERRUPTS();
            if (edge_from[i] >= 0 && edge_to[i] >= 0) {
                deg[edge_from[i]]++;
                deg[edge_to[i]]++;
            }

            /* Record at bucket boundary */
            if ((i + 1) % bucket_size == 0 || i == num_edges - 1) {
                for (j = 0; j < n && result_count < total_entries; j++) {
                    results[result_count].node_id = node_ids[j];
                    results[result_count].time_bucket = bucket;
                    results[result_count].degree_at_time = deg[j];
                    result_count++;
                }
                bucket++;
            }
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        tdstate = palloc(sizeof(TDState));
        tdstate->entries = palloc_extended(result_count * sizeof(TDEntry), MCXT_ALLOC_HUGE);
        tdstate->count = result_count;
        tdstate->call_idx = 0;
        if (result_count > 0)
            memcpy(tdstate->entries, results, result_count * sizeof(TDEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = tdstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    tdstate = (TDState *) funcctx->user_fctx;

    if (tdstate->call_idx < tdstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = tdstate->call_idx++;

        values[0] = Int64GetDatum(tdstate->entries[idx].node_id);
        values[1] = Int32GetDatum(tdstate->entries[idx].time_bucket);
        values[2] = Int32GetDatum(tdstate->entries[idx].degree_at_time);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_growth_analysis
 *
 * Analyze graph growth patterns.
 * Returns metrics about how the graph has grown over edge arrivals.
 *
 * Returns (time_bucket, num_edges_cumulative, num_active_nodes,
 *          avg_degree, density).
 */
Datum
pdb_growth_analysis(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int32  time_bucket;
        int32  num_edges;
        int32  num_active_nodes;
        float8 avg_degree;
        float8 density;
    } GAEntry;

    typedef struct {
        GAEntry *entries;
        int count;
        int call_idx;
    } GAState;

    GAState *gastate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        int num_buckets = PG_GETARG_INT32(0);

        if (num_buckets < 2) num_buckets = 5;
        if (num_buckets > 100) num_buckets = 100;

        funcctx = SRF_FIRSTCALL_INIT();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        {
            StringInfoData q;
            int gid = get_current_graph_id();
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&q, "n", PDB_SCOPE_NODE, gid);
            appendStringInfoString(&q,
                "ORDER BY n.node_id");
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "growth: failed to load nodes");
            pfree(q.data);
        }

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        {
            StringInfoData q;
            int gid = get_current_graph_id();
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            appendStringInfoString(&q,
                "ORDER BY e.edge_id");
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "growth: failed to load edges");
            pfree(q.data);
        }

        int num_edges = SPI_processed;
        int *edge_from = MemoryContextAllocExtended(caller_ctx, num_edges * sizeof(int), MCXT_ALLOC_HUGE);
        int *edge_to = MemoryContextAllocExtended(caller_ctx, num_edges * sizeof(int), MCXT_ALLOC_HUGE);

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
            edge_from[i] = fi;
            edge_to[i] = ti;
        }

        SPI_finish();

        (void)node_ids;

        int bucket_size = (num_edges + num_buckets - 1) / num_buckets;
        if (bucket_size < 1) bucket_size = 1;

        bool *active = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int *deg = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        GAEntry *results = palloc_extended(num_buckets * sizeof(GAEntry), MCXT_ALLOC_HUGE);
        int result_count = 0;
        int cum_edges = 0;

        int bucket = 1;
        for (i = 0; i < num_edges; i++) {
            int fi = edge_from[i], ti = edge_to[i];
            CHECK_FOR_INTERRUPTS();
            if (fi >= 0 && ti >= 0) {
                active[fi] = true;
                active[ti] = true;
                deg[fi]++;
                deg[ti]++;
                cum_edges++;
            }

            if ((i + 1) % bucket_size == 0 || i == num_edges - 1) {
                int active_nodes = 0;
                double total_deg = 0;
                for (j = 0; j < n; j++) {
                    if (active[j]) {
                        active_nodes++;
                        total_deg += deg[j];
                    }
                }
                double avg_deg = (active_nodes > 0) ? total_deg / active_nodes : 0;
                double dens = (active_nodes > 1) ?
                    (2.0 * cum_edges) / ((double)active_nodes * (active_nodes - 1)) : 0;

                results[result_count].time_bucket = bucket;
                results[result_count].num_edges = cum_edges;
                results[result_count].num_active_nodes = active_nodes;
                results[result_count].avg_degree = avg_deg;
                results[result_count].density = dens;
                result_count++;
                bucket++;
            }
        }

        /* Handle empty graph */
        if (result_count == 0) {
            results[0].time_bucket = 1;
            results[0].num_edges = 0;
            results[0].num_active_nodes = 0;
            results[0].avg_degree = 0;
            results[0].density = 0;
            result_count = 1;
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        gastate = palloc(sizeof(GAState));
        gastate->entries = palloc_extended(result_count * sizeof(GAEntry), MCXT_ALLOC_HUGE);
        gastate->count = result_count;
        gastate->call_idx = 0;
        memcpy(gastate->entries, results, result_count * sizeof(GAEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = gastate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    gastate = (GAState *) funcctx->user_fctx;

    if (gastate->call_idx < gastate->count) {
        Datum values[5];
        bool nulls[5] = {false, false, false, false, false};
        HeapTuple tuple;
        int idx = gastate->call_idx++;

        values[0] = Int32GetDatum(gastate->entries[idx].time_bucket);
        values[1] = Int32GetDatum(gastate->entries[idx].num_edges);
        values[2] = Int32GetDatum(gastate->entries[idx].num_active_nodes);
        values[3] = Float8GetDatum(gastate->entries[idx].avg_degree);
        values[4] = Float8GetDatum(gastate->entries[idx].density);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
