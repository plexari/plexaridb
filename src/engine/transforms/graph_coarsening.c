/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Coarsening
 * ================
 * Create coarsened (contracted) versions of graphs by merging nodes.
 *
 * Provides:
 * - Heavy edge matching coarsening: merge endpoints of heaviest edges
 * - A quality report: how many relationships survive coarsening at several
 *   ratios
 *
 * Coarsening is key for multilevel graph algorithms (partitioning,
 * community detection, layout).
 *
 * Use Cases:
 * - Multilevel graph partitioning (METIS-style)
 * - Faster approximate algorithms on large graphs
 * - Graph simplification for visualization
 *
 * References:
 * - Karypis & Kumar (1998): "A Fast and High Quality Multilevel Scheme
 *   for Partitioning Irregular Graphs"
 * - Hendrickson & Leland (1995): "A Multilevel Algorithm for Partitioning Graphs"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include "lib/stringinfo.h"
#include <math.h>
#include <string.h>

#include "plexaridb.h"   /* get_current_graph_id() for scoping reads */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_heavy_edge_coarsen);
PG_FUNCTION_INFO_V1(pdb_coarsening_quality);

typedef struct {
    int64  node_id;
    int32  coarse_id;
} CoarsenEntry;

typedef struct {
    CoarsenEntry *entries;
    int count;
    int call_idx;
} CoarsenState;

/*
 * pdb_heavy_edge_coarsen
 *
 * Coarsen graph by heavy edge matching: greedily match endpoints
 * of the heaviest unmatched edges, then merge each pair into a
 * single coarse node.
 *
 * Parameters:
 *   target_ratio: fraction of nodes to retain (default 0.5)
 *
 * Returns (node_id, coarse_id) mapping each original node to its
 * coarsened super-node.
 */
Datum
pdb_heavy_edge_coarsen(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;
    CoarsenState *cstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        float8 target_ratio = PG_NARGS() > 0 ? PG_GETARG_FLOAT8(0) : 0.5;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

        if (target_ratio <= 0) target_ratio = 0.1;
        if (target_ratio > 1) target_ratio = 1.0;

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
                elog(ERROR, "coarsen: failed to load nodes");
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
                "SELECT e.from_node, e.to_node, e.weight FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            /*
             * Read the relationships in id order: ties between equal
             * weights are met in read order, and floating-point sums
             * depend on it, so without an order the answer would follow
             * whichever join and scan the planner picks.
             */
            appendStringInfoString(&q, "ORDER BY e.edge_id");
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "coarsen: failed to load edges");
            pfree(q.data);
        }

        int num_edges = SPI_processed;

        /* Build edge list with weights (undirected, deduplicated) */
        typedef struct { int a; int b; float8 w; } WEdge;
        WEdge *edges = MemoryContextAllocExtended(caller_ctx, num_edges * sizeof(WEdge), MCXT_ALLOC_HUGE);
        bool *seen = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_heavy_edge_coarsen");
        int edge_count = 0;

        for (i = 0; i < num_edges; i++) {
            bool isnull;
            int64 fn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
            int64 tn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 2, &isnull));
            float8 w = DatumGetFloat4(SPI_getbinval(SPI_tuptable->vals[i],
                                                     SPI_tuptable->tupdesc, 3, &isnull));
            int fi = -1, ti = -1;
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) {
                if (node_ids[j] == fn) fi = j;
                if (node_ids[j] == tn) ti = j;
                if (fi >= 0 && ti >= 0) break;
            }
            if (fi >= 0 && ti >= 0 && fi != ti && !seen[fi * n + ti]) {
                seen[fi * n + ti] = true;
                seen[ti * n + fi] = true;
                edges[edge_count].a = fi;
                edges[edge_count].b = ti;
                edges[edge_count].w = w;
                edge_count++;
            }
        }

        SPI_finish();

        /* Sort edges by weight descending */
        for (i = 0; i < edge_count - 1; i++) {
            CHECK_FOR_INTERRUPTS();
            for (j = i + 1; j < edge_count; j++) {
                if (edges[j].w > edges[i].w) {
                    WEdge tmp = edges[i];
                    edges[i] = edges[j];
                    edges[j] = tmp;
                }
            }
        }

        /* Heavy edge matching */
        int target_coarse = (int)(n * target_ratio);
        if (target_coarse < 1) target_coarse = 1;

        int32 *coarse_id = palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE);
        bool *matched = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int next_coarse = 1;

        /* Initialize: everyone unmatched */
        for (i = 0; i < n; i++)
            coarse_id[i] = 0;

        /* Match heavy edges first */
        int coarse_count = n;
        for (i = 0; i < edge_count && coarse_count > target_coarse; i++) {
            int a = edges[i].a, b = edges[i].b;
            if (!matched[a] && !matched[b]) {
                matched[a] = true;
                matched[b] = true;
                coarse_id[a] = next_coarse;
                coarse_id[b] = next_coarse;
                next_coarse++;
                coarse_count--;  /* Two nodes merged into one */
            }
        }

        /* Assign unmatched nodes their own coarse ID */
        for (i = 0; i < n; i++) {
            if (coarse_id[i] == 0) {
                coarse_id[i] = next_coarse++;
            }
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        cstate = palloc(sizeof(CoarsenState));
        cstate->entries = palloc_extended(n * sizeof(CoarsenEntry), MCXT_ALLOC_HUGE);
        cstate->count = n;
        cstate->call_idx = 0;

        for (i = 0; i < n; i++) {
            cstate->entries[i].node_id = node_ids[i];
            cstate->entries[i].coarse_id = coarse_id[i];
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = cstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    cstate = (CoarsenState *) funcctx->user_fctx;

    if (cstate->call_idx < cstate->count) {
        Datum values[2];
        bool nulls[2] = {false, false};
        HeapTuple tuple;
        int idx = cstate->call_idx++;

        values[0] = Int64GetDatum(cstate->entries[idx].node_id);
        values[1] = Int32GetDatum(cstate->entries[idx].coarse_id);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_coarsening_quality
 *
 * Evaluate the quality of a graph coarsening at different ratios.
 * Reports how well structure is preserved as the graph is coarsened.
 *
 * Returns (ratio, coarse_nodes, coarse_edges, edge_preservation).
 */
Datum
pdb_coarsening_quality(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        float8  ratio;
        int32   coarse_nodes;
        int32   coarse_edges;
        float8  preservation;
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
        int i, j;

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
                elog(ERROR, "coarsen_quality: failed to load nodes");
            pfree(q.data);
        }

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_coarsening_quality");
        float8 *weights = pdb_dense_alloc(caller_ctx, n, sizeof(float8), true, "pdb_coarsening_quality");

        {
            StringInfoData q;
            int gid = get_current_graph_id();
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node, e.weight FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            /*
             * Read the relationships in id order: ties between equal
             * weights are met in read order, and floating-point sums
             * depend on it, so without an order the answer would follow
             * whichever join and scan the planner picks.
             */
            appendStringInfoString(&q, "ORDER BY e.edge_id");
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "coarsen_quality: failed to load edges");
            pfree(q.data);
        }

        int num_edges = SPI_processed;
        int undirected = 0;
        for (i = 0; i < num_edges; i++) {
            bool isnull;
            int64 fn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
            int64 tn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 2, &isnull));
            float8 w = DatumGetFloat4(SPI_getbinval(SPI_tuptable->vals[i],
                                                     SPI_tuptable->tupdesc, 3, &isnull));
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
                weights[fi * n + ti] = w;
                weights[ti * n + fi] = w;
                undirected++;
            }
        }

        SPI_finish();

        /* Evaluate at several ratios */
        float8 ratios[] = {0.2, 0.4, 0.6, 0.8, 1.0};
        int num_ratios = 5;

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        qstate = palloc(sizeof(QualState));
        qstate->entries = palloc_extended(num_ratios * sizeof(QualEntry), MCXT_ALLOC_HUGE);
        qstate->count = num_ratios;
        qstate->call_idx = 0;

        for (int r = 0; r < num_ratios; r++) {
            float8 ratio = ratios[r];
            int target = (int)(n * ratio);
            if (target < 1) target = 1;

            /* Coarsen by pairing neighbors, ignoring weights, which is
             * cheaper than heavy edge matching: assign each node a coarse
             * group. */
            int32 *coarse = palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE);
            int coarse_count;

            if (ratio >= 1.0) {
                /* No coarsening */
                for (i = 0; i < n; i++) coarse[i] = i;
                coarse_count = n;
            } else {
                /* Greedy pairing in node order: each unpaired node joins its
                 * first unpaired neighbor, until the target count is met. */
                bool *paired = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
                int next_id = 0;
                for (i = 0; i < n; i++) coarse[i] = -1;

                /* Pair neighbors to reach target */
                for (i = 0; i < n && (n - (next_id > 0 ? next_id : 0)) > target; i++) {
                    CHECK_FOR_INTERRUPTS();
                    if (paired[i]) continue;
                    /* Find first unpaired neighbor */
                    for (j = 0; j < n; j++) {
                        if (j != i && !paired[j] && adj[i * n + j]) {
                            paired[i] = true;
                            paired[j] = true;
                            coarse[i] = next_id;
                            coarse[j] = next_id;
                            next_id++;
                            break;
                        }
                    }
                }
                /* Assign unpaired nodes their own ID */
                for (i = 0; i < n; i++) {
                    if (coarse[i] < 0) {
                        coarse[i] = next_id++;
                    }
                }
                coarse_count = next_id;
                pfree(paired);
            }

            /* Count coarse edges */
            int coarse_edges = 0;
            bool *coarse_adj = pdb_dense_alloc(CurrentMemoryContext, coarse_count, sizeof(bool), true, "pdb_coarsening_quality");
            for (i = 0; i < n; i++) {
                CHECK_FOR_INTERRUPTS();
                for (j = i + 1; j < n; j++) {
                    if (adj[i * n + j] && coarse[i] != coarse[j] &&
                        !coarse_adj[coarse[i] * coarse_count + coarse[j]]) {
                        coarse_adj[coarse[i] * coarse_count + coarse[j]] = true;
                        coarse_edges++;
                    }
                }
            }

            float8 preservation = (undirected > 0) ? (float8)coarse_edges / undirected : 1.0;

            qstate->entries[r].ratio = ratio;
            qstate->entries[r].coarse_nodes = coarse_count;
            qstate->entries[r].coarse_edges = coarse_edges;
            qstate->entries[r].preservation = preservation;

            pfree(coarse);
            pfree(coarse_adj);
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = qstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    qstate = (QualState *) funcctx->user_fctx;

    if (qstate->call_idx < qstate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = qstate->call_idx++;

        values[0] = Float8GetDatum(qstate->entries[idx].ratio);
        values[1] = Int32GetDatum(qstate->entries[idx].coarse_nodes);
        values[2] = Int32GetDatum(qstate->entries[idx].coarse_edges);
        values[3] = Float8GetDatum(qstate->entries[idx].preservation);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
