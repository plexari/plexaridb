/*
 * Copyright (c) The PlexariDB Authors
 *
 * This file is part of PlexariDB and is licensed under
 * the Apache License 2.0. See LICENSE and NOTICE in the repository root.
 *
 * SPDX-License-Identifier: Apache-2.0
 */

/*
 * Graph Planarity
 * ===============
 * Test and analyze planarity of graphs.
 *
 * A planar graph can be drawn on a plane without edge crossings.
 * By Kuratowski's theorem, a graph is planar iff it contains no
 * subdivision of K5 or K3,3.
 *
 * This implementation checks necessary conditions only: Euler's edge
 * bound and a search for K5 or K3,3 as a subgraph (not as a subdivision).
 * A graph that fails one is not planar; a graph that passes both may still
 * not be.
 *
 * Provides:
 * - Planarity test with Euler bound checks
 * - Face count estimation for planar graphs (Euler formula)
 *
 * Use Cases:
 * - Circuit board layout (planar = no via needed)
 * - Geographic network analysis
 * - Graph visualization quality assessment
 *
 * References:
 * - Kuratowski (1930): "Sur le problème des courbes gauches en topologie"
 * - Euler (1736): V - E + F = 2 for connected planar graphs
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

PG_FUNCTION_INFO_V1(pdb_planarity_test);
PG_FUNCTION_INFO_V1(pdb_face_count);

/*
 * pdb_planarity_test
 *
 * Test graph planarity using structural bounds.
 * Uses Euler's formula: E <= 3V - 6 (necessary condition).
 * Then searches for a K5 subgraph (five or more nodes) and a K3,3 subgraph
 * (six or more nodes) by brute force over the adjacency matrix.
 * is_planar = true means no check failed, not that the graph is planar.
 *
 * Returns (is_planar, num_nodes, num_edges, euler_bound, reason).
 */
Datum
pdb_planarity_test(PG_FUNCTION_ARGS)
{
    /* every graph relation the SQL path reads */
    static const char *const reads[] = {"pdb_nodes", "pdb_edges"};
    TupleDesc tupdesc;
    Datum values[5];
    bool nulls[5] = {false, false, false, false, false};
    HeapTuple tuple;
    MemoryContext caller_ctx = CurrentMemoryContext;
    int i, j;
    int n = 0;
    int64 *node_ids = NULL;
    bool *adj = NULL;
    int *deg = NULL;
    int edge_count = 0;
    bool used_csr = false;

    /* Read from the store when graphview_default() says it answers
     * the caller's snapshot; otherwise read through SQL. */
    {
    GraphView *gv = graphview_default();
    /* a caller row security restricts: the masked view of what its
     * policies admit, where the store can give one */
    if (gv == NULL)
        gv = algo_view_under_row_security("planarity_test", reads, lengthof(reads));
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
            adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_planarity_test");
            deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

            memset(&hash_ctl, 0, sizeof(hash_ctl));
            hash_ctl.keysize = sizeof(int64);
            hash_ctl.entrysize = 2 * sizeof(int64);
            hash_ctl.hcxt = CurrentMemoryContext;
            id_to_index = hash_create("planarity_id_to_index", n, &hash_ctl,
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
                            deg[i]++;
                            deg[idx]++;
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
            elog(ERROR, "planarity: failed to load nodes");
    }

    n = SPI_processed;
    node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

    for (i = 0; i < n; i++) {
        bool isnull;
        node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
    }

    adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_planarity_test");
    deg = MemoryContextAllocExtended(caller_ctx, n * sizeof(int), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);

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
            elog(ERROR, "planarity: failed to load edges");
    }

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
            edge_count++;
        }
    }

    SPI_finish();
    } /* end !used_csr */

    (void)node_ids;

    bool is_planar = true;
    int euler_bound = (n >= 3) ? 3 * n - 6 : n * (n - 1) / 2;
    const char *reason = "passes_euler_bound";

    /* Euler's formula necessary condition: E <= 3V - 6 */
    if (n >= 3 && edge_count > euler_bound) {
        is_planar = false;
        reason = "exceeds_euler_bound";
    }

    /* Check for K5 (complete graph on 5 nodes) */
    if (is_planar && n >= 5) {
        /* Find 5 nodes all pairwise connected */
        for (int a = 0; a < n - 4 && is_planar; a++) {
            if (deg[a] < 4) continue;
            for (int b = a + 1; b < n - 3 && is_planar; b++) {
                if (deg[b] < 4 || !adj[a * n + b]) continue;
                for (int c = b + 1; c < n - 2 && is_planar; c++) {
                    CHECK_FOR_INTERRUPTS();
                    if (deg[c] < 4 || !adj[a * n + c] || !adj[b * n + c]) continue;
                    for (int d = c + 1; d < n - 1 && is_planar; d++) {
                        CHECK_FOR_INTERRUPTS();
                        if (deg[d] < 4 || !adj[a * n + d] || !adj[b * n + d] || !adj[c * n + d]) continue;
                        for (int e = d + 1; e < n && is_planar; e++) {
                            if (adj[a * n + e] && adj[b * n + e] && adj[c * n + e] && adj[d * n + e]) {
                                is_planar = false;
                                reason = "contains_K5_subgraph";
                            }
                        }
                    }
                }
            }
        }
    }

    /* Check for K3,3 (complete bipartite graph) */
    if (is_planar && n >= 6) {
        /* Find 3 nodes on each side, all pairwise connected across sides */
        for (int a = 0; a < n - 2 && is_planar; a++) {
            if (deg[a] < 3) continue;
            for (int b = a + 1; b < n - 1 && is_planar; b++) {
                if (deg[b] < 3) continue;
                for (int c = b + 1; c < n && is_planar; c++) {
                    CHECK_FOR_INTERRUPTS();
                    if (deg[c] < 3) continue;
                    /* a, b, c are one side; find d, e, f connected to all of a,b,c */
                    int right_count = 0;
                    for (int d = 0; d < n && right_count < 3; d++) {
                        if (d == a || d == b || d == c) continue;
                        if (adj[a * n + d] && adj[b * n + d] && adj[c * n + d]) {
                            right_count++;
                        }
                    }
                    if (right_count >= 3) {
                        /* Edges inside a side do not matter: three nodes
                         * each joined to all of a, b and c contain K3,3 as
                         * a subgraph either way. */
                        is_planar = false;
                        reason = "contains_K33_subgraph";
                    }
                }
            }
        }
    }

    if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
        elog(ERROR, "return type must be a row type");
    tupdesc = BlessTupleDesc(tupdesc);

    values[0] = BoolGetDatum(is_planar);
    values[1] = Int32GetDatum(n);
    values[2] = Int32GetDatum(edge_count);
    values[3] = Int32GetDatum(euler_bound);
    values[4] = CStringGetTextDatum(reason);

    tuple = heap_form_tuple(tupdesc, values, nulls);
    PG_RETURN_DATUM(HeapTupleGetDatum(tuple));
}

/*
 * pdb_face_count
 *
 * For a planar graph, compute the number of faces using Euler's formula:
 * F = E - V + 2 (for connected planar graph)
 * F = E - V + C + 1 (for possibly disconnected graph, where C = components)
 *
 * Also computes the maximum possible edges for planarity.
 *
 * Returns (num_faces, num_components, max_planar_edges, is_maximal_planar).
 */
Datum
pdb_face_count(PG_FUNCTION_ARGS)
{
    TupleDesc tupdesc;
    Datum values[4];
    bool nulls[4] = {false, false, false, false};
    HeapTuple tuple;
    MemoryContext caller_ctx = CurrentMemoryContext;
    int i, j;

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
            elog(ERROR, "face_count: failed to load nodes");
    }

    int n = SPI_processed;
    int64 *node_ids = MemoryContextAllocExtended(caller_ctx, n * sizeof(int64), MCXT_ALLOC_HUGE);

    for (i = 0; i < n; i++) {
        bool isnull;
        node_ids[i] = DatumGetInt64(SPI_getbinval(SPI_tuptable->vals[i],
                                                    SPI_tuptable->tupdesc, 1, &isnull));
    }

    bool *adj = pdb_dense_alloc(caller_ctx, n, sizeof(bool), true, "pdb_face_count");
    int edge_count = 0;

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
            elog(ERROR, "face_count: failed to load edges");
    }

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
            edge_count++;
        }
    }

    SPI_finish();

    (void)node_ids;

    /* Count connected components via BFS */
    bool *visited = palloc_extended(n * sizeof(bool), MCXT_ALLOC_HUGE | MCXT_ALLOC_ZERO);
    int *queue = palloc_extended(n * sizeof(int), MCXT_ALLOC_HUGE);
    int num_components = 0;

    for (i = 0; i < n; i++) {
        if (visited[i]) continue;
        num_components++;
        int qh = 0, qt = 0;
        queue[qt++] = i;
        visited[i] = true;
        while (qh < qt) {
            int v = queue[qh++];
            CHECK_FOR_INTERRUPTS();
            for (j = 0; j < n; j++) {
                if (!visited[j] && adj[v * n + j]) {
                    visited[j] = true;
                    queue[qt++] = j;
                }
            }
        }
    }

    /* Euler's formula: V - E + F = C + 1 */
    /* F = E - V + C + 1 */
    int faces = edge_count - n + num_components + 1;
    if (faces < 1) faces = 1; /* At least the outer face */

    int max_planar = (n >= 3) ? 3 * n - 6 : n * (n - 1) / 2;
    bool is_maximal = (edge_count == max_planar);

    if (get_call_result_type(fcinfo, NULL, &tupdesc) != TYPEFUNC_COMPOSITE)
        elog(ERROR, "return type must be a row type");
    tupdesc = BlessTupleDesc(tupdesc);

    values[0] = Int32GetDatum(faces);
    values[1] = Int32GetDatum(num_components);
    values[2] = Int32GetDatum(max_planar);
    values[3] = BoolGetDatum(is_maximal);

    tuple = heap_form_tuple(tupdesc, values, nulls);
    PG_RETURN_DATUM(HeapTupleGetDatum(tuple));
}
