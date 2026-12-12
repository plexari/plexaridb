/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Path Analysis
 * =============
 * Analyze path properties and patterns in networks.
 *
 * Provides:
 * - Eccentricity: max distance from each node to all others
 * - Path count: count paths of specific lengths between nodes
 *
 * Path-based metrics reveal the communication structure of networks.
 *
 * Use Cases:
 * - Finding peripheral vs central nodes (eccentricity)
 * - Counting communication paths between entities
 * - Network diameter and radius computation
 *
 * References:
 * - West (2001): "Introduction to Graph Theory"
 * - Berman & Paul (2004): "Algorithms: Sequential, Parallel, and Distributed"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"
#include <math.h>
#include <string.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_node_eccentricity);
PG_FUNCTION_INFO_V1(pdb_path_count);

/*
 * pdb_node_eccentricity
 *
 * Compute the eccentricity of each node: the maximum shortest path
 * distance, in hops with edges followed in both directions, from that node
 * to any other node.  A node that cannot reach every other node gets the
 * node count in place of infinity.
 *
 * Also reports if the node is the center (eccentricity = radius)
 * or periphery (eccentricity = diameter).
 *
 * Returns (node_id, eccentricity, is_center, is_peripheral).
 */
Datum
pdb_node_eccentricity(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  eccentricity;
        bool   is_center;
        bool   is_peripheral;
    } EccEntry;

    typedef struct {
        EccEntry *entries;
        int count;
        int call_idx;
    } EccState;

    EccState *estate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        {
            StringInfoData nq;
            int gid = get_current_graph_id();
            int nret;
            initStringInfo(&nq);
            appendStringInfoString(&nq,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&nq, "n", PDB_SCOPE_NODE, gid);
            appendStringInfoString(&nq,
                "ORDER BY n.node_id");
            nret = SPI_execute(nq.data, true, 0);
            pfree(nq.data);
            if (nret != SPI_OK_SELECT)
                elog(ERROR, "eccentricity: failed to load nodes");
        }

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_node_eccentricity");

        {
            StringInfoData eq;
            int gid = get_current_graph_id();
            int eret;
            initStringInfo(&eq);
            appendStringInfoString(&eq,
                "SELECT e.from_node, e.to_node FROM pdb_edges e ");
            pdb_scope_join(&eq, "e", PDB_SCOPE_EDGE, gid);
            eret = SPI_execute(eq.data, true, 0);
            pfree(eq.data);
            if (eret != SPI_OK_SELECT)
                elog(ERROR, "eccentricity: failed to load edges");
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
            if (fi >= 0 && ti >= 0) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
            }
        }

        SPI_finish();

        /* Compute eccentricities via BFS from each node */
        int *dist = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
        int32 *ecc = palloc_extended(n * sizeof(int32), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            int qh, qt;
            int max_dist = 0;

            CHECK_FOR_INTERRUPTS();

            for (j = 0; j < n; j++) dist[j] = -1;
            dist[i] = 0; qh = 0; qt = 0;
            queue[qt++] = i;
            while (qh < qt) {
                int v = queue[qh++];
                int k;
                CHECK_FOR_INTERRUPTS();
                for (k = 0; k < n; k++) {
                    if (dist[k] < 0 && adj[v * n + k]) {
                        dist[k] = dist[v] + 1;
                        queue[qt++] = k;
                        if (dist[k] > max_dist) max_dist = dist[k];
                    }
                }
            }

            /* If not all nodes reachable, eccentricity = infinity -> use n */
            for (j = 0; j < n; j++) {
                if (j != i && dist[j] < 0) {
                    max_dist = n;
                    break;
                }
            }

            ecc[i] = max_dist;
        }

        /* Find radius and diameter */
        int32 radius = n + 1, diameter = 0;
        for (i = 0; i < n; i++) {
            if (ecc[i] < radius) radius = ecc[i];
            if (ecc[i] > diameter) diameter = ecc[i];
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        estate = palloc(sizeof(EccState));
        estate->entries = palloc_extended(n * sizeof(EccEntry), MCXT_ALLOC_HUGE);
        estate->count = n;
        estate->call_idx = 0;

        for (i = 0; i < n; i++) {
            estate->entries[i].node_id = node_ids[i];
            estate->entries[i].eccentricity = ecc[i];
            estate->entries[i].is_center = (ecc[i] == radius);
            estate->entries[i].is_peripheral = (ecc[i] == diameter);
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = estate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    estate = (EccState *) funcctx->user_fctx;

    if (estate->call_idx < estate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = estate->call_idx++;

        values[0] = Int64GetDatum(estate->entries[idx].node_id);
        values[1] = Int32GetDatum(estate->entries[idx].eccentricity);
        values[2] = BoolGetDatum(estate->entries[idx].is_center);
        values[3] = BoolGetDatum(estate->entries[idx].is_peripheral);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_path_count
 *
 * Count the walks of each length from a given source node, by powers of
 * the undirected adjacency matrix.  A walk may repeat nodes and go back
 * along the edge it came by, so num_paths is the walk count, an upper bound
 * on the number of simple paths (even in a tree, from length 2 on).
 * reachable_nodes counts the nodes some walk of that length ends at.
 *
 * Parameters:
 *   source_node: starting node
 *   max_length: maximum path length to count (default 5)
 *
 * Returns (path_length, num_paths, reachable_nodes).
 */
Datum
pdb_path_count(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int32  path_length;
        int64  num_paths;
        int32  reachable;
    } PathEntry;

    typedef struct {
        PathEntry *entries;
        int count;
        int call_idx;
    } PathState;

    PathState *pstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int64 source = PG_GETARG_INT64(0);
        int max_len = PG_NARGS() > 1 ? PG_GETARG_INT32(1) : 5;
        int i, j;

        funcctx = SRF_FIRSTCALL_INIT();

        if (max_len < 1) max_len = 1;
        if (max_len > 20) max_len = 20;

        if (SPI_connect() != SPI_OK_CONNECT)
            elog(ERROR, "SPI_connect failed");

        {
            StringInfoData nq;
            int gid = get_current_graph_id();
            int nret;
            initStringInfo(&nq);
            appendStringInfoString(&nq,
                "SELECT n.node_id FROM pdb_nodes n ");
            pdb_scope_join(&nq, "n", PDB_SCOPE_NODE, gid);
            appendStringInfoString(&nq,
                "ORDER BY n.node_id");
            nret = SPI_execute(nq.data, true, 0);
            pfree(nq.data);
            if (nret != SPI_OK_SELECT)
                elog(ERROR, "path_count: failed to load nodes");
        }

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);
        int source_idx = -1;

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
            if (node_ids[i] == source) source_idx = i;
        }

        if (source_idx < 0) {
            SPI_finish();
            /* Return empty if source not found */
            oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);
            pstate = palloc(sizeof(PathState));
            pstate->count = 0;
            pstate->call_idx = 0;
            pstate->entries = NULL;
            if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
                elog(ERROR, "return type must be a row type");
            funcctx->tuple_desc = BlessTupleDesc(tupdesc);
            funcctx->user_fctx = pstate;
            MemoryContextSwitchTo(oldcontext);
            goto percall;
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_path_count");

        {
            StringInfoData eq;
            int gid = get_current_graph_id();
            int eret;
            initStringInfo(&eq);
            appendStringInfoString(&eq,
                "SELECT e.from_node, e.to_node FROM pdb_edges e ");
            pdb_scope_join(&eq, "e", PDB_SCOPE_EDGE, gid);
            eret = SPI_execute(eq.data, true, 0);
            pfree(eq.data);
            if (eret != SPI_OK_SELECT)
                elog(ERROR, "path_count: failed to load edges");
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
            if (fi >= 0 && ti >= 0) {
                adj[fi * n + ti] = true;
                adj[ti * n + fi] = true;
            }
        }

        SPI_finish();

        /* Count walks of each length using adjacency matrix power */
        /* A^k[s][j] gives number of walks of length k from s to j */
        int64 *prev = palloc_extended(n * sizeof(int64), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        int64 *curr = palloc_extended(n * sizeof(int64), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        prev[source_idx] = 1;  /* A^0[s][s] = 1 */

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        pstate = palloc(sizeof(PathState));
        pstate->entries = palloc_extended(max_len * sizeof(PathEntry), MCXT_ALLOC_HUGE);
        pstate->count = max_len;
        pstate->call_idx = 0;

        for (int len = 1; len <= max_len; len++) {
            int64 total = 0;
            int reachable = 0;

            CHECK_FOR_INTERRUPTS();

            memset(curr, 0, n * sizeof(int64));
            for (i = 0; i < n; i++) {
                CHECK_FOR_INTERRUPTS();
                if (prev[i] == 0) continue;
                for (j = 0; j < n; j++) {
                    if (adj[i * n + j])
                        curr[j] += prev[i];
                }
            }

            for (j = 0; j < n; j++) {
                total += curr[j];
                if (curr[j] > 0) reachable++;
            }

            pstate->entries[len - 1].path_length = len;
            pstate->entries[len - 1].num_paths = total;
            pstate->entries[len - 1].reachable = reachable;

            memcpy(prev, curr, n * sizeof(int64));
        }

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = pstate;

        MemoryContextSwitchTo(oldcontext);
    }

percall:
    funcctx = SRF_PERCALL_SETUP();
    pstate = (PathState *) funcctx->user_fctx;

    if (pstate->call_idx < pstate->count) {
        Datum values[3];
        bool nulls[3] = {false, false, false};
        HeapTuple tuple;
        int idx = pstate->call_idx++;

        values[0] = Int32GetDatum(pstate->entries[idx].path_length);
        values[1] = Int64GetDatum(pstate->entries[idx].num_paths);
        values[2] = Int32GetDatum(pstate->entries[idx].reachable);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
