/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Structural Role Extraction
 * ==========================
 * Extract structural roles from graph topology using feature-based methods.
 *
 * Provides:
 * - Role features: compute structural role features per node
 * - Role assignment: assign roles based on feature similarity
 *
 * Use Cases:
 * - Understanding node functions in networks
 * - Transfer learning across graphs
 * - Network comparison via role distributions
 *
 * References:
 * - Henderson et al. (2012): "RolX: Structural Role Extraction & Mining"
 * - Rossi & Ahmed (2015): "Role Discovery in Networks"
 */

#include "postgres.h"
#include "fmgr.h"
#include "funcapi.h"
#include "utils/builtins.h"
#include "executor/spi.h"
#include "catalog/pg_type.h"
#include "miscadmin.h"
#include <string.h>
#include <math.h>

#include "plexaridb.h"   /* get_current_graph_id(): the graph to read */
#include "pdb_dense.h"     /* pdb_dense_alloc(): checked n-by-n matrices */

PG_FUNCTION_INFO_V1(pdb_role_features);
PG_FUNCTION_INFO_V1(pdb_role_assignment);

/*
 * pdb_role_features
 *
 * Compute RolX-style structural features per node:
 * - degree, local edges (edges among neighbors),
 *   within-egonet density, external connections
 *
 * Returns (node_id, degree, local_edges, egonet_density, external_edges).
 */
Datum
pdb_role_features(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  degree;
        int32  local_edges;
        float8 egonet_density;
        int32  external_edges;
    } RFEntry;

    typedef struct {
        RFEntry *entries;
        int count;
        int call_idx;
    } RFState;

    RFState *rfstate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;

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
            elog(ERROR, "role_feat: failed to load nodes");
        pfree(q.data);

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_role_features");
        int *deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges_undirected e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "role_feat: failed to load edges");
        pfree(q.data);

        int num_edges = SPI_processed;
        for (i = 0; i < num_edges; i++) {
            bool isnull;
            CHECK_FOR_INTERRUPTS();
            int64 fn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
            int64 tn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 2, &isnull));
            int fi = -1, ti = -1;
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

        /* Compute role features per node */
        RFEntry *results = palloc_extended(n * sizeof(RFEntry), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();

            results[i].node_id = node_ids[i];
            results[i].degree = deg[i];

            /* Local edges: edges among neighbors (egonet internal edges) */
            int local_edges = 0;
            for (j = 0; j < n; j++) {
                CHECK_FOR_INTERRUPTS();
                if (!adj[i * n + j]) continue;
                for (int k = j + 1; k < n; k++) {
                    if (adj[i * n + k] && adj[j * n + k])
                        local_edges++;
                }
            }
            results[i].local_edges = local_edges;

            /* Egonet density: local_edges / max possible edges among neighbors */
            if (deg[i] < 2) {
                results[i].egonet_density = 0.0;
            } else {
                int max_possible = deg[i] * (deg[i] - 1) / 2;
                results[i].egonet_density = (double)local_edges / max_possible;
            }

            /* External edges: neighbor edges going outside egonet */
            int external = 0;
            for (j = 0; j < n; j++) {
                CHECK_FOR_INTERRUPTS();
                if (!adj[i * n + j]) continue;
                for (int k = 0; k < n; k++) {
                    if (k == i) continue;
                    if (adj[j * n + k] && !adj[i * n + k])
                        external++;
                }
            }
            results[i].external_edges = external;
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        rfstate = palloc(sizeof(RFState));
        rfstate->entries = palloc_extended(n * sizeof(RFEntry), MCXT_ALLOC_HUGE);
        rfstate->count = n;
        rfstate->call_idx = 0;
        memcpy(rfstate->entries, results, n * sizeof(RFEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = rfstate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    rfstate = (RFState *) funcctx->user_fctx;

    if (rfstate->call_idx < rfstate->count) {
        Datum values[5];
        bool nulls[5] = {false, false, false, false, false};
        HeapTuple tuple;
        int idx = rfstate->call_idx++;

        values[0] = Int64GetDatum(rfstate->entries[idx].node_id);
        values[1] = Int32GetDatum(rfstate->entries[idx].degree);
        values[2] = Int32GetDatum(rfstate->entries[idx].local_edges);
        values[3] = Float8GetDatum(rfstate->entries[idx].egonet_density);
        values[4] = Int32GetDatum(rfstate->entries[idx].external_edges);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}

/*
 * pdb_role_assignment
 *
 * Assign structural roles to nodes by clustering their feature vectors.
 * Uses k-means on (normalized degree, clustering coefficient, normalized
 * average neighbor degree) feature space.
 *
 * Returns (node_id, role_id, role_size, feature_distance).
 * feature_distance = distance from node to its role centroid.
 */
Datum
pdb_role_assignment(PG_FUNCTION_ARGS)
{
    FuncCallContext *funcctx;

    typedef struct {
        int64  node_id;
        int32  role_id;
        int32  role_size;
        float8 feature_dist;
    } RAEntry;

    typedef struct {
        RAEntry *entries;
        int count;
        int call_idx;
    } RAState;

    RAState *rastate;

    if (SRF_IS_FIRSTCALL()) {
        MemoryContext oldcontext;
        TupleDesc tupdesc;
        MemoryContext caller_ctx = CurrentMemoryContext;
        int i, j;
        int num_roles = PG_GETARG_INT32(0);

        if (num_roles < 2) num_roles = 2;
        if (num_roles > 10) num_roles = 10;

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
            elog(ERROR, "role_assign: failed to load nodes");
        pfree(q.data);

        int n = SPI_processed;
        int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

        for (i = 0; i < n; i++) {
            bool isnull;
            node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                        SPI_tuptable->tupdesc, 1, &isnull));
        }

        bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_role_assignment");
        int *deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

        initStringInfo(&q);
        appendStringInfoString(&q,
            "SELECT e.from_node, e.to_node FROM pdb_edges_undirected e ");
        pdb_scope_join(&q, "e", PDB_SCOPE_EDGE, gid);
        if (SPI_execute(q.data, true, 0) != SPI_OK_SELECT)
            elog(ERROR, "role_assign: failed to load edges");
        pfree(q.data);

        int num_edges = SPI_processed;
        for (i = 0; i < num_edges; i++) {
            bool isnull;
            CHECK_FOR_INTERRUPTS();
            int64 fn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
            int64 tn = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 2, &isnull));
            int fi = -1, ti = -1;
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

        if (num_roles > n) num_roles = n;

        /* Compute 3 features per node: normalized degree, clustering
         * coefficient, normalized average neighbor degree */
        double *feat = palloc_extended(n * 3 * sizeof(double), MCXT_ALLOC_HUGE);

        int max_deg = 1;
        for (i = 0; i < n; i++)
            if (deg[i] > max_deg) max_deg = deg[i];

        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();

            /* Feature 0: normalized degree */
            feat[i * 3 + 0] = (double)deg[i] / max_deg;

            /* Feature 1: clustering coefficient */
            if (deg[i] < 2) {
                feat[i * 3 + 1] = 0.0;
            } else {
                int tri = 0;
                for (j = 0; j < n; j++) {
                    CHECK_FOR_INTERRUPTS();
                    if (!adj[i * n + j]) continue;
                    for (int k = j + 1; k < n; k++) {
                        if (adj[i * n + k] && adj[j * n + k])
                            tri++;
                    }
                }
                feat[i * 3 + 1] = (2.0 * tri) / ((double)deg[i] * (deg[i] - 1));
            }

            /* Feature 2: avg neighbor degree normalized */
            double nbr_sum = 0;
            for (j = 0; j < n; j++) {
                if (adj[i * n + j])
                    nbr_sum += deg[j];
            }
            feat[i * 3 + 2] = (deg[i] > 0) ? (nbr_sum / deg[i]) / max_deg : 0.0;
        }

        /* K-means clustering */
        double *centroids = palloc_extended(num_roles * 3 * sizeof(double), MCXT_ALLOC_HUGE);
        int *assignment = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);

        /* Initialize centroids: nodes at even intervals in node-id order */
        for (i = 0; i < num_roles; i++) {
            int idx = (i * n) / num_roles;
            centroids[i * 3 + 0] = feat[idx * 3 + 0];
            centroids[i * 3 + 1] = feat[idx * 3 + 1];
            centroids[i * 3 + 2] = feat[idx * 3 + 2];
        }

        for (int iter = 0; iter < 50; iter++) {
            /* Assign nodes to nearest centroid */
            bool changed = false;
            for (i = 0; i < n; i++) {
                double best_dist = 1e30;
                int best_role = 0;
                for (j = 0; j < num_roles; j++) {
                    double d = 0;
                    CHECK_FOR_INTERRUPTS();
                    for (int f = 0; f < 3; f++) {
                        double diff = feat[i * 3 + f] - centroids[j * 3 + f];
                        d += diff * diff;
                    }
                    if (d < best_dist) {
                        best_dist = d;
                        best_role = j;
                    }
                }
                if (i == 0 || assignment[i] != best_role) changed = true;
                assignment[i] = best_role;
            }
            if (!changed && iter > 0) break;

            /* Update centroids */
            for (j = 0; j < num_roles; j++) {
                double sum[3] = {0, 0, 0};
                int cnt = 0;
                CHECK_FOR_INTERRUPTS();
                for (i = 0; i < n; i++) {
                    if (assignment[i] == j) {
                        sum[0] += feat[i * 3 + 0];
                        sum[1] += feat[i * 3 + 1];
                        sum[2] += feat[i * 3 + 2];
                        cnt++;
                    }
                }
                if (cnt > 0) {
                    centroids[j * 3 + 0] = sum[0] / cnt;
                    centroids[j * 3 + 1] = sum[1] / cnt;
                    centroids[j * 3 + 2] = sum[2] / cnt;
                }
            }
        }

        /* Compute role sizes and distances */
        int *role_size = palloc_extended(num_roles * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
        for (i = 0; i < n; i++) role_size[assignment[i]]++;

        RAEntry *results = palloc_extended(n * sizeof(RAEntry), MCXT_ALLOC_HUGE);
        for (i = 0; i < n; i++) {
            CHECK_FOR_INTERRUPTS();
            results[i].node_id = node_ids[i];
            results[i].role_id = assignment[i] + 1;
            results[i].role_size = role_size[assignment[i]];

            double d = 0;
            for (j = 0; j < 3; j++) {
                double diff = feat[i * 3 + j] - centroids[assignment[i] * 3 + j];
                d += diff * diff;
            }
            results[i].feature_dist = sqrt(d);
        }

        oldcontext = MemoryContextSwitchTo(funcctx->multi_call_memory_ctx);

        rastate = palloc(sizeof(RAState));
        rastate->entries = palloc_extended(n * sizeof(RAEntry), MCXT_ALLOC_HUGE);
        rastate->count = n;
        rastate->call_idx = 0;
        memcpy(rastate->entries, results, n * sizeof(RAEntry));

        if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
            elog(ERROR, "return type must be a row type");
        funcctx->tuple_desc = BlessTupleDesc(tupdesc);
        funcctx->user_fctx = rastate;

        MemoryContextSwitchTo(oldcontext);
    }

    funcctx = SRF_PERCALL_SETUP();
    rastate = (RAState *) funcctx->user_fctx;

    if (rastate->call_idx < rastate->count) {
        Datum values[4];
        bool nulls[4] = {false, false, false, false};
        HeapTuple tuple;
        int idx = rastate->call_idx++;

        values[0] = Int64GetDatum(rastate->entries[idx].node_id);
        values[1] = Int32GetDatum(rastate->entries[idx].role_id);
        values[2] = Int32GetDatum(rastate->entries[idx].role_size);
        values[3] = Float8GetDatum(rastate->entries[idx].feature_dist);

        tuple = heap_form_tuple(funcctx->tuple_desc, values, nulls);
        SRF_RETURN_NEXT(funcctx, HeapTupleGetDatum(tuple));
    }

    SRF_RETURN_DONE(funcctx);
}
