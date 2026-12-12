/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Compression / Summarization
 * ==================================
 * Compress graphs by merging structurally equivalent nodes.
 *
 * Nodes with identical neighbor sets (structural equivalence) can be
 * merged into super-nodes, reducing the graph while preserving structure.
 *
 * Provides:
 * - Structural equivalence classes
 * - Compression ratio and super-node summary
 *
 * Use Cases:
 * - Graph visualization (reduce complexity)
 * - Pattern matching preprocessing
 * - Network simplification
 *
 * References:
 * - Lorrain & White (1971): "Structural equivalence of individuals in social networks"
 * - Navlakha et al. (2008): "Graph summarization with bounded error"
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

#include "plexaridb.h"   /* get_current_graph_id() for scoping reads */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_structural_equivalence);
PG_FUNCTION_INFO_V1(pdb_compression_stats);

/*
 * pdb_structural_equivalence
 *
 * Find structurally equivalent nodes (same neighbor set).
 * Groups nodes into equivalence classes.
 *
 * Returns (node_id, equivalence_class, class_size, degree).
 */
Datum
pdb_structural_equivalence(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  eq_class;
        int32  class_size;
        int32  degree;
    } SEEntry;

    typedef struct {
        SEEntry *entries;
        int count;
        int call_idx;
    } SEState;

    SEState *sestate;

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
                elog(ERROR, "struct_equiv: failed to load nodes");
            pfree(q.data);
        }

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_structural_equivalence");
        int *deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        {
            StringInfoData q;
            int gid = get_current_graph_id();
            initStringInfo(&q);
            appendStringInfoString(&q,
                "SELECT e.from_node, e.to_node FROM pdb_edges e ");
            pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
            if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
                elog(ERROR, "struct_equiv: failed to load edges");
            pfree(q.data);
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
                deg[fi]++;
                deg[ti]++;
            }
        }

        SPI_finish();

        /* Find equivalence classes: nodes i,j are equivalent if N(i)\{j} == N(j)\{i} */
        int *eq_class = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) eq_class[i] = -1;

        int next_class = 1;
        for (i = 0; i < n; i++) {
            if (eq_class[i] >= 0) continue;
            eq_class[i] = next_class;

            for (j = i + 1; j < n; j++) {
                CHECK_FOR_INTERRUPTS();
                if (eq_class[j] >= 0) continue;
                if (deg[i] != deg[j]) continue;

                /* Compare neighbor sets (excluding each other) */
                bool equivalent = true;
                for (int k = 0; k < n; k++) {
                    if (k == i || k == j) continue;
                    if (adj[i * n + k] != adj[j * n + k]) {
                        equivalent = false;
                        break;
                    }
                }
                if (equivalent)
                    eq_class[j] = next_class;
            }
            next_class++;
        }

        /* Count class sizes */
        int *class_size = palloc_extended(next_class * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        for (i = 0; i < n; i++)
            class_size[eq_class[i]]++;

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        sestate = palloc(sizeof(SEState));
        sestate->entries = palloc_extended(n * sizeof(SEEntry), MCXT_ALLOC_HUGE);
        sestate->count = n;
        sestate->call_idx = 0;

        for (i = 0; i < n; i++) {
            sestate->entries[i].node_id = node_ids[i];
            sestate->entries[i].eq_class = eq_class[i];
            sestate->entries[i].class_size = class_size[eq_class[i]];
            sestate->entries[i].degree = deg[i];
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = sestate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    sestate = (SEState *) funcctx->user_fctx;

    if (sestate->call_idx < sestate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = sestate->call_idx++;

        values[0] = Int64GetDatum(sestate->entries[idx].node_id);
        values[1] = Int32GetDatum(sestate->entries[idx].eq_class);
        values[2] = Int32GetDatum(sestate->entries[idx].class_size);
        values[3] = Int32GetDatum(sestate->entries[idx].degree);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_compression_stats
 *
 * Compute graph compression statistics based on structural equivalence.
 * Returns (num_nodes, num_classes, compression_ratio, max_class_size, avg_class_size).
 */
Datum
pdb_compression_stats(PG_FUNCTION_ARGS)
{
    TupleDesc tupdesc;
    Datum values[5];
    bool nulls[5] = {false, false, false, false, false};
    HeapTuple tuple;
    MemoryContext caller_ctx = CurrentMemoryContext;
    int i, j;

    if (SPI_connect() != SPI_OK_CONNECT)
        elog(ERROR, "SPI_connect failed");

    int gid = get_current_graph_id();
    StringInfoData q_nodes;
    StringInfoData q_edges;

    initStringInfo(&q_nodes);
    appendStringInfoString(&q_nodes,
        "SELECT n.node_id FROM pdb_nodes n ");
    pdb_scope_join(&q_nodes, "n", PDB_SCOPE_NODE, gid);
    appendStringInfoString(&q_nodes,
        "ORDER BY n.node_id");
    initStringInfo(&q_edges);
    appendStringInfoString(&q_edges,
        "SELECT e.from_node, e.to_node FROM pdb_edges e ");
    pdb_scope_join(&q_edges, "e", PDB_SCOPE_EDGE, gid);

    if (SPI_execute(q_nodes.data, true, 0) != SPI_OK_SELECT)
        elog(ERROR, "compress: failed to load nodes");

    int n = SPI_processed;
    int *deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_compression_stats");

    if (SPI_execute(q_edges.data, true, 0) != SPI_OK_SELECT)
        elog(ERROR, "compress: failed to load edges");

    int num_edges = SPI_processed;
    int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

    /* Re-read nodes for IDs */
    SPI_execute(q_nodes.data, true, 0);
    for (i = 0; i < n; i++) {
        bool isnull;
        node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
    }

    SPI_execute(q_edges.data, true, 0);
    pfree(q_nodes.data);
    pfree(q_edges.data);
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
            deg[fi]++;
            deg[ti]++;
        }
    }

    SPI_finish();

    /* Find equivalence classes */
    int *eq_class = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
    for (i = 0; i < n; i++) eq_class[i] = -1;

    int num_classes = 0;
    for (i = 0; i < n; i++) {
        if (eq_class[i] >= 0) continue;
        num_classes++;
        eq_class[i] = num_classes;

        for (j = i + 1; j < n; j++) {
            CHECK_FOR_INTERRUPTS();
            if (eq_class[j] >= 0) continue;
            if (deg[i] != deg[j]) continue;

            bool equivalent = true;
            for (int k = 0; k < n; k++) {
                if (k == i || k == j) continue;
                if (adj[i * n + k] != adj[j * n + k]) {
                    equivalent = false;
                    break;
                }
            }
            if (equivalent)
                eq_class[j] = num_classes;
        }
    }

    int *class_size = palloc_extended((num_classes + 1) * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    for (i = 0; i < n; i++)
        class_size[eq_class[i]]++;

    int max_size = 0;
    for (i = 1; i <= num_classes; i++) {
        if (class_size[i] > max_size) max_size = class_size[i];
    }

    float8 compression = (n > 0) ? (float8)num_classes / n : 1.0;
    float8 avg_size = (num_classes > 0) ? (float8)n / num_classes : 0.0;

    if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
        elog(ERROR, "return type must be a row type");
    tupdesc = BlessTupleDesc(tupdesc);

    values[0] = Int32GetDatum(n);
    values[1] = Int32GetDatum(num_classes);
    values[2] = Float8GetDatum(compression);
    values[3] = Int32GetDatum(max_size);
    values[4] = Float8GetDatum(avg_size);

    tuple = heap_form_tuple(tupdesc, values, nulls);
    PG_RETURN_DATUM(HeapTupleGetDatum(tuple));
}
